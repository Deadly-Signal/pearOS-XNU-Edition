/* SPDX-License-Identifier: MIT */
#ifndef PEAROS_PUREDARWIN_AVAILABILITY_H
#define PEAROS_PUREDARWIN_AVAILABILITY_H

/*
 * The generated XNU fakeroot and PureDarwin headers come from different SDK
 * snapshots. This cross-build needs the declarations, not their availability
 * diagnostics, so suppress those attributes consistently.
 */
#include <Availability.h>

#undef __API_AVAILABLE
#define __API_AVAILABLE(...)

#undef API_AVAILABLE
#define API_AVAILABLE(...)

/*
 * Some newer AppKit declarations use Foundation's NS_NOESCAPE spelling, which
 * the pinned PureDarwin headers do not provide. Keep Clang's block contract.
 */
#ifndef NS_NOESCAPE
#define NS_NOESCAPE __attribute__((noescape))
#endif

#ifndef NS_UNAVAILABLE
#define NS_UNAVAILABLE __attribute__((unavailable))
#endif

#ifndef NS_DESIGNATED_INITIALIZER
#define NS_DESIGNATED_INITIALIZER __attribute__((objc_designated_initializer))
#endif

#endif /* PEAROS_PUREDARWIN_AVAILABILITY_H */
