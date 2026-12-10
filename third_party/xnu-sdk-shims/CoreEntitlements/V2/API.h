#ifndef _COREENTITLEMENTS_V2_API_H
#define _COREENTITLEMENTS_V2_API_H

/*
 * Compatibility shim for xnu-12377.
 *
 * iOS 26 / macOS 26 moved CoreEntitlements to a versioned layout and the KDK
 * now supplies <CoreEntitlements/V2/API.h>.  The open-source tree still ships
 * the flat headers only.  The V2-only names below are used by XNU solely as
 * opaque pointers (the implementation is registered at runtime by the AMFI
 * kext), so forwarding to the flat open-source headers is enough to build.
 *
 * SPDX-License-Identifier: MIT
 */

#include <CoreEntitlements/CoreEntitlements.h>
#include <CoreEntitlements/Errors.h>
#include <CoreEntitlements/Index.h>
#include <CoreEntitlements/Entitlements.h>
#include <CoreEntitlements/QueryHelpers.h>

#ifndef CE_VERSION
#define CE_VERSION 2
#endif

typedef struct CEContext CEContext_t;

#endif /* _COREENTITLEMENTS_V2_API_H */
