/* SPDX-License-Identifier: MIT
 * LaunchServices session client for the pearOS launchservicesd XPC protocol.
 * The daemon and wire documentation live in pearOS-LaunchServices and
 * research/docs/LAUNCHSERVICES-WIRE.md. These private LaunchServices symbols
 * are looked up with dlsym by the Dock and NSWorkspace.
 */
#ifndef PEAROS_LAUNCHSERVICES_CLIENT_H
#define PEAROS_LAUNCHSERVICES_CLIENT_H

#include <CoreFoundation/CoreFoundation.h>
#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef const struct __LSASN *LSASNRef;
typedef int LSSessionID;
enum { kPearLSDefaultSessionID = -2 };

CFTypeID _LSASNGetTypeID(void);
LSASNRef _LSASNCreateWithPid(CFAllocatorRef allocator, pid_t pid);
LSASNRef PearLSASNCreate(uint32_t high, uint32_t low);
Boolean _LSASNExtractHighAndLowParts(LSASNRef asn, uint32_t *high, uint32_t *low);
LSASNRef _LSGetCurrentApplicationASN(void);

CFArrayRef _LSCopyRunningApplicationArray(int session);
CFArrayRef _LSCopyApplicationArrayInFrontToBackOrder(int session, uint32_t includeHidden);
LSASNRef _LSCopyFrontApplication(int session);
CFDictionaryRef _LSCopyApplicationInformation(int session, LSASNRef asn, CFArrayRef keys);
CFTypeRef _LSCopyApplicationInformationItem(int session, LSASNRef asn, CFStringRef key);
CFArrayRef _LSCopyMatchingApplications(int session, CFDictionaryRef criteria);
Boolean _LSIsApplicationRunning(int session, LSASNRef asn);

/* Application registration and lifecycle (XPC commands 500/510/520/590). */
CFDictionaryRef _LSApplicationCheckIn(int session, CFDictionaryRef info);
Boolean _LSSetApplicationInformation(int session, LSASNRef asn, CFDictionaryRef info,
    CFDictionaryRef *outInfo);
Boolean _LSSignalApplicationReady(int session, LSASNRef asn);
int _LSApplicationQuitting(int session, LSASNRef asn, int flags);

#ifdef __cplusplus
}
#endif

#endif /* PEAROS_LAUNCHSERVICES_CLIENT_H */
