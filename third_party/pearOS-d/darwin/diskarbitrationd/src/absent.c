/* What diskarbitrationd calls in the files that need Apple's closed frameworks (DAUserFSMount.m: FSKit and UserFS; DATelemetry.m: CoreAnalytics).  Those parts are absent on pearOS: nothing is mounted
 * through FSKit and nothing is reported. */
#include <errno.h>
#include <fcntl.h>
#include "DAFileSystem.h"
#include "DASupport.h"
#include "DATelemetry.h"
#include "DAThread.h"

Boolean __DAMountShouldUseFSKit(CFStringRef fsType, Boolean *isFSModule) { if (isFSModule) *isFSModule = FALSE; return FALSE; }
int __DAMountUserFSVolume(void *parameter) { return EPROTONOSUPPORT; }
int DAUserFSOpen(char *path, int flags) { return open(path, flags); }

int DATelemetrySendProbeEvent(int status, CFStringRef fsType, DADiskRef disk, uint64_t durationNs, int cleanStatus) { return 0; }
int DATelemetrySendFSCKEvent(int status, DADiskRef disk, uint64_t durationNs) { return 0; }
int DATelemetrySendMountEvent(int status, CFStringRef fsType, DATelemetryFSImplementation mountType, bool automount, bool isExternal, uint64_t durationNs) { return 0; }
int DATelemetrySendEjectEvent(int status, DADiskRef disk, pid_t dissenterPid) { return 0; }
int DATelemetrySendTerminationEvent(DADiskRef disk) { return 0; }
int DATelemetrySendUnmountEvent(int status, DADiskRef disk, bool forced, pid_t dissenterPid, bool dissentedViaAPI, uint64_t durationNs) { return 0; }

/* private calls the daemon makes that no library of the machine exports (found with symcheck): without them it jumps to address 0 */
CFStringRef DSFSKitGetBundleNameWithoutSuffix(CFStringRef filesystemName) { return CFStringCreateCopy(kCFAllocatorDefault, filesystemName); }	/* only FSKit modules have a suffix */
CFStringRef _FSCopyNameForVolumeFormatAtURL(CFURLRef url) { return NULL; }
CFStringRef _FSCopyNameForVolumeFormatAtNode(CFStringRef node) { return NULL; }
errno_t _FSGetMediaEncryptionStatusAtPath(const char *path, bool *encrypted, uint32_t *detail) { *encrypted = false; *detail = 0; return 0; }	/* no volume is encrypted by us */
