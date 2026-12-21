#pragma once

/* PureDarwin intentionally omits the obsolete execute-with-privileges API.
 * Its open Security compatibility library still exports the legacy shim for
 * old system apps, so provide the narrow declarations those clients need. */
#include_next <Security/Authorization.h>

#ifndef kAuthorizationEmptyEnvironment
#define kAuthorizationEmptyEnvironment NULL
#endif
#ifndef kAuthorizationEnvironmentPrompt
#define kAuthorizationEnvironmentPrompt "prompt"
#endif
OSStatus AuthorizationExecuteWithPrivileges(
    AuthorizationRef authorization, const char *pathToTool,
    AuthorizationFlags flags, char *const *arguments, FILE **communicationsPipe);
