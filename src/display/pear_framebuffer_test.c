/* SPDX-License-Identifier: MIT */
#include "pear_framebuffer_client.h"

#include <stdbool.h>
#include <string.h>

extern long write(int descriptor, const void *buffer, unsigned long length);

#define FAIL(message) return fail(message, sizeof(message) - 1)

static int
fail(const char *message, unsigned long length)
{
	(void)write(2, message, length);
	return 1;
}

int
main(int argc, char **argv)
{
	bool sameModeOnly = false;
	if (argc == 2 && strcmp(argv[1], "--same-mode-only") == 0) {
		sameModeOnly = true;
	} else if (argc != 1) {
		FAIL("PearFBClientTest: FAIL arguments\n");
	}

	PearFBClient client = {0};
	if (pear_fb_client_open(&client) != 0) {
		FAIL("PearFBClientTest: FAIL open\n");
	}

	uint32_t modeCount = 0;
	if (pear_fb_client_get_mode_count(&client, &modeCount) != 0 ||
		modeCount != client.info.modeCount || modeCount > kPearFBMaxModes) {
		pear_fb_client_close(&client);
		FAIL("PearFBClientTest: FAIL mode count\n");
	}

	PearFBMode alternate = {0};
	bool foundAlternate = false;
	for (uint32_t index = 0; index < modeCount; ++index) {
		PearFBMode mode = {0};
		if (pear_fb_client_get_mode(&client, index, &mode) != 0 ||
		    mode.width == 0 || mode.height == 0) {
			pear_fb_client_close(&client);
			FAIL("PearFBClientTest: FAIL mode query\n");
		}
		if (!sameModeOnly && !foundAlternate &&
		    (mode.width != client.info.width ||
		        mode.height != client.info.height)) {
			alternate = mode;
			foundAlternate = true;
		}
	}
	if (!foundAlternate) {
		/*
		 * Firmware-owned VGA/GOP modes are intentionally read-only. The
		 * desktop regression also requests this path so it does not resize
		 * the live GUI behind clients that are still processing display events.
		 */
		alternate.width = client.info.width;
		alternate.height = client.info.height;
	}

	const uint32_t originalWidth = client.info.width;
	const uint32_t originalHeight = client.info.height;
	if (pear_fb_client_set_mode(&client, alternate.width,
	    alternate.height) != 0 ||
	    client.info.width != alternate.width ||
	    client.info.height != alternate.height ||
	    client.mappedGeneration != client.info.modeGeneration) {
		pear_fb_client_close(&client);
		FAIL("PearFBClientTest: FAIL alternate mode/map\n");
	}
	if (pear_fb_client_set_mode(&client, originalWidth, originalHeight) != 0 ||
	    client.info.width != originalWidth ||
	    client.info.height != originalHeight ||
	    client.mappedGeneration != client.info.modeGeneration) {
		pear_fb_client_close(&client);
		FAIL("PearFBClientTest: FAIL restore mode/map\n");
	}

	/* Paint a small green marker away from the text area for QMP verification. */
	const PearFBRect marker = {
		.x = originalWidth - 16,
		.y = originalHeight - 16,
		.width = 8,
		.height = 8,
	};
	for (uint32_t y = marker.y; y < marker.y + marker.height; ++y) {
		volatile uint32_t *row = (volatile uint32_t *)(client.pixels +
		    (uint64_t)y * client.info.stride);
		for (uint32_t x = marker.x; x < marker.x + marker.width; ++x) {
			row[x] = 0x0000FF00U;
		}
	}
	if (pear_fb_client_present(&client, &marker) != 0) {
		pear_fb_client_close(&client);
		FAIL("PearFBClientTest: FAIL present\n");
	}

	pear_fb_client_close(&client);
	static const char success[] =
	    "PearFBClientTest: PASS open/query/map/mode/present\n";
	(void)write(1, success, sizeof(success) - 1);
	return 0;
}

#undef FAIL
