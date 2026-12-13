/* The two audit token readers diskarbitrationd calls (libbsm of the Mac). */
#pragma once
#include <sys/types.h>
#include <mach/message.h>
uid_t audit_token_to_euid(audit_token_t token);
pid_t audit_token_to_pid(audit_token_t token);
