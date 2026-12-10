#ifndef _COREENTITLEMENTS_V2_KERNEL_H
#define _COREENTITLEMENTS_V2_KERNEL_H

/*
 * Compatibility shim for xnu-12377.
 *
 * <CoreEntitlements/V2/Kernel.h> is a KDK-private header.  XNU uses
 * CEKernelAPI_t only as an opaque pointer registered by the AMFI kext, so an
 * incomplete type is sufficient for the kernel build.
 *
 * SPDX-License-Identifier: MIT
 */

#include <CoreEntitlements/V2/API.h>

typedef struct CEKernelAPI CEKernelAPI_t;

#endif /* _COREENTITLEMENTS_V2_KERNEL_H */
