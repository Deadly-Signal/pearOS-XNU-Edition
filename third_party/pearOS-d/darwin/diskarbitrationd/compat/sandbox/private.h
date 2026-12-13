/* The sandbox check the server makes before a mount (libsystem_sandbox). */
#pragma once
#include <sys/types.h>
#include <mach/message.h>
enum sandbox_filter_type { SANDBOX_FILTER_NONE = 0, SANDBOX_FILTER_PATH = 1 };
#define SANDBOX_CHECK_NO_REPORT 0x40000000
#define SANDBOX_CHECK_ALLOW_APPROVAL 0x20000000
#define SANDBOX_CHECK_CANONICAL 0x08000000
#define SANDBOX_CHECK_NOFOLLOW 0x04000000
int sandbox_check_by_audit_token(audit_token_t token, const char *operation, int type, ...);
