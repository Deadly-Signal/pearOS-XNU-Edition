/* SPDX-License-Identifier: MIT
 *
 * pearOS display-service contract.
 *
 * Apple's `IOFramebuffer` lives in IOGraphicsFamily, which is not part of the
 * kernel tree this project boots. Until that family is ported, a pearOS display
 * service consumes scanouts through this small, stable interface instead of
 * reaching into a device driver directly:
 *
 *   - `PearFBGetInfo`    describes the active mode and how to reach the pixels
 *   - `PearFBGetModes`   returns the modes the adapter advertises
 *   - `PearFBSetMode`    reprograms the scanout and returns when it is live
 *   - `PearFBMapPixels`  kernel clients get a CPU-visible writable view
 *   - `PearFBPresent`    pushes a changed rectangle to the display
 *
 * Kernel consumers can use IOService::callPlatformFunction. User processes use
 * PearFramebufferUserClient selectors and map memory type zero through IOKitLib.
 * All public structures are C-compatible fixed-width layouts.
 */
#ifndef PEAROS_PEAR_FRAMEBUFFER_H
#define PEAROS_PEAR_FRAMEBUFFER_H

#include <stdint.h>

enum {
	kPearFBMaxModes = 16,
};

/* Pixel layout of the scanout. Only 32-bit BGRX is published today. */
enum {
	kPearFBPixelBGRX = 1,
};

typedef struct PearFBInfo {
	uint32_t width;       /* visible pixels per line */
	uint32_t height;      /* visible lines */
	uint32_t stride;      /* bytes per line */
	uint32_t depth;       /* bits per pixel */
	uint32_t format;      /* kPearFBPixel* */
	uint32_t modeCount;   /* entries available to PearFBGetModes */
	uint64_t base;        /* host physical address of the first pixel */
	uint32_t length;      /* total usable bytes of the scanout */
	uint32_t reserved;
} PearFBInfo;

typedef struct PearFBMode {
	uint32_t width;
	uint32_t height;
	uint32_t reserved[2];
} PearFBMode;

typedef struct PearFBRect {
	uint32_t x;
	uint32_t y;
	uint32_t width;
	uint32_t height;
} PearFBRect;

/*
 * This is the userspace-safe form of PearFBInfo. In particular, it never
 * reveals the framebuffer's physical address. `modeGeneration` changes after
 * a successful mode set; a client must unmap and remap when it changes.
 */
typedef struct PearFBClientInfo {
	uint32_t width;
	uint32_t height;
	uint32_t stride;
	uint32_t depth;
	uint32_t format;
	uint32_t modeCount;
	uint32_t length;
	uint32_t modeGeneration;
} PearFBClientInfo;

enum {
	kPearFBUserClientGetInfo = 0,
	kPearFBUserClientGetModeCount = 1,
	kPearFBUserClientGetMode = 2,
	kPearFBUserClientSetMode = 3,
	kPearFBUserClientPresent = 4,
	kPearFBUserClientAcquireDisplay = 5,
	kPearFBUserClientMemoryScanout = 0,
};

/*
 * Kernel clients only: a display server in userspace must map the scanout
 * through an IOUserClient so the mapping and its lifetime stay under kernel
 * control. The pointer is valid until the mode changes or the adapter stops.
 */
typedef struct PearFBPixels {
	uint8_t *bytes;
	uint32_t length;
	uint32_t stride;
} PearFBPixels;

/* Platform-function names, kept in one place for both sides of the call. */
#define kPearFBGetInfoFunction "PearFBGetInfo"
#define kPearFBGetModesFunction "PearFBGetModes"
#define kPearFBSetModeFunction "PearFBSetMode"
#define kPearFBMapPixelsFunction "PearFBMapPixels"
#define kPearFBPresentFunction "PearFBPresent"

#endif /* PEAROS_PEAR_FRAMEBUFFER_H */
