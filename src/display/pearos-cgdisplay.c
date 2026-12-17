/*
 * PearOS CoreGraphics display services backed by the project's framebuffer
 * IOUserClient. The BSD CoreGraphics source expects the ravynos Mach RPC
 * display service, which is not part of our socket-backed WindowServer.
 */
#include <CoreGraphics/CGDirectDisplay.h>
#include <CoreGraphics/CGError.h>

#include <pearos/pear_framebuffer.h>
#include "pear_framebuffer_client.h"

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
