/* runningboardd of pearOS: the service com.apple.runningboard (the job of the Mac's /System/Library/LaunchDaemons/com.apple.runningboardd.plist), wire-compatible
 * with the Mac's runningboardd for what the clients of pearOS ask (RunningBoardServices: XPC dictionaries {rbs_selector, rbs_argument_N}, objects in the
 * BSXPC coding {bsx_class, ivars}; research/docs/RUNNINGBOARD-WIRE.md):
 *  - handshakeWithRequest: the RBSHandshakeResponse with the RBSProcessHandle of the caller.  Its identity is what the Mac's daemon gives (captured on
 *    the Mac VM): RBSOSServiceProcessIdentity {_jobLabel, _type 2, _auid, _pid 0} for a process that launchd started as a job (FrontBoard then allows
 *    the reconnection of scenes: -[RBSProcessHandle hasConsistentLaunchdJob]), RBSOpaqueProcessIdentity {"anon<name>(uid)"} for any other one.  The
 *    audit token is the caller's, as a keyed archive of BSAuditToken.  The job of a pid comes from launchd's pid files (/var/run/pearos-jobs/<label>.pid).
 *  - lookupHandleForPredicate:error: the handle of a pid (lookup_handle); executeLaunchRequest:error: for an existing process, and for a new application, which it starts (launch_request).
 *  - void_*: an empty reply; acquireAssertionWithDescriptor:error: the Mac's refusal for a client without the roles entitlement; anything else: the
 *    connection ends (the client is told that no answer comes).
 * Our own code (BSD-2-Clause).  Freestanding: libSystem of the Mac at run time. */
typedef void *xpc_object_t;
typedef void *dq;
extern void dispatch_async(dq q, void (^b)(void));
extern xpc_object_t xpc_connection_create_mach_service(const char *name, dq q, unsigned long flags);
extern void xpc_connection_set_event_handler(xpc_object_t c, void (^h)(xpc_object_t));
extern void xpc_connection_resume(xpc_object_t c);
extern void xpc_connection_cancel(xpc_object_t c);
extern void xpc_release(xpc_object_t o);
extern void xpc_retain(xpc_object_t o);
extern void xpc_dictionary_set_string(xpc_object_t d, const char *k, const char *v);
extern void xpc_connection_send_message(xpc_object_t c, xpc_object_t m);
extern xpc_object_t xpc_dictionary_create_reply(xpc_object_t m);
extern void xpc_dictionary_set_uint64(xpc_object_t d, const char *k, unsigned long v);
extern void xpc_dictionary_set_int64(xpc_object_t d, const char *k, long v);
extern void xpc_dictionary_set_value(xpc_object_t d, const char *k, xpc_object_t v);
extern xpc_object_t xpc_dictionary_create(const char *const *keys, const xpc_object_t *values, unsigned long count);
extern const char *xpc_dictionary_get_string(xpc_object_t d, const char *k);
extern xpc_object_t xpc_dictionary_get_value(xpc_object_t d, const char *k);
extern xpc_object_t xpc_data_create(const void *b, unsigned long n);
extern xpc_object_t xpc_bool_create(int v);
extern xpc_object_t xpc_array_create(const xpc_object_t *objects, unsigned long count);
extern int xpc_connection_get_pid(xpc_object_t c);
extern unsigned int xpc_connection_get_euid(xpc_object_t c);
extern void xpc_connection_get_audit_token(xpc_object_t c, void *token);
extern void *xpc_get_type(xpc_object_t o);
extern const struct _xpc_type_s _xpc_type_connection, _xpc_type_dictionary;
extern dq dispatch_queue_create(const char *label, void *attr);
extern void dispatch_main(void);
extern long write(int fd, const void *buf, unsigned long n);
extern long read(int fd, void *buf, unsigned long n);
extern int open(const char *path, int flags, ...);
extern int close(int fd);
extern void *opendir(const char *name) __asm("_opendir$INODE64");
extern struct rb_dirent { unsigned long long d_ino, d_seekoff; unsigned short d_reclen, d_namlen; unsigned char d_type; char d_name[1024]; } *readdir(void *dir) __asm("_readdir$INODE64");
extern int closedir(void *dir);
extern int proc_pidpath(int pid, void *buf, unsigned int size);
extern int proc_pidinfo(int pid, int flavor, unsigned long long arg, void *buf, int size);
extern long xpc_dictionary_get_int64(xpc_object_t d, const char *k);
extern unsigned long time(void *t);
extern char *xpc_copy_description(xpc_object_t o);
extern void free(void *p);

extern int fork(void);
extern int execve(const char *path, char *const argv[], char *const envp[]);
extern void _exit(int status) __attribute__((noreturn));
extern int setuid(unsigned int uid);
extern int setgid(unsigned int gid);
extern int setsid(void);
extern int dup2(int from, int to);
extern int chdir(const char *path);
extern int getgrouplist(const char *name, int basegid, int *groups, int *ngroups);
extern int setgroups(int ngroups, const unsigned int *gidset);
extern struct rb_passwd { char *pw_name, *pw_passwd; unsigned int pw_uid, pw_gid; long pw_change; char *pw_class, *pw_gecos, *pw_dir, *pw_shell; long pw_expire; } *getpwuid(unsigned int uid);
extern void (*signal(int sig, void (*fn)(int)))(int);
extern void *malloc(unsigned long n);
extern const char *xpc_string_get_string_ptr(xpc_object_t o);
extern int xpc_dictionary_apply(xpc_object_t d, int (^applier)(const char *key, xpc_object_t value));

static void out(const char *s) { unsigned long n = 0; while (s[n]) n++; write(2, s, n); }
static int streq(const char *a, const char *b) { while (*a && *a == *b) { a++; b++; } return *a == *b; }
static unsigned long slen(const char *s) { unsigned long n = 0; while (s[n]) n++; return n; }

static const unsigned char rbs_archive[278] = {0x62,0x70,0x6c,0x69,0x73,0x74,0x30,0x30,0xd4,0x01,0x02,0x03,0x04,0x05,0x06,0x07,0x0a,0x58,0x24,0x76,0x65,0x72,0x73,0x69,0x6f,0x6e,0x59,0x24,0x61,0x72,0x63,0x68,0x69,0x76,0x65,0x72,0x54,0x24,0x74,0x6f,0x70,0x58,0x24,0x6f,0x62,0x6a,0x65,0x63,0x74,0x73,0x12,0x00,0x01,0x86,0xa0,0x5f,0x10,0x0f,0x4e,0x53,0x4b,0x65,0x79,0x65,0x64,0x41,0x72,0x63,0x68,0x69,0x76,0x65,0x72,0xd1,0x08,0x09,0x55,0x33,0x35,0x37,0x37,0x30,0x80,0x01,0xa4,0x0b,0x0c,0x11,0x12,0x55,0x24,0x6e,0x75,0x6c,0x6c,0xd2,0x0d,0x0e,0x0f,0x10,0x56,0x24,0x63,0x6c,0x61,0x73,0x73,0x5b,0x5f,0x61,0x75,0x64,0x69,0x74,0x54,0x6f,0x6b,0x65,0x6e,0x80,0x03,0x80,0x02,0x4f,0x10,0x20,0xf5,0x01,0x00,0x00,0xf5,0x01,0x00,0x00,0x14,0x00,0x00,0x00,0xf5,0x01,0x00,0x00,0x14,0x00,0x00,0x00,0x2e,0x4e,0x00,0x00,0xc0,0x87,0x01,0x00,0x61,0xcb,0x00,0x00,0xd2,0x13,0x14,0x15,0x16,0x5a,0x24,0x63,0x6c,0x61,0x73,0x73,0x6e,0x61,0x6d,0x65,0x58,0x24,0x63,0x6c,0x61,0x73,0x73,0x65,0x73,0x5c,0x42,0x53,0x41,0x75,0x64,0x69,0x74,0x54,0x6f,0x6b,0x65,0x6e,0xa2,0x17,0x18,0x5c,0x42,0x53,0x41,0x75,0x64,0x69,0x74,0x54,0x6f,0x6b,0x65,0x6e,0x58,0x4e,0x53,0x4f,0x62,0x6a,0x65,0x63,0x74,0x08,0x11,0x1a,0x24,0x29,0x32,0x37,0x49,0x4c,0x52,0x54,0x59,0x5f,0x64,0x6b,0x77,0x79,0x7b,0x9e,0xa3,0xae,0xb7,0xc4,0xc7,0xd4,0x00,0x00,0x00,0x00,0x00,0x00,0x01,0x01,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x19,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0xdd};
static const unsigned char rbs_error[492] = {0x62,0x70,0x6c,0x69,0x73,0x74,0x30,0x30,0xd4,0x01,0x02,0x03,0x04,0x05,0x06,0x07,0x0a,0x58,0x24,0x76,0x65,0x72,0x73,0x69,0x6f,0x6e,0x59,0x24,0x61,0x72,0x63,0x68,0x69,0x76,0x65,0x72,0x54,0x24,0x74,0x6f,0x70,0x58,0x24,0x6f,0x62,0x6a,0x65,0x63,0x74,0x73,0x12,0x00,0x01,0x86,0xa0,0x5f,0x10,0x0f,0x4e,0x53,0x4b,0x65,0x79,0x65,0x64,0x41,0x72,0x63,0x68,0x69,0x76,0x65,0x72,0xd1,0x08,0x09,0x55,0x33,0x36,0x31,0x39,0x30,0x80,0x01,0xa8,0x0b,0x0c,0x15,0x16,0x1e,0x1f,0x20,0x26,0x55,0x24,0x6e,0x75,0x6c,0x6c,0xd4,0x0d,0x0e,0x0f,0x10,0x11,0x12,0x13,0x14,0x56,0x4e,0x53,0x43,0x6f,0x64,0x65,0x5a,0x4e,0x53,0x55,0x73,0x65,0x72,0x49,0x6e,0x66,0x6f,0x58,0x4e,0x53,0x44,0x6f,0x6d,0x61,0x69,0x6e,0x56,0x24,0x63,0x6c,0x61,0x73,0x73,0x10,0x01,0x80,0x03,0x80,0x02,0x80,0x07,0x5f,0x10,0x15,0x52,0x42,0x53,0x53,0x65,0x72,0x76,0x69,0x63,0x65,0x45,0x72,0x72,0x6f,0x72,0x44,0x6f,0x6d,0x61,0x69,0x6e,0xd3,0x17,0x18,0x10,0x19,0x1b,0x1d,0x57,0x4e,0x53,0x2e,0x6b,0x65,0x79,0x73,0x5a,0x4e,0x53,0x2e,0x6f,0x62,0x6a,0x65,0x63,0x74,0x73,0xa1,0x1a,0x80,0x04,0xa1,0x1c,0x80,0x05,0x80,0x06,0x5f,0x10,0x18,0x4e,0x53,0x4c,0x6f,0x63,0x61,0x6c,0x69,0x7a,0x65,0x64,0x46,0x61,0x69,0x6c,0x75,0x72,0x65,0x52,0x65,0x61,0x73,0x6f,0x6e,0x5f,0x10,0x48,0x6f,0x72,0x69,0x67,0x69,0x6e,0x61,0x74,0x6f,0x72,0x20,0x64,0x6f,0x65,0x73,0x6e,0x27,0x74,0x20,0x68,0x61,0x76,0x65,0x20,0x65,0x6e,0x74,0x69,0x74,0x6c,0x65,0x6d,0x65,0x6e,0x74,0x20,0x63,0x6f,0x6d,0x2e,0x61,0x70,0x70,0x6c,0x65,0x2e,0x70,0x72,0x69,0x76,0x61,0x74,0x65,0x2e,0x72,0x75,0x6e,0x6e,0x69,0x6e,0x67,0x62,0x6f,0x61,0x72,0x64,0x2e,0x72,0x6f,0x6c,0x65,0x73,0xd2,0x21,0x22,0x23,0x24,0x5a,0x24,0x63,0x6c,0x61,0x73,0x73,0x6e,0x61,0x6d,0x65,0x58,0x24,0x63,0x6c,0x61,0x73,0x73,0x65,0x73,0x5c,0x4e,0x53,0x44,0x69,0x63,0x74,0x69,0x6f,0x6e,0x61,0x72,0x79,0xa2,0x23,0x25,0x58,0x4e,0x53,0x4f,0x62,0x6a,0x65,0x63,0x74,0xd2,0x21,0x22,0x27,0x28,0x57,0x4e,0x53,0x45,0x72,0x72,0x6f,0x72,0xa2,0x27,0x25,0x00,0x08,0x00,0x11,0x00,0x1a,0x00,0x24,0x00,0x29,0x00,0x32,0x00,0x37,0x00,0x49,0x00,0x4c,0x00,0x52,0x00,0x54,0x00,0x5d,0x00,0x63,0x00,0x6c,0x00,0x73,0x00,0x7e,0x00,0x87,0x00,0x8e,0x00,0x90,0x00,0x92,0x00,0x94,0x00,0x96,0x00,0xae,0x00,0xb5,0x00,0xbd,0x00,0xc8,0x00,0xca,0x00,0xcc,0x00,0xce,0x00,0xd0,0x00,0xd2,0x00,0xed,0x01,0x38,0x01,0x3d,0x01,0x48,0x01,0x51,0x01,0x5e,0x01,0x61,0x01,0x6a,0x01,0x6f,0x01,0x77,0x00,0x00,0x00,0x00,0x00,0x00,0x02,0x01,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x29,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x01,0x7a};

/* the label of the launchd job whose process is pid (launchd writes /var/run/pearos-jobs/<label>.pid; daemon(8) -p writes it for the jobs of a user) */
static int
job_of(int pid, char *label, unsigned long max)
{
	void *d = opendir("/var/run/pearos-jobs");
	struct rb_dirent *e;
	int found = 0;

	if (!d) return 0;
	while (!found && (e = readdir(d)) != 0) {
		char path[1100], buf[32];
		unsigned long n = e->d_namlen, i, k = 0;
		int fd, v = 0;
		long r;

		if (n < 5 || !streq(e->d_name + n - 4, ".pid")) continue;
		for (i = 0; "/var/run/pearos-jobs/"[i]; i++) path[k++] = "/var/run/pearos-jobs/"[i];
		for (i = 0; i < n && k < 1090; i++) path[k++] = e->d_name[i];
		path[k] = 0;
		if ((fd = open(path, 0)) < 0) continue;
		r = read(fd, buf, sizeof buf - 1); close(fd);
		if (r <= 0) continue;
		for (i = 0; i < (unsigned long)r && buf[i] >= '0' && buf[i] <= '9'; i++) v = v * 10 + (buf[i] - '0');
		if (v == pid && n - 4 < max) { for (i = 0; i < n - 4; i++) label[i] = e->d_name[i]; label[i] = 0; found = 1; }
	}
	closedir(d);
	return found;
}

/* the RBSProcessHandle of pid (BSXPC coding, as the Mac's daemon sends it in a handshake): tok is its audit token */
static xpc_object_t
make_handle(int pid, unsigned int uid, const unsigned int *tok)
{
	char label[256], path[1024], desc[300];
	xpc_object_t h = xpc_dictionary_create(0, 0, 0), ch = xpc_dictionary_create(0, 0, 0), id = xpc_dictionary_create(0, 0, 0);
	xpc_object_t at = xpc_dictionary_create(0, 0, 0), bu = xpc_dictionary_create(0, 0, 0);
	unsigned char ar[278];
	unsigned long q, k;

	path[0] = 0;
	if (proc_pidpath(pid, path, sizeof path) <= 0) path[0] = 0;
	if (job_of(pid, label, sizeof label)) {
		xpc_dictionary_set_int64(id, "_pid", 0);
		xpc_dictionary_set_string(id, "bsx_class", "RBSOSServiceProcessIdentity");
		xpc_dictionary_set_int64(id, "_type", 2);
		xpc_dictionary_set_string(id, "_jobLabel", label);
		xpc_dictionary_set_int64(id, "_auid", uid);
		out("runningboardd: handshake of a job: "); out(label); out("\n");
	} else {
		const char *base = path;
		char num[16]; int nn = 0; unsigned int u = uid;

		for (q = 0; path[q]; q++) if (path[q] == '/') base = path + q + 1;
		k = 0;
		for (q = 0; "anon<"[q]; q++) desc[k++] = "anon<"[q];
		for (q = 0; base[q] && k < 250; q++) desc[k++] = base[q];
		desc[k++] = '>'; desc[k++] = '(';
		do { num[nn++] = (char)('0' + u % 10); u /= 10; } while (u && nn < 15);
		while (nn) desc[k++] = num[--nn];
		desc[k++] = ')'; desc[k] = 0;
		xpc_dictionary_set_int64(id, "_pid", pid);
		xpc_dictionary_set_string(id, "bsx_class", "RBSOpaqueProcessIdentity");
		xpc_dictionary_set_int64(id, "_auid", uid);
		xpc_dictionary_set_string(id, "_description", desc);
	}
	xpc_dictionary_set_value(ch, "_identity", id);
	xpc_dictionary_set_uint64(ch, "_pid", (unsigned long)pid);
	for (q = 0; q < 278; q++) ar[q] = rbs_archive[q];
	for (q = 0; q < 32; q++) ar[126 + q] = ((unsigned char *)tok)[q];
	xpc_dictionary_set_value(ch, "bsx_archive", xpc_data_create(ar, 278));
	xpc_dictionary_set_string(at, "bsx_index", "35770");			/* the key of the token in the archive */
	xpc_dictionary_set_value(ch, "_bsAuditToken", at);
	xpc_dictionary_set_uint64(ch, "_data", ((unsigned long)pid << 32) | (time(0) & 0xffffffffUL));
	xpc_dictionary_set_string(bu, "bsx_class", "RBSProcessBundle");
	if (path[0]) { xpc_dictionary_set_string(bu, "_executablePath", path); xpc_dictionary_set_string(ch, "_executablePath", path); }
	xpc_dictionary_set_value(ch, "_bundle", bu);
	xpc_dictionary_set_value(h, "_codedHandle", ch);
	xpc_dictionary_set_string(h, "bsx_class", "RBSProcessHandle");
	return h;
}

static void
handshake(xpc_object_t peer, xpc_object_t r)
{
	unsigned int tok[8], q;
	xpc_object_t rv = xpc_dictionary_create(0, 0, 0);

	for (q = 0; q < 8; q++) tok[q] = 0;
	xpc_connection_get_audit_token(peer, tok);
	xpc_dictionary_set_string(rv, "bsx_class", "RBSHandshakeResponse");
	xpc_dictionary_set_value(rv, "success-keys", xpc_array_create(0, 0));
	xpc_dictionary_set_value(rv, "success-values", xpc_array_create(0, 0));
	xpc_dictionary_set_value(rv, "fail-keys", xpc_array_create(0, 0));
	xpc_dictionary_set_value(rv, "fail-values", xpc_array_create(0, 0));
	xpc_dictionary_set_value(rv, "_handle", make_handle(xpc_connection_get_pid(peer), xpc_connection_get_euid(peer), tok));
	xpc_dictionary_set_value(r, "return-value", rv);
}

/* the RBSProcessHandle of pid for another client: its audit token is built the way darwinator builds the token of a task (src/mach_ipc.c: auid -1, euid, egid,
 * ruid, rgid, pid, asid, pidversion 1) from proc_pidinfo PROC_PIDTBSDINFO; the asid of another process is not known here: the caller's is used.  0 when there is no such process */
static xpc_object_t
handle_of_pid(xpc_object_t peer, int pid)
{
	unsigned int bi[34], tok[8], mine[8], q;

	if (pid <= 0 || proc_pidinfo(pid, 3, 0, bi, sizeof bi) < 136) return 0;	/* PROC_PIDTBSDINFO: uid at 20, gid 24, ruid 28, rgid 32 */
	for (q = 0; q < 8; q++) mine[q] = 0;
	xpc_connection_get_audit_token(peer, mine);
	tok[0] = 0xffffffffu; tok[1] = bi[5]; tok[2] = bi[6]; tok[3] = bi[7]; tok[4] = bi[8]; tok[5] = (unsigned int)pid; tok[6] = mine[6]; tok[7] = 1;
	return make_handle(pid, bi[5], tok);
}

/* "a" "=" "b" in memory of its own */
static char *
join(const char *a, const char *sep, const char *b)
{
	unsigned long na = slen(a), ns = slen(sep), nb = slen(b), i;
	char *r = malloc(na + ns + nb + 1);

	if (!r) return 0;
	for (i = 0; i < na; i++) r[i] = a[i];
	for (i = 0; i < ns; i++) r[na + i] = sep[i];
	for (i = 0; i <= nb; i++) r[na + ns + i] = b[i];
	return r;
}

/*
 * A new process for an application (what Launch Services asks when an application is opened from the Dock or the Finder; the request as captured on pearOS: _context has
 * __overrideExecutablePath, __additionalEnvironment, _identity {_applicationJobLabel}).  The Mac's runningboardd hands the job to launchd; our launchd takes no jobs while it runs, so the
 * process is made here: as the user who asked (the audit identity of the connection, never one named in the request), with the environment of the request and the window server's socket, in a
 * session of its own; its pid goes into the job's pid file, which gives it the identity of a launchd job (handshake).  Returns the pid, 0 when nothing was started.
 */
static int
spawn_application(xpc_object_t peer, xpc_object_t cx)
{
	static char *envp[256];
	const char *path = xpc_dictionary_get_string(cx, "__overrideExecutablePath"), *label = 0;
	xpc_object_t env = xpc_dictionary_get_value(cx, "__additionalEnvironment"), id = xpc_dictionary_get_value(cx, "_identity");
	unsigned int uid = xpc_connection_get_euid(peer);
	struct rb_passwd *pw = getpwuid(uid);
	char *argv[2], *user, *home;
	__block int n = 0;
	int pid, i;

	if (!path || path[0] != '/' || !pw) { out("runningboardd: launch request without an executable or for an unknown user\n"); return 0; }
	user = join(pw->pw_name, "", ""); home = join(pw->pw_dir, "", "");
	if (id) label = xpc_dictionary_get_string(id, "_applicationJobLabel");
	if (env)
		xpc_dictionary_apply(env, ^int(const char *key, xpc_object_t value) {
			const char *v = xpc_string_get_string_ptr(value);

			if (v && n < 250) envp[n++] = join(key, "=", v);
			return 1;
		});
	envp[n++] = join("WS_SOCKET", "=", "/var/run/WindowServer.sock");	/* pearOS: where the window server of this machine listens; a later one wins over one of the request */
	envp[n] = 0;
	argv[0] = (char *)path; argv[1] = 0;
	/* the standard descriptors of the application: nothing to read, its messages to one log (opened here, by root; an application whose 0..2 are closed would get them for the first files it opens) */
	int nul = open("/dev/null", 2 /* O_RDWR */), log = open("/var/log/applications.log", 0x209 /* O_WRONLY | O_CREAT | O_APPEND */, 0644);
	/* the groups are looked up here: between fork and execve only system calls (initgroups asks opendirectory over Mach, which a forked child cannot: it waited for ever) */
	int groups[16], ngroups = 16;
	if (getgrouplist(user, (int)pw->pw_gid, groups, &ngroups) < 0 || ngroups > 16) ngroups = 16;
	pid = fork();
	if (pid == 0) {
		setsid();
		if (nul >= 0) { dup2(nul, 0); dup2(nul, 1); dup2(log >= 0 ? log : nul, 2); }
		if (uid != 0 && (setgroups(ngroups, (const unsigned int *)groups) != 0 || setgid(pw->pw_gid) != 0 || setuid(uid) != 0)) _exit(126);
		chdir(home);
		execve(path, argv, envp);
		_exit(127);
	}
	if (nul >= 0) close(nul);
	if (log >= 0) close(log);
	for (i = 0; i < n; i++) free(envp[i]);
	free(user); free(home);
	if (pid <= 0) { out("runningboardd: fork failed\n"); return 0; }
	if (label) {
		char *base = join("/var/run/pearos-jobs/", "", label), *file = base ? join(base, "", ".pid") : 0, num[16], rev[16];
		int fd, k = 0, v = pid, m = 0;

		do { rev[k++] = (char)('0' + v % 10); v /= 10; } while (v && k < 15);
		while (k) num[m++] = rev[--k];
		num[m] = 0;
		if (file && (fd = open(file, 0x601 /* O_WRONLY | O_CREAT | O_TRUNC */, 0644)) >= 0) { write(fd, num, (unsigned long)m); close(fd); }
		free(base); free(file);
	}
	out("runningboardd: started "); out(path); out("\n");
	return pid;
}

/* executeLaunchRequest:error: {rbs_argument_0: RBSLaunchRequest {_context: RBSLaunchContext {_identity, _explanation, _requiredExistingProcess: RBSProcessIdentifier {_pid},
 * _managedEndpointLaunchIdentifiers, ...}}}: what FrontBoard sends for the process of a client scene ("FBProcess", an existing process).  The reply of the Mac's daemon is read
 * by -[RBSConnection executeLaunchRequest:] (disassembled): "return-value" the RBSProcessHandle, "assertion-identifier" when the request had attributes,
 * "managed-endpoint-by-launch-identifier" for the managed endpoints.  an existing process gets its handle; a request to open an application starts it (spawn_application) */
static void
launch_request(xpc_object_t peer, xpc_object_t m, xpc_object_t r)
{
	xpc_object_t a = xpc_dictionary_get_value(m, "rbs_argument_0"), cx = a ? xpc_dictionary_get_value(a, "_context") : 0, ex = cx ? xpc_dictionary_get_value(cx, "_requiredExistingProcess") : 0, h;
	int pid = ex ? (int)xpc_dictionary_get_int64(ex, "_pid") : 0;

	if (pid > 0) {
		out("runningboardd: launch request for an existing process\n");
		if ((h = handle_of_pid(peer, pid)) != 0) xpc_dictionary_set_value(r, "return-value", h);
		return;
	}
	if (cx && (pid = spawn_application(peer, cx)) > 0 && (h = handle_of_pid(peer, pid)) != 0)
		xpc_dictionary_set_value(r, "return-value", h);
}

/* lookupHandleForPredicate:error: {rbs_argument_0: RBSProcessPredicate {_predicate: RBSProcessIdentifierPredicate {_identifier: RBSProcessIdentifier {_pid}}}}
 * (what FrontBoard in ControlCenter asks for the process of a client scene): the handle of that process as "return-value"; none when there is no such process.
 * Its audit token is built the way darwinator builds the token of a task (src/mach_ipc.c: auid -1, euid, egid, ruid, rgid, pid, asid, pidversion 1) from
 * proc_pidinfo PROC_PIDTBSDINFO; the asid of another process is not known here: the caller's is used.  The Mac's daemon answers it only for a client with
 * com.apple.runningboard.process-state (the refusal was captured on the Mac VM); every client of pearOS is answered. */
static void
lookup_handle(xpc_object_t peer, xpc_object_t m, xpc_object_t r)
{
	xpc_object_t a = xpc_dictionary_get_value(m, "rbs_argument_0"), pr = a ? xpc_dictionary_get_value(a, "_predicate") : 0, id = pr ? xpc_dictionary_get_value(pr, "_identifier") : 0;
	const char *cls = pr ? xpc_dictionary_get_string(pr, "bsx_class") : 0;
	int pid;

	if (!id || !cls || !streq(cls, "RBSProcessIdentifierPredicate")) { out("runningboardd: lookupHandleForPredicate: a predicate that is not a pid\n"); return; }
	pid = (int)xpc_dictionary_get_int64(id, "_pid");
	{ char nb[16]; int nn = 0, v = pid; char o[16]; int k = 0; do { nb[nn++] = (char)('0' + v % 10); v /= 10; } while (v && nn < 15); while (nn) o[k++] = nb[--nn]; o[k] = 0; out("runningboardd: handle of pid "); out(o); out("\n"); }
	{ xpc_object_t h = handle_of_pid(peer, pid); if (h) xpc_dictionary_set_value(r, "return-value", h); }
}

static void
serve(xpc_object_t peer, xpc_object_t m)
{
	const char *sel = xpc_dictionary_get_string(m, "rbs_selector");
	xpc_object_t r = xpc_dictionary_create_reply(m);

	if (!r) return;
	if (sel && streq(sel, "handshakeWithRequest:")) { handshake(peer, r); xpc_connection_send_message(peer, r); xpc_release(r); return; }
	if (sel && streq(sel, "saveEndowment:withError:")) {		/* FrontBoard saves a process's endowment for its scenes; -[RBSConnection saveEndowment:withError:] reads "return-value" as an NSNumber (boolValue) */
		xpc_dictionary_set_value(r, "return-value", xpc_bool_create(1));
		xpc_connection_send_message(peer, r); xpc_release(r);
		return;
	}
	if (sel && streq(sel, "executeLaunchRequest:error:")) { launch_request(peer, m, r); xpc_connection_send_message(peer, r); xpc_release(r); return; }
	if (sel && streq(sel, "lookupHandleForPredicate:error:")) { lookup_handle(peer, m, r); xpc_connection_send_message(peer, r); xpc_release(r); return; }
	if (sel && sel[0] == 'v' && sel[1] == 'o' && sel[2] == 'i' && sel[3] == 'd' && sel[4] == '_') { xpc_connection_send_message(peer, r); xpc_release(r); return; }
	if (sel && streq(sel, "acquireAssertionWithDescriptor:error:")) {
		xpc_object_t er = xpc_dictionary_create(0, 0, 0);

		xpc_dictionary_set_value(r, "bsx_archive", xpc_data_create(rbs_error, 492));
		xpc_dictionary_set_string(er, "bsx_index", "36190");
		xpc_dictionary_set_value(r, "__RBSXPCError__", er);
		xpc_connection_send_message(peer, r); xpc_release(r);
		return;
	}
	out("runningboardd: not served: "); out(sel ? sel : "(no selector)"); out("\n");
	{ char *d = xpc_copy_description(m); if (d) { out(d); out("\n"); free(d); } }
	xpc_release(r);
	xpc_connection_cancel(peer);
}

static void
listen_on(const char *name, dq q)
{
	xpc_object_t l = xpc_connection_create_mach_service(name, q, 1);

	xpc_connection_set_event_handler(l, ^(xpc_object_t peer) {
		if (xpc_get_type(peer) != (void *)&_xpc_type_connection) return;
		xpc_retain(peer);
		xpc_connection_set_event_handler(peer, ^(xpc_object_t m) {
			if (xpc_get_type(m) == (void *)&_xpc_type_dictionary) serve(peer, m);
			else xpc_release(peer);
		});
		xpc_connection_resume(peer);
	});
	xpc_connection_resume(l);
}

int
main(void)
{
	dq q = dispatch_queue_create("com.apple.runningboard", 0);

	signal(20 /* SIGCHLD */, (void (*)(int))1 /* SIG_IGN: the applications it starts leave no zombies */);

	listen_on("com.apple.runningboard", q);
	listen_on("com.apple.runningboard.resource_notify", q);
	out("runningboardd: serving com.apple.runningboard\n");
	dispatch_main();
	return 0;
}
