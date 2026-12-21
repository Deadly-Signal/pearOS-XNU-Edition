#pragma once

/*
 * PureDarwin's ApplicationServices umbrella uses IconRef but does not include
 * the SDK declaration that owns the opaque type. Forward-declare the public
 * handle before continuing to the pinned open umbrella.
 */
typedef struct OpaqueIconRef *IconRef;

#include_next <ApplicationServices/ApplicationServices.h>
