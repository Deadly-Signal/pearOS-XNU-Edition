/*
 * PearOS CoreGraphics display services backed by the project's framebuffer
 * IOUserClient. The BSD CoreGraphics source expects the ravynos Mach RPC
 * display service, which is not part of our socket-backed WindowServer.
 */
#include <CoreGraphics/CGDirectDisplay.h>
#include <CoreGraphics/CGError.h>
#include <CoreFoundation/CFArray.h>
#include <CoreFoundation/CFRuntime.h>
#include <dispatch/dispatch.h>

#include <pearos/pear_framebuffer.h>
#include "pear_framebuffer_client.h"

#include <math.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdlib.h>
#include <unistd.h>

typedef struct DisplayCallback {
	CGDisplayReconfigurationCallBack function;
	void *context;
} DisplayCallback;

static pthread_mutex_t callbacks_lock = PTHREAD_MUTEX_INITIALIZER;
static DisplayCallback *callbacks;
static size_t callback_count;
static pthread_once_t monitor_once = PTHREAD_ONCE_INIT;
static int monitor_start_error = -1;

static void *
display_change_monitor(void *unused)
{
	(void)unused;
	PearFBClientInfo previous = {0};
	bool have_previous = false;

	for (;;) {
		PearFBClientInfo current = {0};
		if (pear_fb_client_get_info(&current) == 0) {
			bool changed = have_previous &&
			    (current.modeGeneration != previous.modeGeneration ||
			    current.width != previous.width ||
			    current.height != previous.height);
			if (changed) {
				pthread_mutex_lock(&callbacks_lock);
				size_t count = callback_count;
				DisplayCallback *snapshot = count
				    ? malloc(count * sizeof(*snapshot)) : NULL;
				if (snapshot) {
					for (size_t i = 0; i < count; i++) {
						snapshot[i] = callbacks[i];
					}
				}
				pthread_mutex_unlock(&callbacks_lock);

				if (snapshot) {
					for (size_t i = 0; i < count; i++) {
						snapshot[i].function(1,
						    kCGDisplayBeginConfigurationFlag,
						    snapshot[i].context);
						snapshot[i].function(1,
						    kCGDisplaySetModeFlag |
						    kCGDisplayDesktopShapeChangedFlag,
						    snapshot[i].context);
					}
					free(snapshot);
				}
			}
			previous = current;
			have_previous = true;
		}
		sleep(1);
	}
	return NULL;
}

static void
start_display_change_monitor(void)
{
	pthread_t thread;
	monitor_start_error = pthread_create(&thread, NULL,
	    display_change_monitor, NULL);
	if (monitor_start_error == 0) {
		(void)pthread_detach(thread);
	}
}

CGDirectDisplayID
CGMainDisplayID(void)
{
	/* The current PearFramebuffer contract publishes one scanout. */
	return 1;
}

CGRect
CGDisplayBounds(CGDirectDisplayID display)
{
	if (display != CGMainDisplayID()) {
		return CGRectZero;
	}

	PearFBClientInfo info = {0};
	if (pear_fb_client_get_info(&info) != 0) {
		return CGRectZero;
	}
	return CGRectMake(0, 0, info.width, info.height);
}

size_t
CGDisplayPixelsWide(CGDirectDisplayID display)
{
	return (size_t)CGDisplayBounds(display).size.width;
}

size_t
CGDisplayPixelsHigh(CGDirectDisplayID display)
{
	return (size_t)CGDisplayBounds(display).size.height;
}

CGError
CGDisplayRegisterReconfigurationCallback(
    CGDisplayReconfigurationCallBack callback, void *context)
{
	if (!callback || pthread_once(&monitor_once,
	    start_display_change_monitor) != 0 || monitor_start_error != 0) {
		return kCGErrorFailure;
	}

	pthread_mutex_lock(&callbacks_lock);
	for (size_t i = 0; i < callback_count; i++) {
		if (callbacks[i].function == callback &&
		    callbacks[i].context == context) {
			pthread_mutex_unlock(&callbacks_lock);
			return kCGErrorSuccess;
		}
	}
	DisplayCallback *grown = realloc(callbacks,
	    (callback_count + 1) * sizeof(*callbacks));
	if (!grown) {
		pthread_mutex_unlock(&callbacks_lock);
		return kCGErrorFailure;
	}
	callbacks = grown;
	callbacks[callback_count++] = (DisplayCallback){callback, context};
	pthread_mutex_unlock(&callbacks_lock);
	return kCGErrorSuccess;
}

CGError
CGDisplayRemoveReconfigurationCallback(
    CGDisplayReconfigurationCallBack callback, void *context)
{
	if (!callback) {
		return kCGErrorFailure;
	}

	pthread_mutex_lock(&callbacks_lock);
	for (size_t i = 0; i < callback_count; i++) {
		if (callbacks[i].function == callback &&
		    callbacks[i].context == context) {
			for (size_t j = i + 1; j < callback_count; j++) {
				callbacks[j - 1] = callbacks[j];
			}
			callback_count--;
			pthread_mutex_unlock(&callbacks_lock);
			return kCGErrorSuccess;
		}
	}
	pthread_mutex_unlock(&callbacks_lock);
	return kCGErrorFailure;
}

/*
 * PearOS does not yet ship TCC or an Accessibility service. Input events are
 * currently available to clients; accessibility trust is not implemented.
 */
bool
CGPreflightListenEventAccess(void)
{
	return true;
}

bool
CGPreflightPostEventAccess(void)
{
	return true;
}

bool
AXIsProcessTrusted(void)
{
	return false;
}

/*
 * CoreGraphics display modes are CF objects on Darwin. Keep the same ownership
 * contract while sourcing their dimensions and configuration from PearFramebuffer.
 */
struct CGDisplayMode {
	CFRuntimeBase base;
	size_t width;
	size_t height;
	double refreshRate;
	int32_t modeID;
};

struct PearDisplayConfiguration {
	CGDisplayModeRef mode;
	CGDirectDisplayID display;
};

static CFTypeID display_mode_type_id = _kCFRuntimeNotATypeID;
static const CFRuntimeClass display_mode_class = {
	0, "CGDisplayMode", NULL, NULL, NULL, NULL, NULL, NULL, NULL
};
static dispatch_once_t display_mode_type_once;

static int32_t permanent_mode_width;
static int32_t permanent_mode_height;
static bool permanent_mode_saved;

enum {
	pearDisplayModeValidFlag = 0x00000001,
	pearDisplayModeSafeFlag = 0x00000002,
	pearDisplayModeDefaultFlag = 0x00000004,
};

static bool
display_is_ours(CGDirectDisplayID display)
{
	return display == CGMainDisplayID();
}

static CGDisplayModeRef
display_mode_create(size_t width, size_t height, int32_t mode_id)
{
	struct CGDisplayMode *mode = (struct CGDisplayMode *)_CFRuntimeCreateInstance(
	    kCFAllocatorDefault, CGDisplayModeGetTypeID(),
	    (CFIndex)(sizeof(*mode) - sizeof(mode->base)), NULL);
	if (mode == NULL)
		return NULL;

	mode->width = width;
	mode->height = height;
	mode->refreshRate = 0.0; /* PearFramebuffer does not advertise refresh rates. */
	mode->modeID = mode_id;
	return mode;
}

static int32_t
display_open(PearFBClient *client)
{
	if (client == NULL)
		return -1;
	*client = (PearFBClient){0};
	return pear_fb_client_open(client);
}

CFTypeID
CGDisplayModeGetTypeID(void)
{
	dispatch_once(&display_mode_type_once, ^{
		display_mode_type_id = _CFRuntimeRegisterClass(&display_mode_class);
	});
	return display_mode_type_id;
}

CGDisplayModeRef
CGDisplayModeRetain(CGDisplayModeRef mode)
{
	return mode ? (CGDisplayModeRef)CFRetain(mode) : NULL;
}

void
CGDisplayModeRelease(CGDisplayModeRef mode)
{
	if (mode)
		CFRelease(mode);
}

size_t
CGDisplayModeGetWidth(CGDisplayModeRef mode)
{
	return mode ? mode->width : 0;
}

size_t
CGDisplayModeGetHeight(CGDisplayModeRef mode)
{
	return mode ? mode->height : 0;
}

double
CGDisplayModeGetRefreshRate(CGDisplayModeRef mode)
{
	return mode ? mode->refreshRate : 0.0;
}

uint32_t
CGDisplayModeGetIOFlags(CGDisplayModeRef mode)
{
	if (mode == NULL)
		return 0;
	uint32_t flags = pearDisplayModeValidFlag | pearDisplayModeSafeFlag;
	PearFBClientInfo info = {0};
	if (pear_fb_client_get_info(&info) == 0 &&
	    mode->width == info.width && mode->height == info.height)
		flags |= pearDisplayModeDefaultFlag;
	return flags;
}

int32_t
CGDisplayModeGetIODisplayModeID(CGDisplayModeRef mode)
{
	return mode ? mode->modeID : 0;
}

bool
CGDisplayModeIsUsableForDesktopGUI(CGDisplayModeRef mode)
{
	/* Every mode advertised by this service is validated by its provider. */
	return mode != NULL && mode->width != 0 && mode->height != 0;
}

CGError
CGGetActiveDisplayList(uint32_t max_displays, CGDirectDisplayID *active_displays,
    uint32_t *display_count)
{
	if (active_displays != NULL && max_displays > 0)
		active_displays[0] = CGMainDisplayID();
	if (display_count != NULL)
		*display_count = active_displays != NULL && max_displays == 0 ? 0 : 1;
	return kCGErrorSuccess;
}

CGError
CGGetOnlineDisplayList(uint32_t max_displays, CGDirectDisplayID *online_displays,
    uint32_t *display_count)
{
	return CGGetActiveDisplayList(max_displays, online_displays, display_count);
}

CGError
CGGetDisplaysWithPoint(CGPoint point, uint32_t max_displays,
    CGDirectDisplayID *displays, uint32_t *matching_display_count)
{
	bool matches = CGRectContainsPoint(CGDisplayBounds(CGMainDisplayID()), point);
	if (matches && displays != NULL && max_displays > 0)
		displays[0] = CGMainDisplayID();
	if (matching_display_count != NULL)
		*matching_display_count = matches && (displays == NULL || max_displays > 0)
		    ? 1 : 0;
	return kCGErrorSuccess;
}

CGError
CGGetDisplaysWithRect(CGRect rect, uint32_t max_displays,
    CGDirectDisplayID *displays, uint32_t *matching_display_count)
{
	bool matches = CGRectIntersectsRect(CGDisplayBounds(CGMainDisplayID()), rect);
	if (matches && displays != NULL && max_displays > 0)
		displays[0] = CGMainDisplayID();
	if (matching_display_count != NULL)
		*matching_display_count = matches && (displays == NULL || max_displays > 0)
		    ? 1 : 0;
	return kCGErrorSuccess;
}

CGDisplayModeRef
CGDisplayCopyDisplayMode(CGDirectDisplayID display)
{
	if (!display_is_ours(display))
		return NULL;
	PearFBClientInfo info = {0};
	if (pear_fb_client_get_info(&info) != 0)
		return NULL;

	PearFBClient client;
	if (display_open(&client) == 0) {
		uint32_t count = 0;
		if (pear_fb_client_get_mode_count(&client, &count) == 0) {
			for (uint32_t index = 0; index < count; index++) {
				PearFBMode candidate = {0};
				if (pear_fb_client_get_mode(&client, index, &candidate) == 0 &&
				    candidate.width == info.width && candidate.height == info.height) {
					pear_fb_client_close(&client);
					return display_mode_create(candidate.width,
					    candidate.height, (int32_t)index + 1);
				}
			}
		}
		pear_fb_client_close(&client);
	}
	return display_mode_create(info.width, info.height, 0);
}

CFArrayRef
CGDisplayCopyAllDisplayModes(CGDirectDisplayID display, CFDictionaryRef options)
{
	(void)options;
	if (!display_is_ours(display))
		return NULL;

	CFMutableArrayRef modes = CFArrayCreateMutable(kCFAllocatorDefault, 0,
	    &kCFTypeArrayCallBacks);
	if (modes == NULL)
		return NULL;

	PearFBClient client;
	uint32_t count = 0;
	if (display_open(&client) == 0 &&
	    pear_fb_client_get_mode_count(&client, &count) == 0) {
		for (uint32_t index = 0; index < count; index++) {
			PearFBMode advertised = {0};
			if (pear_fb_client_get_mode(&client, index, &advertised) != 0)
				continue;
			CGDisplayModeRef mode = display_mode_create(advertised.width,
			    advertised.height, (int32_t)index + 1);
			if (mode != NULL) {
				CFArrayAppendValue(modes, mode);
				CFRelease(mode);
			}
		}
		pear_fb_client_close(&client);
	}

	if (CFArrayGetCount(modes) == 0) {
		CGDisplayModeRef current = CGDisplayCopyDisplayMode(display);
		if (current != NULL) {
			CFArrayAppendValue(modes, current);
			CFRelease(current);
		}
	}
	return modes;
}

CGError
CGDisplaySetDisplayMode(CGDirectDisplayID display, CGDisplayModeRef mode,
    CFDictionaryRef options)
{
	(void)options;
	if (!display_is_ours(display) || mode == NULL ||
	    mode->width > UINT32_MAX || mode->height > UINT32_MAX)
		return kCGErrorIllegalArgument;

	PearFBClient client;
	if (display_open(&client) != 0)
		return kCGErrorFailure;
	int32_t status = pear_fb_client_set_mode(&client, (uint32_t)mode->width,
	    (uint32_t)mode->height);
	pear_fb_client_close(&client);
	return status == 0 ? kCGErrorSuccess : kCGErrorFailure;
}

CGError
CGBeginDisplayConfiguration(CGDisplayConfigRef *config)
{
	if (config == NULL)
		return kCGErrorIllegalArgument;
	*config = NULL;
	struct PearDisplayConfiguration *created = calloc(1, sizeof(*created));
	if (created == NULL)
		return kCGErrorFailure;
	*config = (CGDisplayConfigRef)created;
	return kCGErrorSuccess;
}

CGError
CGCancelDisplayConfiguration(CGDisplayConfigRef config)
{
	if (config == NULL)
		return kCGErrorIllegalArgument;
	struct PearDisplayConfiguration *pending =
	    (struct PearDisplayConfiguration *)config;
	CGDisplayModeRelease(pending->mode);
	free(pending);
	return kCGErrorSuccess;
}

CGError
CGConfigureDisplayWithDisplayMode(CGDisplayConfigRef config,
    CGDirectDisplayID display, CGDisplayModeRef mode, CFDictionaryRef options)
{
	(void)options;
	if (config == NULL || mode == NULL || !display_is_ours(display))
		return kCGErrorIllegalArgument;
	struct PearDisplayConfiguration *pending =
	    (struct PearDisplayConfiguration *)config;
	CGDisplayModeRelease(pending->mode);
	pending->mode = CGDisplayModeRetain(mode);
	pending->display = display;
	return kCGErrorSuccess;
}

CGError
CGCompleteDisplayConfiguration(CGDisplayConfigRef config,
    CGConfigureOption option)
{
	if (config == NULL || option < kCGConfigureForAppOnly ||
	    option > kCGConfigurePermanently)
		return kCGErrorIllegalArgument;
	struct PearDisplayConfiguration *pending =
	    (struct PearDisplayConfiguration *)config;
	if (option == kCGConfigurePermanently && pending->mode != NULL &&
	    !permanent_mode_saved) {
		CGDisplayModeRef current = CGDisplayCopyDisplayMode(pending->display);
		if (current != NULL) {
			permanent_mode_width = (int32_t)current->width;
			permanent_mode_height = (int32_t)current->height;
			permanent_mode_saved = true;
			CFRelease(current);
		}
	}
	CGError result = pending->mode
	    ? CGDisplaySetDisplayMode(pending->display, pending->mode, NULL)
	    : kCGErrorSuccess;
	CGDisplayModeRelease(pending->mode);
	free(pending);
	return result;
}

void
CGRestorePermanentDisplayConfiguration(void)
{
	if (!permanent_mode_saved)
		return;
	CGDisplayModeRef original = display_mode_create(
	    (size_t)permanent_mode_width, (size_t)permanent_mode_height, 0);
	if (original != NULL) {
		(void)CGDisplaySetDisplayMode(CGMainDisplayID(), original, NULL);
		CFRelease(original);
	}
	permanent_mode_saved = false;
}

uint32_t
CGDisplayModelNumber(CGDirectDisplayID display)
{
	return display_is_ours(display) ? UINT32_MAX : 0;
}

uint32_t
CGDisplaySerialNumber(CGDirectDisplayID display)
{
	return display_is_ours(display) ? UINT32_MAX : 0;
}

uint32_t
CGDisplayUnitNumber(CGDirectDisplayID display)
{
	return display_is_ours(display) ? UINT32_MAX : 0;
}

uint32_t
CGDisplayVendorNumber(CGDirectDisplayID display)
{
	return display_is_ours(display) ? UINT32_MAX : 0;
}
