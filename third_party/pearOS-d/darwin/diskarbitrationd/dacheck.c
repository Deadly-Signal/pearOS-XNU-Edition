/* dacheck [BSDNAME ...]: asks diskarbitrationd, through the Mac's DiskArbitration.framework, for the disks that appear and for the description of each name given. */
#include <stdio.h>
#include <stdlib.h>
#include <CoreFoundation/CoreFoundation.h>
#include <DiskArbitration/DiskArbitration.h>

static int seen;

static void show(const char *what, DADiskRef disk)
{
	CFDictionaryRef d = DADiskCopyDescription(disk);
	char name[128] = "-", path[512] = "-", kind[64] = "-";
	CFTypeRef v;

	if (d != NULL) {
		if ((v = CFDictionaryGetValue(d, kDADiskDescriptionVolumeNameKey))) CFStringGetCString(v, name, sizeof(name), kCFStringEncodingUTF8);
		if ((v = CFDictionaryGetValue(d, kDADiskDescriptionVolumeKindKey))) CFStringGetCString(v, kind, sizeof(kind), kCFStringEncodingUTF8);
		if ((v = CFDictionaryGetValue(d, kDADiskDescriptionVolumePathKey))) CFURLGetFileSystemRepresentation(v, true, (UInt8 *)path, sizeof(path));
		CFRelease(d);
	}
	printf("%s %s: description %s, volume \"%s\", kind %s, path %s\n", what, DADiskGetBSDName(disk) ? DADiskGetBSDName(disk) : "?", d ? "yes" : "no", name, kind, path);
}

static void appeared(DADiskRef disk, void *context) { seen++; show("appeared", disk); }
static void done(CFRunLoopTimerRef t, void *info) { CFRunLoopStop(CFRunLoopGetCurrent()); }

int main(int argc, char **argv)
{
	DASessionRef s = DASessionCreate(NULL);
	int i;

	if (s == NULL) { printf("FAIL: no session\n"); return 1; }
	printf("session created\n");
	DARegisterDiskAppearedCallback(s, NULL, appeared, NULL);
	DASessionScheduleWithRunLoop(s, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
	CFRunLoopTimerRef t = CFRunLoopTimerCreate(NULL, CFAbsoluteTimeGetCurrent() + 8, 0, 0, 0, done, NULL);
	CFRunLoopAddTimer(CFRunLoopGetCurrent(), t, kCFRunLoopDefaultMode);
	CFRunLoopRun();
	for (i = 1; i < argc; i++) {
		DADiskRef disk = DADiskCreateFromBSDName(NULL, s, argv[i]);
		if (disk == NULL) printf("asked %s: no disk\n", argv[i]);
		else show("asked", disk);
	}
	printf("disks appeared: %d\n", seen);
	return seen > 0 ? 0 : 1;
}
