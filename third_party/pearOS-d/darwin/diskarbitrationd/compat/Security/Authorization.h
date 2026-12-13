/* The part of the Authorization Services interface that diskarbitrationd uses (the Mac's Security.framework provides it). */
#pragma once
#include <stdint.h>
#include <stddef.h>
typedef int32_t OSStatus;
typedef struct AuthorizationOpaqueRef *AuthorizationRef;
typedef const char *AuthorizationString;
typedef struct { AuthorizationString name; size_t valueLength; void *value; uint32_t flags; } AuthorizationItem;
typedef struct { uint32_t count; AuthorizationItem *items; } AuthorizationItemSet;
typedef AuthorizationItemSet AuthorizationRights, AuthorizationEnvironment;
typedef uint32_t AuthorizationFlags;
typedef struct { char bytes[32]; } AuthorizationExternalForm;
enum { errAuthorizationSuccess = 0 };
enum { kAuthorizationFlagDefaults = 0, kAuthorizationFlagInteractionAllowed = 1, kAuthorizationFlagExtendRights = 2, kAuthorizationFlagPreAuthorize = 16 };
OSStatus AuthorizationCreateFromExternalForm(const AuthorizationExternalForm *extForm, AuthorizationRef *authorization);
OSStatus AuthorizationCopyRights(AuthorizationRef authorization, const AuthorizationRights *rights, const AuthorizationEnvironment *environment, AuthorizationFlags flags, AuthorizationRights **authorizedRights);
OSStatus AuthorizationFree(AuthorizationRef authorization, AuthorizationFlags flags);
