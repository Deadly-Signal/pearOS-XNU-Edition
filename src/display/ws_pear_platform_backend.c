/* SPDX-License-Identifier: MIT */
/*
 * WindowServer display/input adapters for pearOS's XNU services.
 *
 * The upstream backend interface is named ws_kms/ws_evdev because its first
 * hardware implementation uses FreeBSD KMS and evdev. On XNU we preserve that
 * interface but back it with PearFramebuffer and the sequenced PearHID stream.
 */
#include "ws_backend.h"
#include "ws_input.h"

#include "pear_framebuffer_client.h"
#include "pear_hid_client.h"

#include <errno.h>
#include <fcntl.h>
#ifdef __APPLE__
#include <pthread/pthread.h>
#else
#include <pthread.h>
#endif
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define PEAR_HID_QUEUE_CAPACITY 1024

struct ws_kms {
	PearFBClient client;
	ws_surface *back;
	int event_pipe[2];
	uint64_t generation;
	int owns_display;
	int needs_full_frame;
};

struct ws_evdev {
	int event_pipe[2];
	pthread_t worker;
	pthread_mutex_t lock;
	PearHIDEvent queue[PEAR_HID_QUEUE_CAPACITY];
	size_t head;
	size_t count;
	int stopping;
	int overflowed;
	ws_input input;
	int input_initialized;
};

static int
set_nonblocking_cloexec(int fd)
{
	int flags = fcntl(fd, F_GETFL);
	if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0) {
		return -1;
	}
	flags = fcntl(fd, F_GETFD);
	return flags < 0 ? -1 : fcntl(fd, F_SETFD, flags | FD_CLOEXEC);
}

static int
make_event_pipe(int event_pipe[2])
{
	if (pipe(event_pipe) < 0) {
		return -1;
	}
	if (set_nonblocking_cloexec(event_pipe[0]) < 0 ||
	    set_nonblocking_cloexec(event_pipe[1]) < 0) {
		close(event_pipe[0]);
		close(event_pipe[1]);
		event_pipe[0] = event_pipe[1] = -1;
		return -1;
	}
	return 0;
}

static int
replace_back_surface(ws_kms *display, uint32_t width, uint32_t height)
{
	if (width == 0 || height == 0 || width > INT32_MAX ||
	    height > INT32_MAX) {
		return -1;
	}
	ws_surface *replacement = ws_surface_new((int)width, (int)height);
	if (!replacement) {
		return -1;
	}
	ws_surface_free(display->back);
	display->back = replacement;
	display->needs_full_frame = 1;
	return 0;
}

static int
copy_and_present(ws_kms *display, const PearFBRect *rectangle)
{
	if (!display || !display->back || !display->client.pixels) {
		return -1;
	}

	const uint32_t width = display->client.info.width;
	const uint32_t height = display->client.info.height;
	PearFBRect area = rectangle ? *rectangle :
	    (PearFBRect){0, 0, width, height};
	if (area.x > width || area.y > height || area.width > width - area.x ||
	    area.height > height - area.y) {
		return -1;
	}

	/* Opening and probing modes must leave the boot console usable. */
	if (!display->owns_display) {
		if (pear_fb_client_acquire_display(&display->client) != 0) {
			return -1;
		}
		display->owns_display = 1;
	}
	if (display->needs_full_frame) {
		area = (PearFBRect){0, 0, width, height};
	}
	for (uint32_t row = 0; row < area.height; ++row) {
		const uint8_t *source = display->back->px +
		    (size_t)(area.y + row) * display->back->stride +
		    (size_t)area.x * 4;
		uint8_t *destination = display->client.pixels +
		    (uint64_t)(area.y + row) * display->client.info.stride +
		    (size_t)area.x * 4;
		memcpy(destination, source, (size_t)area.width * 4);
	}
	int result = pear_fb_client_present(&display->client, &area);
	/* Measure the actual transfer, including retries and full-size rectangles. */
	if (getenv("PEAR_PRESENT_TRACE")) {
		fprintf(stderr, "PearPresent: %u,%u %ux%u screen=%ux%u rc=%d\n",
		    area.x, area.y, area.width, area.height, width, height, result);
	}
	display->needs_full_frame = result != 0;
	return result;
}

ws_kms *
ws_kms_open(const char *device, int *width, int *height)
{
	(void)device;
	ws_kms *display = calloc(1, sizeof(*display));
	if (!display) {
		return NULL;
	}
	display->event_pipe[0] = -1;
	display->event_pipe[1] = -1;
	if (pear_fb_client_open(&display->client) != 0 ||
	    replace_back_surface(display, display->client.info.width,
	        display->client.info.height) < 0 ||
	    make_event_pipe(display->event_pipe) < 0) {
		fprintf(stderr, "WindowServer: cannot initialize PearFramebuffer\n");
		pear_fb_client_close(&display->client);
		ws_surface_free(display->back);
		if (display->event_pipe[0] >= 0) {
			close(display->event_pipe[0]);
			close(display->event_pipe[1]);
		}
		free(display);
		return NULL;
	}
	display->generation = display->client.info.modeGeneration;
	if (width) {
		*width = (int)display->client.info.width;
	}
	if (height) {
		*height = (int)display->client.info.height;
	}
	fprintf(stderr, "WindowServer: PearFramebuffer %ux%u, stride %u\n",
	    display->client.info.width, display->client.info.height,
	    display->client.info.stride);
	return display;
}

int
ws_kms_fd(ws_kms *display)
{
	return display ? display->event_pipe[0] : -1;
}

ws_surface *
ws_kms_back(ws_kms *display)
{
	return display ? display->back : NULL;
}

int
ws_kms_present_ready(ws_kms *display)
{
	return display != NULL;
}

int
ws_kms_present(ws_kms *display)
{
	return copy_and_present(display, NULL);
}

int
ws_kms_present_rect(ws_kms *display, int x, int y, int width, int height)
{
	if (x < 0 || y < 0 || width < 0 || height < 0) {
		return -1;
	}
	return copy_and_present(display, &(PearFBRect){
		.x = (uint32_t)x,
		.y = (uint32_t)y,
		.width = (uint32_t)width,
		.height = (uint32_t)height,
	});
}

int
ws_kms_cursor_supported(ws_kms *display)
{
	(void)display;
	return 0;
}

int
ws_kms_cursor_set(ws_kms *display, const ws_surface *image,
    int hot_x, int hot_y)
{
	(void)display;
	(void)image;
	(void)hot_x;
	(void)hot_y;
	return -1;
}

int
ws_kms_cursor_move(ws_kms *display, int x, int y)
{
	(void)display;
	(void)x;
	(void)y;
	return -1;
}

void
ws_kms_pause(ws_kms *display)
{
	(void)display;
}

int
ws_kms_resume(ws_kms *display)
{
	return ws_kms_present(display);
}

int
ws_kms_handle_events(ws_kms *display)
{
	char bytes[32];
	if (!display) {
		return -1;
	}
	while (read(display->event_pipe[0], bytes, sizeof(bytes)) > 0) {
	}
	return 0;
}

int
ws_kms_poll_mode(ws_kms *display, int *width, int *height)
{
	if (!display) {
		return 0;
	}
	const int32_t refresh_result =
	    pear_fb_client_refresh(&display->client);
	if (refresh_result != 0) {
		fprintf(stderr,
		    "WindowServer: PearFramebuffer mode refresh failed "
		    "(IOKit result 0x%x)\n",
		    (unsigned)refresh_result);
		return 0;
	}
	const uint64_t generation = display->client.info.modeGeneration;
	if (generation == display->generation) {
		return 0;
	}
	if (width) {
		*width = (int)display->client.info.width;
	}
	if (height) {
		*height = (int)display->client.info.height;
	}
	return 1;
}

int
ws_kms_set_mode(ws_kms *display, int *width, int *height)
{
	if (!display || !width || !height) {
		return -1;
	}
	if (*width == 0 && *height == 0) {
		/*
		 * A hotplug/display notification already refreshed the active
		 * PearFramebuffer mode. Adopt it here, matching the KMS backend's
		 * "select the preferred mode" contract without issuing a second
		 * mode-set request.
		 */
		if (display->client.info.width == 0 ||
		    display->client.info.height == 0 ||
		    replace_back_surface(display, display->client.info.width,
		        display->client.info.height) < 0) {
			return -1;
		}
	} else if (*width <= 0 || *height <= 0 ||
	    pear_fb_client_set_mode(&display->client, (uint32_t)*width,
	        (uint32_t)*height) != 0 ||
	    replace_back_surface(display, display->client.info.width,
	        display->client.info.height) < 0) {
		return -1;
	}
	display->generation = display->client.info.modeGeneration;
	*width = (int)display->client.info.width;
	*height = (int)display->client.info.height;
	return 0;
}

void
ws_kms_close(ws_kms *display)
{
	if (!display) {
		return;
	}
	pear_fb_client_close(&display->client);
	ws_surface_free(display->back);
	close(display->event_pipe[0]);
	close(display->event_pipe[1]);
	free(display);
}

static int
hid_usage_to_evdev(uint16_t usage)
{
	/* This is the inverse of the USB-HID conversion in pear_virtio input. */
	switch (usage) {
	case 0x29: return 1;
	case 0x1e: return 2; case 0x1f: return 3; case 0x20: return 4;
	case 0x21: return 5; case 0x22: return 6; case 0x23: return 7;
	case 0x24: return 8; case 0x25: return 9; case 0x26: return 10;
	case 0x27: return 11; case 0x2a: return 14; case 0x2b: return 15;
	case 0x14: return 16; case 0x1a: return 17; case 0x08: return 18;
	case 0x15: return 19; case 0x17: return 20; case 0x1c: return 21;
	case 0x18: return 22; case 0x0c: return 23; case 0x12: return 24;
	case 0x13: return 25; case 0x2f: return 26; case 0x30: return 27;
	case 0x28: return 28; case 0x04: return 30; case 0x16: return 31;
	case 0x07: return 32; case 0x09: return 33; case 0x0a: return 34;
	case 0x0b: return 35; case 0x0d: return 36; case 0x0e: return 37;
	case 0x0f: return 38; case 0x33: return 39; case 0x34: return 40;
	case 0x35: return 41; case 0xe1: return 42; case 0x31: return 43;
	case 0x1d: return 44; case 0x1b: return 45; case 0x06: return 46;
	case 0x19: return 47; case 0x05: return 48; case 0x11: return 49;
	case 0x10: return 50; case 0x36: return 51; case 0x37: return 52;
	case 0x38: return 53; case 0xe5: return 54; case 0x55: return 55;
	case 0xe2: return 56; case 0x2c: return 57; case 0x39: return 58;
	case 0x3a: return 59; case 0x3b: return 60; case 0x3c: return 61;
	case 0x3d: return 62; case 0x3e: return 63; case 0x3f: return 64;
	case 0x40: return 65; case 0x41: return 66; case 0x42: return 67;
	case 0x43: return 68; case 0x44: return 87; case 0x45: return 88;
	case 0x53: return 69; case 0x47: return 70; case 0x5f: return 71;
	case 0x60: return 72; case 0x61: return 73; case 0x56: return 74;
	case 0x5c: return 75; case 0x5d: return 76; case 0x5e: return 77;
	case 0x57: return 78; case 0x59: return 79; case 0x5a: return 80;
	case 0x5b: return 81; case 0x62: return 82; case 0x63: return 83;
	case 0x58: return 96; case 0xe4: return 97; case 0x54: return 98;
	case 0x46: return 99; case 0xe6: return 100; case 0x48: return 119;
	case 0x4a: return 102; case 0x52: return 103; case 0x4b: return 104;
	case 0x50: return 105; case 0x4f: return 106; case 0x4d: return 107;
	case 0x51: return 108; case 0x4e: return 109; case 0x49: return 110;
	case 0x4c: return 111; case 0x67: return 117; case 0xe3: return 125;
	case 0xe7: return 126; case 0x65: return 139;
	default: return -1;
	}
}

static void
dispatch_hid_event(ws_input *input, ws_server *server,
    const PearHIDEvent *event)
{
	int type = -1;
	int code = event->code;
	switch (event->type) {
	case kPearHIDKey:
		if (event->usagePage != kPearHIDKeyboardPage) {
			return;
		}
		type = WSI_EV_KEY;
		code = hid_usage_to_evdev(event->code);
		if (code < 0) {
			return;
		}
		break;
	case kPearHIDRelative:
		type = WSI_EV_REL;
		break;
	case kPearHIDButton:
		if (event->usagePage != kPearHIDButtonPage ||
		    event->code < 1 || event->code > 5) {
			return;
		}
		type = WSI_EV_KEY;
		code = 0x10f + event->code;
		break;
	case kPearHIDAbsolute:
		/* PearVirtIOInput normalizes ABS_X/Y to unsigned 15-bit units. */
		if (event->source != kPearHIDSourceVirtIOPointer || code > 1) {
			return;
		}
		ws_input_set_abs_range(input, code, 0, INT16_MAX);
		type = WSI_EV_ABS;
		break;
	default:
		return;
	}
	ws_input_feed(input, server, type, code, event->value);
	ws_input_feed(input, server, WSI_EV_SYN, 0, 0);
	if (event->type == kPearHIDKey && getenv("PEAR_HID_DEBUG")) {
		fprintf(stderr, "WindowServer: PearHID key usage=%u value=%d "
		    "evdev=%d key-window=%u\n", event->code, event->value, code,
		    (unsigned)ws_key_window(server));
	}
}

static void *
pear_hid_worker(void *context)
{
	ws_evdev *input = context;
	PearHIDClient client = {0};
	struct timespec retry = {0, 10 * 1000 * 1000};
	unsigned open_failures = 0;
	while (!__atomic_load_n(&input->stopping, __ATOMIC_ACQUIRE)) {
		if (!client.connection) {
			const int32_t open_result = pear_hid_client_open(&client);
			if (open_result != 0) {
				/*
				 * Keep retrying if IOKit is not ready at service start, but
				 * report failures sparsely so serial logs expose the actual
				 * blocker without flooding the guest console.
				 */
				if (open_failures == 0 || open_failures % 100 == 0) {
					if (open_result == kPearHIDClientNoMatchingService) {
						fprintf(stderr,
						    "WindowServer: PearHID retry %u: "
						    "no PearHIDService matching service\n",
						    open_failures + 1);
					} else {
						fprintf(stderr,
						    "WindowServer: PearHID open retry %u failed "
						    "(IOKit result 0x%x)\n",
						    open_failures + 1,
						    (unsigned)open_result);
					}
				}
				++open_failures;
				(void)nanosleep(&retry, NULL);
				continue;
			}
			open_failures = 0;
			fprintf(stderr, "WindowServer: connected to PearHID\n");
		}

		PearHIDEventBatch batch = {0};
		if (pear_hid_client_read(&client, &batch) != 0) {
			fprintf(stderr, "WindowServer: PearHID read failed; reconnecting\n");
			pear_hid_client_close(&client);
			(void)nanosleep(&retry, NULL);
			continue;
		}
		if (batch.flags & kPearHIDBatchOverflow) {
			fprintf(stderr, "WindowServer: PearHID history overflow; "
			    "resuming at sequence %llu\n",
			    (unsigned long long)batch.nextSequence);
		}

		if (batch.count) {
			pthread_mutex_lock(&input->lock);
			for (uint32_t index = 0; index < batch.count; ++index) {
				if (input->count == PEAR_HID_QUEUE_CAPACITY) {
					input->overflowed = 1;
					break;
				}
				size_t tail = (input->head + input->count) %
				    PEAR_HID_QUEUE_CAPACITY;
				input->queue[tail] = batch.events[index];
				++input->count;
			}
			pthread_mutex_unlock(&input->lock);
			const char ready = 1;
			(void)write(input->event_pipe[1], &ready, sizeof(ready));
		} else {
			(void)nanosleep(&retry, NULL);
		}
	}
	pear_hid_client_close(&client);
	return NULL;
}

ws_evdev *
ws_evdev_open(const char *directory)
{
	(void)directory;
	ws_evdev *input = calloc(1, sizeof(*input));
	if (!input) {
		return NULL;
	}
	input->event_pipe[0] = -1;
	input->event_pipe[1] = -1;
	if (pthread_mutex_init(&input->lock, NULL) != 0) {
		free(input);
		return NULL;
	}
	if (make_event_pipe(input->event_pipe) < 0) {
		pthread_mutex_destroy(&input->lock);
		free(input);
		return NULL;
	}
	if (pthread_create(&input->worker, NULL, pear_hid_worker, input) != 0) {
		fprintf(stderr, "WindowServer: cannot initialize PearHID input\n");
		close(input->event_pipe[0]);
		close(input->event_pipe[1]);
		pthread_mutex_destroy(&input->lock);
		free(input);
		return NULL;
	}
	return input;
}

int
ws_evdev_count(ws_evdev *input)
{
	return input ? 1 : 0;
}

int
ws_evdev_fd(ws_evdev *input, int index)
{
	return input && index == 0 ? input->event_pipe[0] : -1;
}

int
ws_evdev_dispatch(ws_evdev *input, int index, ws_server *server,
    int screen_width, int screen_height)
{
	if (!input || index != 0 || !server) {
		return -1;
	}
	char bytes[64];
	while (read(input->event_pipe[0], bytes, sizeof(bytes)) > 0) {
	}
	if (!input->input_initialized) {
		ws_input_init(&input->input, screen_width, screen_height);
		input->input_initialized = 1;
	} else if (input->input.sw != screen_width ||
	    input->input.sh != screen_height) {
		if (input->input.sw > 0 && input->input.sh > 0) {
			input->input.x = input->input.x * screen_width /
			    input->input.sw;
			input->input.y = input->input.y * screen_height /
			    input->input.sh;
		}
		input->input.sw = screen_width;
		input->input.sh = screen_height;
	}

	pthread_mutex_lock(&input->lock);
	if (input->overflowed) {
		input->overflowed = 0;
		fprintf(stderr, "WindowServer: local PearHID queue overflowed; "
		    "some events were dropped\n");
	}
	while (input->count) {
		PearHIDEvent event = input->queue[input->head];
		input->head = (input->head + 1) % PEAR_HID_QUEUE_CAPACITY;
		--input->count;
		pthread_mutex_unlock(&input->lock);
		dispatch_hid_event(&input->input, server, &event);
		pthread_mutex_lock(&input->lock);
	}
	pthread_mutex_unlock(&input->lock);
	return 0;
}

int
ws_evdev_drain(ws_evdev *input, int index)
{
	if (!input || index != 0) {
		return -1;
	}
	char bytes[64];
	while (read(input->event_pipe[0], bytes, sizeof(bytes)) > 0) {
	}
	pthread_mutex_lock(&input->lock);
	input->head = 0;
	input->count = 0;
	input->overflowed = 0;
	pthread_mutex_unlock(&input->lock);
	return 0;
}

int
ws_evdev_rescan(ws_evdev *input)
{
	(void)input;
	return -1;
}

void
ws_evdev_forget(ws_evdev *input, int index)
{
	(void)input;
	(void)index;
}

void
ws_evdev_close(ws_evdev *input)
{
	if (!input) {
		return;
	}
	__atomic_store_n(&input->stopping, 1, __ATOMIC_RELEASE);
	(void)pthread_join(input->worker, NULL);
	pthread_mutex_destroy(&input->lock);
	close(input->event_pipe[0]);
	close(input->event_pipe[1]);
	free(input);
}

int
wsd_vt_setup(const char *console)
{
	(void)console;
	return -1;
}

void
wsd_vt_release_ack(void)
{
}

void
wsd_vt_acquire_ack(void)
{
}

void
wsd_vt_restore(void)
{
}
