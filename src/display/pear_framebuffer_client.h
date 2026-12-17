/* SPDX-License-Identifier: MIT */
#ifndef PEAROS_PEAR_FRAMEBUFFER_CLIENT_H
#define PEAROS_PEAR_FRAMEBUFFER_CLIENT_H

#include <stddef.h>
#include <stdint.h>

#include <pearos/pear_framebuffer.h>

/*
 * C API for a pearOS display server. The Darwin implementation provides the
 * IOServiceOpen/IOConnect subset through the project's XNU-MIG bridge; callers
 * own the connection until close().
 */
typedef struct PearFBClient {
	uint32_t connection;
	uint8_t *pixels;
	uint64_t mappedLength;
	uint32_t mappedGeneration;
	PearFBClientInfo info;
} PearFBClient;

/* Open PearFramebuffer, query its active mode and map its writable scanout. */
int32_t pear_fb_client_open(PearFBClient *client);

/* Drain the console renderer before writing pixels; close returns the display. */
int32_t pear_fb_client_acquire_display(PearFBClient *client);

/* Query the active mode without mapping scanout memory. */
int32_t pear_fb_client_get_info(PearFBClientInfo *info);

/* Refresh mode information and remap if another client changed the mode. */
int32_t pear_fb_client_refresh(PearFBClient *client);

/* Read the advertised mode count or one mode by index. */
int32_t pear_fb_client_get_mode_count(PearFBClient *client,
    uint32_t *count);
int32_t pear_fb_client_get_mode(PearFBClient *client, uint32_t index,
    PearFBMode *mode);

/*
 * Unmap before changing mode, then query and map the new scanout. On failure,
 * the connection remains open and can be refreshed or closed.
 */
int32_t pear_fb_client_set_mode(PearFBClient *client, uint32_t width,
    uint32_t height);

/* Transfer and flush one rectangle. A null rectangle presents the whole mode. */
int32_t pear_fb_client_present(PearFBClient *client,
    const PearFBRect *rectangle);

/* Unmap the scanout and close the IOKit connection. */
void pear_fb_client_close(PearFBClient *client);

#endif /* PEAROS_PEAR_FRAMEBUFFER_CLIENT_H */
