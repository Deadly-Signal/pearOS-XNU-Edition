/* A stand-in for com.apple.CARenderServer, only to see what a client (the Dock) sends it: it takes the service with bootstrap_check_in, receives every message on the port and prints the header and the first
 * bytes of the body to stderr (a complex message: also its descriptors).  It sends no answer.  It is the first step of the replacement of the CoreAnimation render server of the WindowServer. */
typedef unsigned int u32;
typedef unsigned long u64;
extern u32 bootstrap_port;
extern int bootstrap_check_in(u32 bp, const char *name, u32 *port);
extern int getpid(void);
extern long time(long *t);
extern int mach_msg(void *msg, int opt, u32 ssz, u32 rsz, u32 rname, u32 to, u32 notify);
extern int mach_port_allocate(u32 task, u32 right, u32 *name);
extern int mach_port_insert_right(u32 task, u32 name, u32 poly, u32 how);
extern int mach_port_destroy(u32 task, u32 name);
extern int mach_port_insert_member(u32 task, u32 name, u32 pset);
extern u32 mach_task_self_;
extern int mach_port_names(u32 task, u32 **names, u32 *ncnt, u32 **types, u32 *tcnt);
extern int mach_vm_map(u32 task, u64 *addr, u64 size, u64 mask, int flags, u32 object, u64 offset, int copy, int cur, int max, int inherit);
extern int mach_vm_deallocate(u32 task, u64 addr, u64 size);
extern long write(int fd, const void *buf, unsigned long n);

static void out(const char *s) { unsigned long n = 0; while (s[n]) n++; write(2, s, n); }
extern int open(const char *, int, ...);
extern char *getenv(const char *);
extern int socket(int, int, int);
extern int connect(int, const void *, unsigned int);
extern void *signal(int, void *);
extern int close(int);
extern long recv(int fd, void *buf, unsigned long n, int flags);
/* the commits also go to WindowServer (the render server of the window server: src/sls_carender.c) on a stream socket: records u32 type, u32 length, payload (1: a commit message, 2: u32 message number, u32 descriptor and the out-of-line bytes) */
static int cafd = -1;
static void ca_connect(void)
{
	struct { unsigned char len, family; char path[104]; } sa;
	const char *p = "/tmp/WindowServer-ca.sock";
	unsigned k;

	if (cafd >= 0) return;
	for (k = 0; k < sizeof(sa); k++) ((char *)&sa)[k] = 0;
	for (k = 0; p[k]; k++) sa.path[k] = p[k];
	sa.len = sizeof(sa); sa.family = 1;
	cafd = socket(1, 1, 0);			/* AF_UNIX, SOCK_STREAM */
	if (cafd >= 0 && connect(cafd, &sa, sizeof(sa)) != 0) { close(cafd); cafd = -1; }
}

/*
 * Image queues (CAImageQueue: CAMetalLayer, AVPlayerLayer, ...).  The client writes its images into a shared memory (CA::Render::ImageQueue::decode, decompiled: a Shmem of at least 0x1d8 + capacity * 0xa0
 * bytes: a header of 0x1d8 bytes, then one slot of 0xa0 bytes per image; CAImageQueueInsertImage_, decompiled: a slot is free while its u32 at 0x44 (the kind: 3 a registered buffer, 4 an IOSurface id) is 0,
 * the kind is written last; the IOSurface's id is at 0x38, the order of the inserts at 0x64 (from the header's counter at 0x24)).  The render server reads the newest image of every queue each frame; here this
 * stub keeps the queue's memory mapped (WindowServer names it with a type 10 record when it decodes the ImageQueue object of a layer: message number, descriptor, capacity), finds the newest slot and sends
 * its IOSurface id to WindowServer (type 5: message number, descriptor, IOSurface id, order), which maps the surface through /dev/iosurface.  The older images are given back (their state at 0x3c set to released).
 */
static void hex(u64 v, int digits);
static void ca_send(u32 type, const void *a, u32 alen, const void *b, u32 blen);
static struct { u32 msg, desc; u64 ad, sz; } recent[64];		/* the shared memories of the last commits, kept mapped for a while: one of them may be a queue */
static u32 nrecent;
static struct { u32 msg, desc, cap, lastsid, lastseq, port; u64 ad, sz; } watch[16];
static u32 cur_msgno;			/* the number of the complex commit being handled (the key of its out-of-line data and ports) */
static struct { u32 msg, desc, name; } rports[64];	/* the send rights of the last commits, kept a while: one may be an image queue's client port (ImageQueue::decode: decode_port) */
static u32 nrports;
static void keep_port(u32 msg, u32 desc, u32 name)
{
	u32 i = nrports % 64;

	if (nrports >= 64 && rports[i].name) mach_port_destroy(mach_task_self_, rports[i].name);
	rports[i].msg = msg; rports[i].desc = desc; rports[i].name = name;
	nrports++;
}
static u32 nwatch;
static u32 qdebug;
static struct { u32 pid, port; } clients[64];	/* the client port of each registered client (the second port of CASRegisterClient: CA::Context::client_port), by the pid of the audit trailer */
static u32 nclients;
/* the port that each registered client (each CAContext) commits to, and its context id: CASDeleteClient (0x9d0b, what CA::Context::destroy sends, QuartzCore of macOS 26.7.2) arrives on that port and names nothing else */
#define NCTX 1024
static struct { u32 port, id; } ctxs[NCTX];
static u32 nctx_ring;
static void keep_recent(u32 msg, u32 desc, u64 ad, u64 sz)
{
	u32 i = nrecent % 64;

	if (nrecent >= 64 && recent[i].ad) mach_vm_deallocate(mach_task_self_, recent[i].ad, recent[i].sz);
	recent[i].msg = msg; recent[i].desc = desc; recent[i].ad = ad; recent[i].sz = sz;
	nrecent++;
}
static void ca_requests(void)
{
	static unsigned char rb[256];
	static u32 rn;
	long got;

	if (cafd < 0) return;
	while (rn < sizeof(rb) && (got = recv(cafd, rb + rn, sizeof(rb) - rn, 0x80 /* MSG_DONTWAIT: the socket stays blocking for the commits it carries */)) > 0) rn += (u32)got;
	while (rn >= 8) {
		u32 type = *(u32 *)rb, len = *(u32 *)(rb + 4), i;

		if (8 + len > sizeof(rb)) { rn = 0; break; }
		if (rn < 8 + len) break;
		if (type == 10 && len >= 12 && nwatch < 16) {
			u32 m = *(u32 *)(rb + 8), d = *(u32 *)(rb + 12), cap = *(u32 *)(rb + 16), pd = len >= 16 ? *(u32 *)(rb + 20) : 0xffffffffu, cport = 0, j;

			for (j = 0; j < 64 && j < nrports && pd != 0xffffffffu; j++)
				if (rports[j].name && rports[j].msg == m && rports[j].desc == pd) { cport = rports[j].name; rports[j].name = 0; break; }

			for (i = 0; i < 64 && i < nrecent; i++)
				if (recent[i].ad && recent[i].msg == m && recent[i].desc == d) {
					if (recent[i].sz >= 0x1d8 + (u64)cap * 0xa0) {
						watch[nwatch].msg = m; watch[nwatch].desc = d; watch[nwatch].cap = cap; watch[nwatch].ad = recent[i].ad; watch[nwatch].sz = recent[i].sz;
						watch[nwatch].lastsid = 0; watch[nwatch].lastseq = 0; watch[nwatch].port = cport; nwatch++;
						recent[i].ad = 0;		/* the queue's mapping is the watch's now */
						out("carender-stub: watching image queue "); hex(m, 4); out("/"); hex(d, 2); out(" capacity "); hex(cap, 4); out("\n");
					}
					break;
				}
		}
		if (type == 11 && len >= 16) {		/* the luma of a backdrop (WindowServer): BackdropDidChangeLuma, MIG simpleroutine 0x9dd9 (CA::OGL::update_backdrop_luma, decompiled): 44 bytes, NDR, u64 the layer, f32 the luma; on the client's port */
			u32 pid = *(u32 *)(rb + 8), j, port = 0;
			for (j = 0; j < nclients && j < 64; j++) if (clients[j].pid == pid) port = clients[j].port;
			if (port) {
				u32 lm[11], k2;
				for (k2 = 0; k2 < 11; k2++) lm[k2] = 0;
				lm[0] = 0x13; lm[1] = 44; lm[2] = port; lm[5] = 0x9dd9; lm[7] = 1;
				lm[8] = *(u32 *)(rb + 12); lm[9] = *(u32 *)(rb + 16); lm[10] = *(u32 *)(rb + 20);
				{ int kr4 = mach_msg(lm, 0x11 /* SEND_MSG | SEND_TIMEOUT */, 44, 0, 0, 0, 0); if (qdebug) { out("carender-stub: luma to "); hex(port, 8); out(" kr "); hex((u32)kr4, 8); out("\n"); } }
			} else if (qdebug) { out("carender-stub: luma for unknown pid "); hex(pid, 8); out("\n"); }
		}
		for (i = 8 + len; i < rn; i++) rb[i - 8 - len] = rb[i];
		rn -= 8 + len;
	}
}
static void scan_queues(void)
{
	u32 q, i;

	for (q = 0; q < nwatch; q++) {
		unsigned char *base = (unsigned char *)watch[q].ad;
		u32 best = 0xffffffffu, bseq = 0;

		for (i = 0; i < watch[q].cap; i++) {
			unsigned char *sl = base + 0x1d8 + (u64)i * 0xa0;
			u32 kind = *(volatile u32 *)(sl + 0x44), seq = *(u32 *)(sl + 0x64);

			if (kind != 0 && *(u32 *)(sl + 0x38) != 0 && (best == 0xffffffffu || (int)(seq - bseq) > 0)) { best = i; bseq = seq; }
		}
		if (qdebug && (qdebug++ % 125) == 1) {	/* CARENDER_QDEBUG=1: the queue's slots every second or so */
			out("carender-stub: queue "); hex(watch[q].msg, 4); out(" counter "); hex(*(u32 *)(base + 0x24), 8); out(":");
			for (i = 0; i < watch[q].cap; i++) { unsigned char *sl = base + 0x1d8 + (u64)i * 0xa0; out(" ["); hex(*(u32 *)(sl + 0x44), 2); out(" "); hex(*(u32 *)(sl + 0x38), 4); out(" "); hex(*(u32 *)(sl + 0x64), 4); out("]"); }
			out("\n");
		}
		if (best == 0xffffffffu) continue;
		{
			unsigned char *sl = base + 0x1d8 + (u64)best * 0xa0;
			u32 sid = *(u32 *)(sl + 0x38);

			/* the state of an image at 0x3c (_CAImageQueueCollect_, decompiled): 0 queued, 0x11111111 being shown, 0x22222222 released after it was shown, 0x33333333 released unshown; the client takes the
			 * released ones back (release_image: the drawable is free again) and clears their kind itself */
			if (*(volatile u32 *)(sl + 0x3c) == 0) *(volatile u32 *)(sl + 0x3c) = 0x11111111;
			for (i = 0; i < watch[q].cap; i++) {
				unsigned char *o = base + 0x1d8 + (u64)i * 0xa0;
				u32 st = *(volatile u32 *)(o + 0x3c);

				if (i != best && *(volatile u32 *)(o + 0x44) != 0 && (int)(*(u32 *)(o + 0x64) - bseq) < 0 && (st == 0 || st == 0x11111111))
					*(volatile u32 *)(o + 0x3c) = st == 0x11111111 ? 0x22222222 : 0x33333333;
			}
			if (sid != watch[q].lastsid || bseq != watch[q].lastseq) {
				u32 rec[4];

				rec[0] = watch[q].msg; rec[1] = watch[q].desc; rec[2] = sid; rec[3] = bseq;
				watch[q].lastsid = sid; watch[q].lastseq = bseq;
				ca_send(5, rec, 16, 0, 0);
				if (watch[q].port) {	/* _CACImageQueueDidComposite (MIG simpleroutine 0x9dd4, 44 bytes: NDR, the header's u32 at 0x34, the image's order, its u32 at 0x5c; sent with a send timeout by ImageQueue::did_composite,
							 * disassembled) on the queue's client port: the client collects the images given back and its drawables are free again */
					u32 dc[11], k2;

					for (k2 = 0; k2 < 11; k2++) dc[k2] = 0;
					dc[0] = 0x13; dc[1] = 44; dc[2] = watch[q].port; dc[5] = 0x9dd4; dc[7] = 1;	/* COPY_SEND to the client port; NDR */
					dc[8] = *(u32 *)(base + 0x34); dc[9] = bseq; dc[10] = *(u32 *)(sl + 0x5c);
					mach_msg(dc, 0x11 /* SEND_MSG | SEND_TIMEOUT */, 44, 0, 0, 0, 0);
				}
			}
		}
	}
}

/* the shared memory of a commit (CA::Shmem: the pixels of an Image) arrives as a memory-entry port: map it, and send the bytes like out-of-line data.  The size of an entry is not asked of anybody (the
 * render server knows it from the object that names the memory): the biggest size that mach_vm_map accepts is the size of the entry, found by doubling and halving. */
static int map_kr;	/* the result of the first mapping attempt of the last map_entry (a failure is logged by the caller) */
static int map_entry(u32 port, u64 *addr, u64 *size)
{
	u64 lo = 0, hi = 4096, a = 0;

	map_kr = mach_vm_map(mach_task_self_, &a, 4096, 0, 1, port, 0, 0, 3, 3, 1);
	if (map_kr == 0) mach_vm_deallocate(mach_task_self_, a, 4096);
	a = 0;

	while (hi <= (64ul << 20) && mach_vm_map(mach_task_self_, &a, hi, 0, 1, port, 0, 0, 3, 3, 1) == 0) { mach_vm_deallocate(mach_task_self_, a, hi); lo = hi; hi *= 2; a = 0; }
	if (lo == 0) return -1;
	while (hi - lo > 4096) {
		u64 mid = (lo + (hi - lo) / 2) & ~4095ul;

		a = 0;
		if (mid > lo && mach_vm_map(mach_task_self_, &a, mid, 0, 1, port, 0, 0, 3, 3, 1) == 0) { mach_vm_deallocate(mach_task_self_, a, mid); lo = mid; }
		else hi = mid > lo ? mid : hi - 4096;
	}
	a = 0;
	if (mach_vm_map(mach_task_self_, &a, lo, 0, 1, port, 0, 0, 3, 3, 1) != 0) return -1;
	*addr = a; *size = lo;
	return 0;
}
static void ca_send(u32 type, const void *a, u32 alen, const void *b, u32 blen)
{
	u32 h[2];
	const char *parts[3]; u32 lens[3]; int i;

	ca_connect();
	if (cafd < 0) return;
	h[0] = type; h[1] = alen + blen;
	parts[0] = (const char *)h; lens[0] = 8; parts[1] = a; lens[1] = alen; parts[2] = b; lens[2] = blen;
	for (i = 0; i < 3; i++) {
		u32 done = 0;
		while (done < lens[i]) {
			long w = write(cafd, parts[i] + done, lens[i] - done);
			if (w <= 0) { close(cafd); cafd = -1; return; }	/* WindowServer went away: the next commit connects again */
			done += (u32)w;
		}
	}
}
static void hex(u64 v, int digits) { char b[20]; int i; for (i = 0; i < digits; i++) b[i] = "0123456789abcdef"[(v >> (4 * (digits - 1 - i))) & 15]; b[digits] = 0; out(b); }

/*
 * CASRegisterClient (id 40202 = 0x9d0a), as the QuartzCore of the Mac sends it and reads the answer (found in its code): the request is complex with five port descriptors; the answer (id 0x9d6e) is complex
 * with two send rights, then NDR(8), two numbers, the offset and the count of a byte array (at most 64 bytes, padded to 4) and one more number at the end: size 0x50 + the padded count.
 */
static void
answer_register(u32 *buf, u32 p1, u32 p2, u32 n1, u32 n2, u32 last)
{
	u32 rep[32];
	int i;

	for (i = 0; i < 32; i++) rep[i] = 0;
	rep[0] = 0x80000012; rep[1] = 0x50; rep[2] = buf[2]; rep[5] = 0x9d6e;
	rep[6] = 2;
	rep[7] = p1; rep[8] = 0; rep[9] = 0x00130000;			/* the descriptors: a send right each (copied) */
	rep[10] = p2; rep[11] = 0; rep[12] = 0x00110000;		/* __XRegisterClient: the first descriptor is a copy of the send right of the server (0x13), the second a MOVE_SEND of a new port of this client (0x11) */
	rep[15] = n1; rep[16] = n2;					/* after the NDR (words 13, 14): the two numbers */
	rep[17] = 0; rep[18] = 0;					/* offset, count of the array: empty */
	rep[19] = last;
	mach_msg(rep, 1, 0x50, 0, 0, 0, 0);
}

/* After CASRegisterClient the real render server sends three one-way messages to the client's port (captured on a Mac with SwiftUI/tools/msgtrace.c): ids 0x9dd0, 0x9dd1 (size 36, body 0, 1, 0)
 * and 0x9dd2 (size 40, body 0, 1, 0, 0).  The meaning is not known (the QuartzCore of the client does not commit before them?); which of the two real ports of the request is the client's is not
 * known either, so both get them.  Sent with a copy of the send right (bits 0x13). */
static void
send_registered(u32 port)
{
	u32 m[10];
	int i, k;

	if (port == 0) return;
	for (k = 0; k < 3; k++) {
		for (i = 0; i < 10; i++) m[i] = 0;
		m[0] = 0x13; m[1] = k == 2 ? 40 : 36; m[2] = port; m[5] = 0x9dd0 + k;
		m[7] = 1;							/* body: 0, 1, 0 (and a fourth 0 for the third message) */
		mach_msg(m, 1 | 0x10 /* MACH_SEND_TIMEOUT */, m[1], 0, 0, 0, 0);
	}
	out("carender-stub: sent the three notifications to port "); hex(port, 8); out("\n");
}

/* The messages of the real render server to the fence observer port of a client (CA::Render::Fence::Transaction::Observer::activate and Fence::extract_msg of QuartzCore 26.7.2, REA):
 * complex, one out-of-line descriptor = an array of u64 fence ids.  id 'cfmr' (0x726d6663), size 0x34: after the descriptor two u32 (a time-stamp pair); the client then sends its deferrals (ids 40004 / 40005).
 * id 'gflr' (0x726c6667), size 0x48: after the descriptor 12 bytes, a u64 at 0x38 and a double at 0x40 (the time); it removes the ids from the pending set of the observer and so ends the fence. */
static unsigned long long fence_ids[16];
#define NFENCE 512				/* the fences kept at a time: a ring, the oldest is given up when a new one comes (it was 64 for good: after 64 fences made in the life of the stub every later fence was untracked: never matched in a commit or an ApplyFenceTransaction, never destroyed, and its port stayed in the stub's port table for ever) */
static unsigned long long fence_names[NFENCE];
static unsigned long long pend[16][8], reply_names[8];		/* the names of the fences of every transaction that was applied and whose observer port has not come back with a commit yet (first in, first out) */
static u32 pendn[16], pendp[16], npend, pendhead;


static int
send_fence_msg(u32 port, u32 id, unsigned long long *ids, u32 nids)
{
	u32 m[18];
	int i;

	for (i = 0; i < 18; i++) m[i] = 0;
	m[0] = 0x80000013; m[1] = id == 0x726d6663 ? 52 : 72; m[2] = port; m[5] = id;
	m[6] = 1; *(unsigned long *)&m[7] = (unsigned long)ids; m[9] = 0x01000100; m[10] = nids * 8;
	if (id == 0x726d6663) m[11] = 0;			/* the pid of the server at 0x2c (send_rmfc_msg); 0 and 0 match every deferred commit in CA::Context::send_deferrals */
	return mach_msg(m, 1 | 0x10, m[1], 0, 0, 0, 0);
}

/* 'gflr' as the Mac's client receives it (captured with SwiftUI/tools/msgtrace.c, dispatch_mach_msg_get_msg): complex, size 0x48, two descriptors: the out-of-line names (u64) and a MOVE_SEND port (a fence port for the deferred commits),
 * a u64 at 0x38 and the time (a double, seconds of the host clock) at 0x40.  It is this message, not 'cfmr', that makes the client send its deferred commits (40005 / 40004). */
static int
send_gflr(u32 port, unsigned long long *ids, u32 nids)
{
	u32 m[18], fp = 0;
	static double t0;
	int i;
	double now;

	if (t0 == 0) t0 = 100000.0 - (double)time(0);
	now = t0 + (double)time(0);
	for (i = 0; i < 18; i++) m[i] = 0;
	mach_port_allocate(mach_task_self_, 1, &fp);
	mach_port_insert_right(mach_task_self_, fp, fp, 20);
	m[0] = 0x80000013; m[1] = 72; m[2] = port; m[5] = 0x726c6667; m[6] = 2;
	*(unsigned long *)&m[7] = (unsigned long)ids; m[9] = 0x01000100; m[10] = nids * 8;
	m[11] = fp; m[13] = 0x00110000;
	*(double *)&m[16] = now;
	return mach_msg(m, 1 | 0x10, 72, 0, 0, 0, 0);
}

/* 'cfmr' goes out about 0.5 s after the answer of ApplyFenceTransaction on the Mac (ftimeout_callback of the server, armed in applyTransaction); sent at once the client has no deferred commit yet and ignores it */
static struct { u32 port, n; unsigned long long ids[8]; long due; } delayq[16];
static u32 ndelay;

static void
flush_delayed(void)
{
	u32 i, j;
	long now = time(0);

	for (i = 0; i < ndelay; ) {
		if (delayq[i].due > now) { i++; continue; }
		{
			int k1 = send_gflr(delayq[i].port, delayq[i].ids, delayq[i].n);

			out("carender-stub: gflr sent, kr "); hex((u32)k1, 8); out("\n");
		}
		for (j = i + 1; j < ndelay; j++) delayq[j - 1] = delayq[j];
		ndelay--;
	}
}

/* the entries of this task's port table (darwinator keeps 1024 per task: when it is full mach_port_allocate fails and every client that waits for a new port waits for ever) */
static u32 ports_used(void)
{
	u32 *nm = 0, *ty = 0, nc = 0, tc = 0;

	if (mach_port_names(mach_task_self_, &nm, &nc, &ty, &tc) != 0) return (0);
	if (nm) mach_vm_deallocate(mach_task_self_, (u64)(unsigned long)nm, (u64)nc * 4);
	if (ty) mach_vm_deallocate(mach_task_self_, (u64)(unsigned long)ty, (u64)tc * 4);
	return (nc);
}
static u32 fences[NFENCE], nfence;		/* nfence counts every fence ever made; the fence number n lives in the slot n % NFENCE */

int
main(void)
{
	static u32 buf[4096];
	u32 port = 0, set = 0, p1 = 0, p2 = 0, i, n;
	int kr = bootstrap_check_in(bootstrap_port, "com.apple.CARenderServer", &port);

	signal(13, (void *)1);			/* SIGPIPE ignored: WindowServer may go away */
	out("carender-stub: check-in "); hex((u32)kr, 8); out(" port "); hex(port, 8); out("\n");
	mach_port_allocate(mach_task_self_, 3 /* PORT_SET */, &set);
	mach_port_insert_member(mach_task_self_, port, set);
	mach_port_allocate(mach_task_self_, 1, &p1); mach_port_insert_right(mach_task_self_, p1, p1, 20); mach_port_insert_member(mach_task_self_, p1, set);
	mach_port_allocate(mach_task_self_, 1, &p2); mach_port_insert_right(mach_task_self_, p2, p2, 20); mach_port_insert_member(mach_task_self_, p2, set);
	/* CARENDER_TRACE=1: every message and its words go to the output, the command streams to /tmp/ca.bin and the out-of-line data to /tmp/ca-ool-*.bin (a debugging aid: on a machine with a small /tmp it fills it in seconds, and the output of every commit is a lot of work) */
	int trace = getenv("CARENDER_TRACE") != 0;
	qdebug = getenv("CARENDER_QDEBUG") != 0;
	for (;;) {
		kr = mach_msg(buf, 2 | (ndelay || nwatch || cafd >= 0 ? 0x100 : 0) | 0x100000 /* RCV_MSG | RCV_TIMEOUT (while a cfmr is waiting, image queues are watched, WindowServer may ask) | RCV_LARGE */ | 0x03000000 /* the audit trailer: who sent it */, 0, sizeof(buf), set, ndelay ? 200 : nwatch ? 8 : 50, 0);
		flush_delayed();
		ca_requests();
		scan_queues();
		if (kr == 0x10004003) continue;
		if (kr != 0) { out("carender-stub: receive error "); hex((u32)kr, 8); out("\n"); continue; }
		if (buf[5] == 0x0ca0c7e1 && buf[2] != 0) {	/* the window server asks for a render context of its own (on the Mac WindowServer calls CARenderContextNew, CARenderContextGetId and
							 * CARenderContextGetServerPort for a client's SLSCreateLayerContext (decompiled __XCreateLayerContext of SkyLight) and the client commits to that port): here wsbridge asks
							 * this server, which makes a port for the context, receives on it with the others (the commits carry the context id) and answers: a send right to it + the id */
			static u32 ctx_seed = 0x62c37b8b;
			u32 cp = 0, rp2[11], ctx;

			ctx_seed = ctx_seed * 1103515245u + 12345u;
			ctx = ctx_seed | 1;
			if (mach_port_allocate(mach_task_self_, 1, &cp) == 0 && mach_port_insert_member(mach_task_self_, cp, set) == 0) {
				rp2[0] = 0x80000012; rp2[1] = 44; rp2[2] = buf[2]; rp2[3] = 0; rp2[4] = 0; rp2[5] = buf[5] + 100;
				rp2[6] = 1;				/* one descriptor */
				rp2[7] = cp; rp2[8] = 0; rp2[9] = (20u << 16);	/* port descriptor: MAKE_SEND of the context's port, type 0 */
				rp2[10] = ctx;
				mach_msg(rp2, 1, 44, 0, 0, 0, 0);
				out("carender-stub: render context "); hex(ctx, 8); out(" on port "); hex(cp, 8); out("\n");
			}
			continue;
		}
		if (trace) { out("carender-stub: msg id "); hex(buf[5], 8); out(" size "); hex(buf[1], 8); out(" bits "); hex(buf[0], 8); out(" remote "); hex(buf[2], 8); out(" local "); hex(buf[3], 8); out("\n  "); }
		if (buf[5] >= 0x9c42 && buf[5] <= 0x9c45) {	/* the command streams are kept whole in /tmp/ca.bin: a u32 length, then the message */
			int cf = trace ? open("/tmp/ca.bin", 0x209, 0644) : -1;

			if (cf >= 0) { write(cf, &buf[1], 4); write(cf, buf, buf[1]); close(cf); }
			if (buf[0] & 0x80000000) {		/* the out-of-line data of the commit (an Image's pixels...): /tmp/ca-ool-<message>-<descriptor>.bin */
				static u32 nmsg;
				u32 off = 28, k;

				for (k = 0; k < buf[6] && off + 12 <= buf[1]; k++) {	/* a port descriptor is 12 bytes: the last one of a message ends 12 bytes after its start (with + 16 the last port of a commit was skipped: the image of AppKit's "Help" title) */
					unsigned char *dsc = (unsigned char *)buf + off;

					if (dsc[11] == 1 && off + 16 <= buf[1]) {
						unsigned long ad = *(unsigned long *)dsc;
						u32 sz = *(u32 *)(dsc + 12);
						char nm[40] = "/tmp/ca-ool-00-0.bin";
						int of;

						nm[12] = '0' + (nmsg / 10) % 10; nm[13] = '0' + nmsg % 10; nm[15] = '0' + k;
						of = trace ? open(nm, 0x601, 0644) : -1;
						if (of >= 0) { write(of, (void *)ad, sz); close(of); }
						{ u32 hd[2]; hd[0] = nmsg; hd[1] = k; ca_send(2, hd, 8, (void *)ad, sz); }
						mach_vm_deallocate(mach_task_self_, (u64)ad, ((u64)sz + 4095) & ~4095ull);	/* the out-of-line memory of the message is the stub's own copy: given back once it is sent (every commit of a menu left 100 kB mapped, the address space and the mapping table filled) */
						off += 16;
					} else {
						if (dsc[11] == 0 && *(u32 *)dsc != 0 && (buf[5] != 0x9c42 || dsc[10] != 0x12)) {	/* a port: a memory entry (the shared memory of an Image)? */
							u64 ad = 0, sz = 0;

							int mr = map_entry(*(u32 *)dsc, &ad, &sz);

							if (mr != 0 && (map_kr != 4 || *(u32 *)dsc == 0xffffffffu)) {	/* a port that is no memory entry (kr 4: a client port, a fence) is normal; a dead name (darwinator's table of names was full) or any other failure is not: log the first ones */
								static u32 nfail;

								if (nfail++ < 200) { out("carender-stub: map failed: msg "); hex(nmsg, 4); out(" desc "); hex(k, 4); out(" name "); hex(*(u32 *)dsc, 8); out(" kr "); hex((u32)map_kr, 8); out(" disp "); hex(dsc[10], 2); out("\n"); }
							}

							if (trace) { out("carender-stub: port descriptor "); hex(k, 4); out(" name "); hex(*(u32 *)dsc, 8); out(mr == 0 ? " mapped, size " : " is not a memory entry "); hex((u32)sz, 8); out("\n"); }
							if (mr == 0) {
								u32 hd[2]; hd[0] = nmsg; hd[1] = k;
								if (trace) {	/* the first bytes of every shared memory of a commit: /tmp/ca-shm-<message>-<descriptor>.bin (the layout of an image queue was found this way) */
									char nm2[40] = "/tmp/ca-shm-00-0.bin";
									int of2;

									nm2[12] = '0' + (nmsg / 10) % 10; nm2[13] = '0' + nmsg % 10; nm2[15] = '0' + k;
									of2 = open(nm2, 0x601, 0644);
									if (of2 >= 0) { write(of2, (void *)ad, sz > 0x1000 ? 0x1000 : sz); close(of2); }
								}
								ca_send(2, hd, 8, (void *)ad, (u32)sz);
								keep_recent(nmsg, k, ad, sz);	/* kept mapped for a while: WindowServer may name it as an image queue */
								mach_port_destroy(mach_task_self_, *(u32 *)dsc);	/* the memory entry's name is not needed once it is mapped: ~110 of them came with every opening of a Finder menu and were never given back, and
													 * after about five openings the next entries could not be mapped (the window server got 10 of 59 images of a commit: rows without their text) */
							}
						}
						off += 12;
					}
				}
				cur_msgno = nmsg;
				nmsg++;
			}
			{	/* with the pid of the sender (word 10 of the audit trailer, after the message): WindowServer keeps a scene and a window for each client */
				u32 tr = (buf[1] + 3) / 4, pid[1];

				pid[0] = tr + 10 < sizeof(buf) / 4 ? buf[tr + 10] : 0;
				ca_send(3, pid, 4, buf, buf[1]);
			}
		}
		n = buf[1] / 4; if (n > 4000) n = 4000;
		if (trace) { for (i = 6; i < n; i++) { hex(buf[i], 8); out(i % 8 == 5 ? "\n  " : " "); }
		out("\n"); }
		{
			/* the simple answers (found in the code of QuartzCore that sends the request and reads the answer): the id of the request, the size of the answer, the numbers that follow the return code */
			static const struct { u32 id, size, v[4]; } simple[] = {
				{ 0x9d3e, 0x28, { 16, 0, 0, 0 } },			/* CARenderServerGetNeededAlignment */
				{ 0x9d51, 0x30, { 16384, 16384, 0, 0 } },		/* CARenderServerGetMaxRenderableIOSurfaceSize */
			};
			u32 k, rp[16];

			for (k = 0; k < sizeof(simple) / sizeof(simple[0]); k++)
				if (simple[k].id == buf[5]) {
					for (i = 0; i < 16; i++) rp[i] = 0;
					rp[0] = 0x12; rp[1] = simple[k].size; rp[2] = buf[2]; rp[5] = buf[5] + 100;
					for (i = 0; i < 4 && 9 + i < simple[k].size / 4; i++) rp[9 + i] = simple[k].v[i];
					mach_msg(rp, 1, simple[k].size, 0, 0, 0, 0);
					out("carender-stub: answered "); hex(buf[5], 8); out("\n");
				}
		}
		if (buf[5] == 0x9d27 && buf[2] != 0) {	/* CASGetDisplays (_CASGetDisplays, decompiled): answer 0x9d8b, complex, 0x38 bytes: one out-of-line descriptor with a property list (an array of dictionaries kCADisplayName,
							 * kCADisplayDeviceName, kCADisplayId: query_displays), NDR, the byte count again.  The Mac's server gives an application no display: [CADisplay displays] is empty there
							 * (measured on macOS 26.7.2, from a terminal and as a GUI agent), so the list here is an empty array */
			static const char pl[] = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><plist version=\"1.0\"><array/></plist>";
			u32 rp3[14], kr3;

			for (i = 0; i < 14; i++) rp3[i] = 0;
			rp3[0] = 0x80000012; rp3[1] = 0x38; rp3[2] = buf[2]; rp3[5] = 0x9d8b;
			rp3[6] = 1;					/* one descriptor */
			*(unsigned long *)&rp3[7] = (unsigned long)pl;	/* out of line: address, then copy = physical (0), type 1 at byte 11, size */
			rp3[9] = (1u << 24); rp3[10] = sizeof(pl) - 1;
			rp3[11] = 0; rp3[12] = 1;			/* NDR */
			rp3[13] = sizeof(pl) - 1;
			kr3 = mach_msg(rp3, 1, 0x38, 0, 0, 0, 0);
			out("carender-stub: displays answered "); hex((u32)kr3, 8); out("\n");
		}
		if (buf[5] >= 0x9c42 && buf[5] <= 0x9c45 && (buf[0] & 0x1f) == 0x12 && buf[2] != 0) {	/* a command stream with a reply port in the header (CA::Render::Encoder::send_message with a reply: CAImageQueueCommit, the
										 * registration of a CAMetalLayer's drawable): the client waits on that port for a message of at most 0x5c bytes, then destroys it (disassembled) */
			u32 ack[6], kr2;

			ack[0] = 0x12; ack[1] = 24; ack[2] = buf[2]; ack[3] = 0; ack[4] = 0; ack[5] = buf[5] + 100;
			kr2 = mach_msg(ack, 1, 24, 0, 0, 0, 0);
			out("carender-stub: command stream answered "); hex((u32)kr2, 8); out("\n");
		}
		if (buf[5] >= 0x9c42 && buf[5] <= 0x9c45 && (buf[0] & 0x80000000) && buf[6] >= 1) {	/* a commit with a send-once right among its descriptors (the client waits on it: no new commit before the answer): an empty message to it.  The descriptors are 12 bytes (port) or 16 (out of line memory) */
			u32 k, off = 7;		/* word index of the first descriptor */
			u32 obs[8], obsk[8], nobs = 0, nm = 0;


			for (k = 0; k < buf[6] && off + 3 <= 64; k++) {
				u32 type = (buf[off + 2] >> 24) & 0xff, disp = (buf[off + 2] >> 16) & 0xff;

				if (type == 0 && disp == 0x12) {
					u32 ack[6], kr2;

					ack[0] = 0x12; ack[1] = 24; ack[2] = buf[off]; ack[3] = 0; ack[4] = 0; ack[5] = 0;
					kr2 = mach_msg(ack, 1, 24, 0, 0, 0, 0);
					out("carender-stub: commit acknowledged "); hex((u32)kr2, 8); out("\n");
				}
				if (type == 0 && disp == 0x11) {		/* a port of the commit: a fence that this stub made (its name goes to the observers below), or the observer port of the client */
					u32 n;
					int mine = 0;

					for (n = 0; n < NFENCE; n++)
						if (fences[n] != 0 && fences[n] == buf[off]) { mine = 1; fences[n] = 0; if (nm < 16) fence_ids[nm++] = fence_names[n]; }
					if (mine) {
						out("carender-stub: fence completed "); hex(buf[off], 8); out("\n");
						mach_port_destroy(mach_task_self_, buf[off]);		/* the right is given up: a client that waits for the last sender to go (or for the dead name) goes on */
					} else if (nobs < 8) { obsk[nobs] = k; obs[nobs++] = buf[off]; }
				}
				off += type == 1 ? 4 : 3;
			}
			/* what the real server does with the names (send_rmfc_msg / send_rlfg_msg of QuartzCore): the observer ports of the client get 'cfmr' (the client sends its deferred commits) and then 'gflr' (the fences are released) */
			for (k = 0; k < nobs; k++) {
				unsigned long long *ids = fence_ids;
				u32 cnt = nm;
				int k1, k2;

				u32 pp = 0;

				if (npend > 0) { ids = pend[pendhead]; cnt = pendn[pendhead]; pp = pendp[pendhead]; pendhead = (pendhead + 1) % 16; npend--; }
				if (cnt == 0) continue;
				k1 = 0; k2 = 0; (void)pp;
				out("carender-stub: fence messages sent to "); hex(obs[k], 8); out(" names "); hex(cnt, 1); out(" kr "); hex((u32)k1, 8); out(" "); hex((u32)k2, 8); out("\n");
			}
			for (k = 0; k < nobs; k++) keep_port(cur_msgno, obsk[k], obs[k]);	/* kept a while, then destroyed: WindowServer may name one as an image queue's client port */
		}
		if (buf[5] == 0x9d11 && buf[2] != 0) {			/* ApplyFenceTransaction (__XApplyFenceTransaction of QuartzCore: the request has 2 descriptors, an array of ports and an array of u32; the answer is complex, size 0x70, 4 descriptors: two out-of-line arrays (u64 names, u32 ids: empty here), the receive right of a new port (the client's fence observer listens on it: Observer::activate -> dispatch_mach_connect) and a send right to it (the client puts it into its commits, the server writes 'cfmr' / 'gflr' to it), NDR, four u32) */
			u32 op = 0, am[28];

			u32 nn = 0, pc = buf[10], q;
			u32 *pl = (u32 *)*(unsigned long *)&buf[7];
			unsigned long long *slot = npend < 16 ? pend[(pendhead + npend) % 16] : reply_names;

			if (buf[6] >= 1 && pl != 0) for (q = 0; q < pc && q < buf[17] && nn < 8; q++) {
				u32 n;
				for (n = 0; n < NFENCE; n++) if (fences[n] == pl[q] && fences[n] != 0) { slot[nn++] = fence_names[n]; break; }
			}
			if (slot != reply_names) { pendp[(pendhead + npend) % 16] = 0; pendn[(pendhead + npend++) % 16] = nn; }
			for (q = 0; q < nn; q++) reply_names[q] = slot[q];
			mach_port_allocate(mach_task_self_, 1, &op);
			mach_port_insert_right(mach_task_self_, op, op, 20);
			mach_port_insert_right(mach_task_self_, op, op, 20);		/* a second send right: the stub keeps it to write to the observer, the first one is moved to the client */
			for (i = 0; i < 28; i++) am[i] = 0;
			am[0] = 0x80000012; am[1] = 0x70; am[2] = buf[2]; am[5] = 0x9d11 + 100; am[6] = 4;
			*(unsigned long *)&am[7] = (unsigned long)reply_names; am[9] = 0x01000100; am[10] = nn * 8;	/* the names of the fences of the transaction (not deallocated: the memory is ours) */
			{	/* the u32 array of the answer: the ids of the contexts, grouped per fence and ended by 0, then those of the batch (the request has them in the same shape: echoed) */
				static u32 idecho[64];
				u32 *src = (u32 *)*(unsigned long *)&buf[11], cnt = buf[19] < 64 ? buf[19] : 64, z;

				if (buf[6] >= 2 && src != 0) for (z = 0; z < cnt; z++) idecho[z] = src[z]; else cnt = 0;
				*(unsigned long *)&am[11] = (unsigned long)idecho; am[13] = 0x01000100; am[14] = cnt * 4; am[24] = cnt;
			}
			am[23] = nn;						/* the count of the names, again as a number (0x5c: __XApplyFenceTransaction writes the count of the array there, the client reads it) */
			am[15] = op; am[17] = 0x00100000;			/* MOVE_RECEIVE */
			am[18] = 0; am[20] = 0x00110000;			/* the batch port: none (no batch: the transaction has only fences) */
			am[22] = 1;						/* NDR */
			mach_msg(am, 1, 0x70, 0, 0, 0, 0);
			out("carender-stub: answered the fence transaction, observer port "); hex(op, 8); out("\n");
			if (nn > 0 && ndelay < 16) {		/* cfmr later (see flush_delayed) */
				u32 z;

				delayq[ndelay].port = op; delayq[ndelay].n = nn; delayq[ndelay].due = time(0);
				for (z = 0; z < nn; z++) delayq[ndelay].ids[z] = reply_names[z];
				ndelay++;
				if (npend > 0) pendp[(pendhead + npend - 1) % 16] = op;
			}
		}
		if (buf[5] == 0x9d09 && (buf[0] & 0x80000000) && buf[6] == 1 && ((buf[9] >> 16) & 0xff) == 0x12) {	/* CASSynchronize (__XSynchronize / _CASSynchronize of QuartzCore 26.7.2, REA): complex, size 0x44, one port descriptor (the client's send-once right, word 7), NDR, five u32 at 0x30: a, b, c = the sequence number of the commit that the client waits for, d, e.
			 * CA::Context::synchronize (the client: CABackingStoreSynchronize before every redraw of a layer's backing store) waits for the answer on that port, id 'sync' (0x73796e63), size 0x24, three u32 (CA::Render::send_synchronize_reply: b, the last applied sequence number,
			 * the last painted one); wait_for_synchronize gives up after 1000 ms and the caller tries again nine times: with no answer every redraw of a control that is being tracked (an NSSlider's knob during a drag, a pressed segmented control) stopped the main thread for about ten seconds.
			 * Everything a client commits is applied at once here, so the answer is immediate: c in both places (the client succeeds when the third value is not below c). */
			u32 sm[9], ks, i2;

			for (i2 = 0; i2 < 9; i2++) sm[i2] = 0;
			sm[0] = 0x12; sm[1] = 0x24; sm[2] = buf[7]; sm[5] = 0x73796e63; sm[6] = buf[13]; sm[7] = buf[14]; sm[8] = buf[14];
			ks = (u32)mach_msg(sm, 1, 0x24, 0, 0, 0, 0);
			{ static u32 nsync; nsync++; if (ks != 0 || nsync <= 3) { out("carender-stub: synchronize answered, seq "); hex(buf[14], 8); out(" kr "); hex(ks, 8); out("\n"); } }
			continue;
		}
		if (buf[5] == 0x9d13 && buf[2] != 0) {			/* CASCreateSlot (-[CAContext createSlot] sends it to the port of the context and waits; __XCreateSlot of QuartzCore 26.7.2, REA): header only (the audit trailer is checked, at least 0x20),
								 * answer 0x9d77, simple, size 0x28: return code at 0x20, the slot at 0x24.  CA::Render::Context::new_slot picks a random 32-bit number that is not 0 and not in the process-wide slot table and
								 * records it in the context; an unknown context port gives size 0x24 and the code 0x38; a slot of 0 would give the code 5.  HIServices' drag builds the dictionary of the drag image
								 * with a slot (BuildIPCPackage > CDImageComponent dictionaryRepresentationInCAContext:): with no answer the Finder's main thread waited here for ever and the drag never moved or ended */
			static u32 slot_tab[4096], slot_n, slot_seed;
			u32 q, known = 0, slot = 0, sp[10];

			for (q = 0; q < NCTX; q++) if (ctxs[q].port != 0 && ctxs[q].port == buf[3]) known = 1;
			for (i = 0; i < 10; i++) sp[i] = 0;
			sp[0] = 0x12; sp[2] = buf[2]; sp[5] = 0x9d13 + 100;
			if (!known) { sp[1] = 0x24; sp[8] = 0x38; }
			else {
				if (slot_seed == 0) slot_seed = (u32)time(0) * 2654435761u | 1;
				do {
					slot_seed ^= slot_seed << 13; slot_seed ^= slot_seed >> 17; slot_seed ^= slot_seed << 5; slot = slot_seed;
					for (q = 0; q < slot_n && q < 4096; q++) if (slot_tab[q] == slot) { slot = 0; break; }
				} while (slot == 0);
				slot_tab[slot_n++ % 4096] = slot;			/* the oldest slots are forgotten in a ring (nothing frees them here) */
				sp[1] = 0x28; sp[9] = slot;
			}
			mach_msg(sp, 1, sp[1], 0, 0, 0, 0);
			out("carender-stub: created slot "); hex(slot, 8); out(known ? "\n" : " (unknown context)\n");
		}
		if (buf[5] == 0x9d10 && buf[2] != 0) {			/* CASCreateFencePort: the answer carries a send right to a new port (a fence: nothing waits on it here) */
			u32 fp = 0, fm[16], slot = nfence % NFENCE;
			int ka = mach_port_allocate(mach_task_self_, 1, &fp), kb = 0, kc = 0, kr3;

			if (ka == 0) { kb = mach_port_insert_right(mach_task_self_, fp, fp, 20); kc = mach_port_insert_member(mach_task_self_, fp, set); }
			if (ka != 0 || kb != 0) {				/* no port (the table of the stub is full): an answer that carries no port ends the client's wait (CAFenceHandle gets none); a port descriptor that names nothing made the reply fail and the client wait for ever */
				out("carender-stub: fence port NOT made, allocate "); hex((u32)ka, 8); out(" insert right "); hex((u32)kb, 8); out(" fences made "); hex(nfence, 8); out(" ports "); hex(ports_used(), 8); out("\n");
				if (ka == 0) mach_port_destroy(mach_task_self_, fp);
				for (i = 0; i < 16; i++) fm[i] = 0;
				fm[0] = 0x12; fm[1] = 36; fm[2] = buf[2]; fm[5] = 0x9d10 + 100; fm[6] = 0; fm[7] = 1; fm[8] = (u32)-300;	/* MIG_BAD_ARGUMENTS-like: the reply of a MIG routine that failed */
				mach_msg(fm, 1, 36, 0, 0, 0, 0);
				continue;
			}
			if (fences[slot] != 0) mach_port_destroy(mach_task_self_, fences[slot]);	/* the ring is full: the oldest fence is given up (a client that waits for it goes on) */
			fence_names[slot] = 0x1000000000ULL + nfence + 1; fences[slot] = fp; nfence++;
			for (i = 0; i < 16; i++) fm[i] = 0;
			fm[0] = 0x80000012; fm[1] = 0x38; fm[2] = buf[2]; fm[5] = 0x9d10 + 100;
			fm[6] = 1; fm[7] = fp; fm[8] = 0; fm[9] = 0x00130000;
			fm[10] = 0; fm[11] = 1;						/* NDR */
			*(unsigned long long *)&fm[12] = fence_names[slot];	/* __XCreateFencePort (QuartzCore): no return code on success, the u64 name of the fence at 0x30, size 0x38 */
			kr3 = mach_msg(fm, 1, 0x38, 0, 0, 0, 0);
			if (kr3 != 0 || kc != 0) { out("carender-stub: fence port made, reply "); hex((u32)kr3, 8); out(" set "); hex((u32)kc, 8); out("\n"); }
			else if ((nfence & 15) == 0) { out("carender-stub: fence port made, fences "); hex(nfence, 8); out(" ports in the table "); hex(ports_used(), 8); out("\n"); }
			else out("carender-stub: fence port made\n");
		}
		if (buf[5] == 0x9d0b) {			/* CASDeleteClient: the client released its CAContext.  The render server deletes the context; WindowServer is told (record 4: pid, context id) and frees its layers, images and window; the port of the context is given up */
			u32 q, tr = (buf[1] + 3) / 4;

			for (q = 0; q < NCTX; q++)
				if (ctxs[q].port != 0 && ctxs[q].port == buf[3]) {
					u32 rec[2];

					rec[0] = tr + 10 < sizeof(buf) / 4 ? buf[tr + 10] : 0; rec[1] = ctxs[q].id;
					ca_send(4, rec, 8, 0, 0);
					out("carender-stub: client "); hex(rec[1], 8); out(" deleted by pid "); hex(rec[0], 8); out("\n");
					mach_port_destroy(mach_task_self_, ctxs[q].port);
					ctxs[q].port = 0; ctxs[q].id = 0;
					break;
				}
		}
		if (buf[5] == 0x9d0a) {
			static u32 client_id = 1;		/* the two numbers of the answer: the id of the client; the commits of its contexts carry it and SetWindowLayerContext names it (they were always 1: every client looked the same) */

			client_id++;
			{
				u32 cp = 0;

				mach_port_allocate(mach_task_self_, 1, &cp);
				mach_port_insert_right(mach_task_self_, cp, cp, 20);
				mach_port_insert_member(mach_task_self_, cp, set);	/* the commands of this client (40004 / 40005 ...) arrive on its own port */
				{ u32 q, at = NCTX; for (q = 0; q < NCTX; q++) if (ctxs[q].port == 0) { at = q; break; } if (at == NCTX) { at = nctx_ring++ % NCTX; mach_port_destroy(mach_task_self_, ctxs[at].port); } ctxs[at].port = cp; ctxs[at].id = client_id; }
				answer_register(buf, p1, cp, client_id, client_id, 0);
			}
			if (buf[0] & 0x80000000) { send_registered(buf[7]); send_registered(buf[10]); }
			{	/* the client's port by its pid (word 10 of the audit trailer) */
				u32 tr = (buf[1] + 3) / 4, pid = tr + 10 < 4000 ? buf[tr + 10] : 0, j, slot = nclients < 64 ? nclients : 63;
				for (j = 0; j < nclients && j < 64; j++) if (clients[j].pid == pid) slot = j;
				clients[slot].pid = pid; clients[slot].port = buf[10]; if (slot == nclients && nclients < 64) nclients++;
				if (qdebug) { out("carender-stub: client pid "); hex(pid, 8); out(" port "); hex(buf[10], 8); out(" ports "); hex(buf[7], 8); out(" "); hex(buf[13], 8); out(" "); hex(buf[16], 8); out("\n"); }
			}
			out("carender-stub: answered the register, client "); hex(client_id, 8); out("\n");
		}
	}
}
