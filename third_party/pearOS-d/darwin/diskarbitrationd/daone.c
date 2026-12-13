/* daone [BSDNAME [N]]: N times (1): a new session and one DADiskCopyDescription, as lsd asks at its start; a request that gets no reply in 15 s ends the program with "HUNG".  Build: flat lookup. */
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <signal.h>
#include <unistd.h>

typedef const void *CFTypeRef;
extern CFTypeRef DASessionCreate(CFTypeRef allocator);
extern CFTypeRef DADiskCreateFromBSDName(CFTypeRef allocator, CFTypeRef session, const char *name);
extern CFTypeRef DADiskCopyDescription(CFTypeRef disk);
extern void CFRelease(CFTypeRef);

static void hung(int sig) { (void)sig; write(1, "HUNG\n", 5); _exit(2); }

int main(int argc, char **argv)
{
	const char *name = argc > 1 ? argv[1] : "disk3s4s1";
	int i, n = argc > 2 ? atoi(argv[2]) : 1, got = 0;

	if (dlopen("/System/Library/Frameworks/DiskArbitration.framework/DiskArbitration", RTLD_NOW | RTLD_GLOBAL) == NULL) { printf("no DiskArbitration\n"); return 3; }
	signal(SIGALRM, hung);
	for (i = 0; i < n; i++) {
		alarm(15);
		CFTypeRef s = DASessionCreate(NULL), d = s ? DADiskCreateFromBSDName(NULL, s, name) : NULL, desc = d ? DADiskCopyDescription(d) : NULL;

		alarm(0);
		if (desc) { got++; CFRelease(desc); }
		if (d) CFRelease(d);
		if (s) CFRelease(s);
	}
	printf("%d of %d descriptions\n", got, n);
	return got != n;
}
