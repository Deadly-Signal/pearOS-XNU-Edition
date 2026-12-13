/* SecTask: the entitlement checks of diskarbitrationd. */
#pragma once
#include <CoreFoundation/CoreFoundation.h>
#include <mach/message.h>
typedef struct __SecTask *SecTaskRef;
SecTaskRef SecTaskCreateWithAuditToken(CFAllocatorRef allocator, audit_token_t token);
CFTypeRef SecTaskCopyValueForEntitlement(SecTaskRef task, CFStringRef entitlement, CFErrorRef *error);
