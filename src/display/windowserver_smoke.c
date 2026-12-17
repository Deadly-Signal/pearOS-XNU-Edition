/* SPDX-License-Identifier: MIT */
/*
 * Small live client for the Darwin WindowServer QEMU regression. It draws a
 * deterministic swatch, then keeps the window alive long enough for QMP to
 * inspect the actual VirtIO GPU scanout.
 */
#include "ws_client.h"
#include "SkyLight.h"

#include <errno.h>
#include <stdio.h>
#include <time.h>

enum {
	kWindowX = 256,
	kWindowY = 160,
	kWindowWidth = 160,
	kWindowHeight = 120,
	kInputTimeoutMilliseconds = 20000,
};

/*
 * Exercise the loadable SkyLight client ABI and its request/reply path before
 * using the direct WindowServer client below for pixel and input assertions.
 */
static int
sky_light_smoke(void)
{
	const CGSConnectionID connection = SLSMainConnectionID();
	const SLRect requested = {32, 40, 64, 48};
	CGSRegionRef region = NULL;
	CGSWindowID window = 0;
	SLRect actual = {0};
	int level = 0;

	if (connection == 0 ||
	    SLSNewRegionWithRect(&requested, &region) != 0 ||
	    SLSNewWindow(connection, 0, (float)requested.x, (float)requested.y,
	        region, &window) != 0 ||
	    SLSGetWindowBounds(connection, window, &actual) != 0 ||
	    actual.x != requested.x || actual.y != requested.y ||
	    actual.w != requested.w || actual.h != requested.h ||
	    SLSSetWindowLevel(connection, window, 3) != 0 ||
	    SLSGetWindowLevel(connection, window, &level) != 0 || level != 3) {
		fprintf(stderr, "WindowServerSmokeTest: FAIL SkyLight client API\n");
		if (window != 0) {
			(void)SLSOrderWindow(connection, window, 0, 0);
			(void)SLSReleaseWindow(connection, window);
		}
		if (region) {
			(void)CGSReleaseRegion(region);
		}
		return -1;
	}

	/* Keep this API probe out of the scanout before painting the visible window. */
	if (SLSOrderWindow(connection, window, 0, 0) != 0 ||
	    SLSReleaseWindow(connection, window) != 0 ||
	    CGSReleaseRegion(region) != 0) {
		fprintf(stderr, "WindowServerSmokeTest: FAIL SkyLight cleanup\n");
		return -1;
	}

	printf("WindowServerSmokeTest: PASS SkyLight client API\n");
	fflush(stdout);
	return 0;
}

int
main(void)
{
	if (sky_light_smoke() < 0) {
		return 1;
	}

	ws_conn *connection = ws_connect(NULL);
	if (!connection) {
		fprintf(stderr, "WindowServerSmokeTest: FAIL connect\n");
		return 1;
	}

	ws_win window = {0};
	if (ws_win_create(connection,
	    (ws_rect){kWindowX, kWindowY, kWindowWidth, kWindowHeight},
	    0, &window) != 0) {
		fprintf(stderr, "WindowServerSmokeTest: FAIL create window\n");
		ws_disconnect(connection);
		return 1;
	}

	for (int y = 0; y < window.px->h; ++y) {
		uint8_t *row = window.px->px + (size_t)y * window.px->stride;
		for (int x = 0; x < window.px->w; ++x) {
			/* BGRA in memory; the scanout's BGRX contract ignores alpha. */
			row[x * 4 + 0] = 0x20;
			row[x * 4 + 1] = 0x40;
			row[x * 4 + 2] = 0xe0;
			row[x * 4 + 3] = 0xff;
		}
	}

	if (ws_win_order(connection, &window, WS_ABOVE, 0) != 0 ||
	    ws_win_set_key(connection, &window) != 0 ||
	    ws_win_flush(connection, &window) != 0) {
		fprintf(stderr, "WindowServerSmokeTest: FAIL present window\n");
		ws_win_release(connection, &window);
		ws_disconnect(connection);
		return 1;
	}

	printf("WindowServerSmokeTest: PASS visible swatch at %d,%d %dx%d\n",
	    kWindowX, kWindowY, kWindowWidth, kWindowHeight);
	fflush(stdout);

	for (int waited = 0; waited < kInputTimeoutMilliseconds; waited += 10) {
		ws_event event = {0};
		if (ws_poll_event(connection, &window, &event) &&
		    event.type == WS_EV_KEY_DOWN) {
			printf("WindowServerSmokeTest: PASS HID key input code=%d\n",
			    event.key);
			fflush(stdout);
			const struct timespec settle = {2, 0};
			(void)nanosleep(&settle, NULL);
			ws_win_release(connection, &window);
			ws_disconnect(connection);
			return 0;
		}
		struct timespec interval = {0, 10 * 1000 * 1000};
		while (nanosleep(&interval, &interval) < 0 && errno == EINTR) {
			/* Keep the bounded input wait across an interrupted sleep. */
		}
	}
	fprintf(stderr, "WindowServerSmokeTest: FAIL no HID key reached window\n");
	ws_win_release(connection, &window);
	ws_disconnect(connection);
	return 1;
}
