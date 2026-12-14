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
 * The calls run through IOService::callPlatformFunction, so a display service
 * only needs a reference to the `PearFramebuffer` service. All structures are
 * plain integers: no C++ ABI crosses the boundary, which keeps a future
 * userspace client possible through the same field layout.
 */
#ifndef PEAROS_PEAR_FRAMEBUFFER_H
#define PEAROS_PEAR_FRAMEBUFFER_H

#include <stdint.h>

enum : uint32_t {
	kPearFBMaxModes = 16,
};

/* Pixel layout of the scanout. Only 32-bit BGRX is published today. */
enum : uint32_t {
	kPearFBPixelBGRX = 1,
};

struct PearFBInfo {
	uint32_t width;       /* visible pixels per line */
	uint32_t height;      /* visible lines */
	uint32_t stride;      /* bytes per line */
	uint32_t depth;       /* bits per pixel */
	uint32_t format;      /* kPearFBPixel* */
	uint32_t modeCount;   /* entries available to PearFBGetModes */
	uint64_t base;        /* host physical address of the first pixel */
	uint32_t length;      /* total usable bytes of the scanout */
	uint32_t reserved;
};

struct PearFBMode {
	uint32_t width;
	uint32_t height;
	uint32_t reserved[2];
};

struct PearFBRect {
	uint32_t x;
	uint32_t y;
	uint32_t width;
	uint32_t height;
};

/*
 * Kernel clients only: a display server in userspace must map the scanout
 * through an IOUserClient so the mapping and its lifetime stay under kernel
 * control. The pointer is valid until the mode changes or the adapter stops.
 */
struct PearFBPixels {
	uint8_t *bytes;
	uint32_t length;
	uint32_t stride;
};

/* Platform-function names, kept in one place for both sides of the call. */
#define kPearFBGetInfoFunction "PearFBGetInfo"
#define kPearFBGetModesFunction "PearFBGetModes"
#define kPearFBSetModeFunction "PearFBSetMode"
#define kPearFBMapPixelsFunction "PearFBMapPixels"
#define kPearFBPresentFunction "PearFBPresent"

#endif /* PEAROS_PEAR_FRAMEBUFFER_H */
