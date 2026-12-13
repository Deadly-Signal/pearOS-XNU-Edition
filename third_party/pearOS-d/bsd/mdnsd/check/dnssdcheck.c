/* SPDX-License-Identifier: BSD-2-Clause */
/*
 * Bonjour as a Mac program sees it: through libSystem's dns_sd calls (no Apple header), register a service, browse for it and wait for our own name to
 * come back.  Exit 0: the daemon behind /var/run/mDNSResponder answers as the Mac's would.
 */
#include <stdint.h>
extern int printf(const char *, ...);
extern int strcmp(const char *, const char *);
extern int poll(void *, unsigned, int);
extern int getpid(void);
extern int snprintf(char *, unsigned long, const char *, ...);

typedef void *DNSServiceRef;
typedef void (*RegisterReply)(DNSServiceRef, uint32_t, int32_t, const char *, const char *, const char *, void *);
typedef void (*BrowseReply)(DNSServiceRef, uint32_t, uint32_t, int32_t, const char *, const char *, const char *, void *);
extern int32_t DNSServiceRegister(DNSServiceRef *, uint32_t, uint32_t, const char *, const char *, const char *, const char *, uint16_t, uint16_t, const void *, RegisterReply, void *);
extern int32_t DNSServiceBrowse(DNSServiceRef *, uint32_t, uint32_t, const char *, const char *, BrowseReply, void *);
extern int DNSServiceRefSockFD(DNSServiceRef);
extern int32_t DNSServiceProcessResult(DNSServiceRef);
extern void DNSServiceRefDeallocate(DNSServiceRef);

static char want[64];
static int registered, found;

static void
on_register(DNSServiceRef r, uint32_t flags, int32_t err, const char *name, const char *type, const char *domain, void *ctx)
{
	(void)r; (void)flags; (void)ctx;
	printf("register: error %d name %s type %s domain %s\n", err, name, type, domain);
	if (!err) registered = 1;
}

static void
on_browse(DNSServiceRef r, uint32_t flags, uint32_t interface, int32_t err, const char *name, const char *type, const char *domain, void *ctx)
{
	(void)r; (void)interface; (void)ctx; (void)domain;
	if (!err && (flags & 2 /* kDNSServiceFlagsAdd */) && !strcmp(name, want)) { found = 1; printf("browse: found %s %s\n", name, type); }
}

static void
pump(DNSServiceRef r, int *flag)
{
	struct { int fd; short events, revents; } p = { DNSServiceRefSockFD(r), 1 /* POLLIN */, 0 };
	for (int i = 0; i < 50 && !*flag; i++)
		if (poll(&p, 1, 200) > 0 && DNSServiceProcessResult(r)) return;
}

int
main(void)
{
	DNSServiceRef reg = 0, br = 0;
	int32_t e;
	snprintf(want, sizeof want, "pearOS check %d", getpid());
	e = DNSServiceRegister(&reg, 0, 0, want, "_pearcheck._tcp", 0, 0, 0x3930 /* port 12345, network order */, 0, 0, on_register, 0);
	if (e) { printf("FAIL register call: %d\n", e); return 1; }
	pump(reg, &registered);
	e = DNSServiceBrowse(&br, 0, 0, "_pearcheck._tcp", 0, on_browse, 0);
	if (e) { printf("FAIL browse call: %d\n", e); return 1; }
	pump(br, &found);
	printf("%s\n", registered && found ? "dnssdcheck: ok" : "dnssdcheck: FAILED");
	DNSServiceRefDeallocate(br);
	DNSServiceRefDeallocate(reg);
	return !(registered && found);
}
