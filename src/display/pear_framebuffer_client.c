/* SPDX-License-Identifier: MIT */
#include "pear_framebuffer_client.h"
#include "pear_framebuffer_iokit.h"

#include <stdbool.h>

enum {
	kPearFBClientSuccess = 0,
};

static bool
valid_info(const PearFBClientInfo *info)
{
	if (!info || info->width == 0 || info->height == 0 ||
	    info->width > UINT32_MAX / 4 || info->stride < info->width * 4 ||
	    info->depth != 32 || info->format != kPearFBPixelBGRX ||
	    info->modeCount == 0 || info->modeCount > kPearFBMaxModes ||
	    info->modeGeneration == 0) {
		return false;
	}
	const uint64_t required = (uint64_t)info->stride * info->height;
	return required <= UINT32_MAX && info->length >= required;
}

static int32_t
query_info(PearFBClient *client, PearFBClientInfo *info)
{
	size_t outputSize = sizeof(*info);
	int32_t result = IOConnectCallStructMethod(client->connection,
	    kPearFBUserClientGetInfo, NULL, 0, info, &outputSize);
	if (result != kPearFBClientSuccess) {
		return result;
	}
	if (outputSize != sizeof(*info) || !valid_info(info)) {
		return -1;
	}
	return kPearFBClientSuccess;
}

int32_t
pear_fb_client_get_info(PearFBClientInfo *info)
{
	if (!info) {
		return -1;
	}
	*info = (PearFBClientInfo){0};

	PearIOService service = IOServiceGetMatchingService(0,
	    IOServiceMatching("PearFramebuffer"));
	/*
	 * Keep the VirtIO service canonical, but allow the GOP/VGA adapter to back
	 * WindowServer when it is the only supported display device.
	 */
	if (!service) {
		service = IOServiceGetMatchingService(0,
		    IOServiceMatching("PearVGAFramebuffer"));
	}
	if (!service) {
		return -1;
	}

	PearIOConnect connection = 0;
	int32_t result = IOServiceOpen(service, mach_task_self_, 0, &connection);
	(void)IOObjectRelease(service);
	if (result != kPearFBClientSuccess) {
		return result;
	}

	PearFBClient client = {.connection = connection};
	result = query_info(&client, info);
	(void)IOServiceClose(connection);
	return result;
}

static int32_t
unmap_scanout(PearFBClient *client)
{
	if (!client->pixels) {
		return kPearFBClientSuccess;
	}
	int32_t result = IOConnectUnmapMemory64(client->connection,
	    kPearFBUserClientMemoryScanout, mach_task_self_,
	    (PearMachAddress)(uintptr_t)client->pixels);
	if (result == kPearFBClientSuccess) {
		client->pixels = NULL;
		client->mappedLength = 0;
		client->mappedGeneration = 0;
	}
	return result;
}

static int32_t
map_scanout(PearFBClient *client)
{
	PearMachAddress address = 0;
	PearMachSize size = 0;
	int32_t result = IOConnectMapMemory64(client->connection,
	    kPearFBUserClientMemoryScanout, mach_task_self_, &address, &size,
	    kPearIOMapAnywhere);
	if (result != kPearFBClientSuccess) {
		return result;
	}
	if (address == 0 || size < client->info.length) {
		(void)IOConnectUnmapMemory64(client->connection,
		    kPearFBUserClientMemoryScanout, mach_task_self_, address);
		return -1;
	}
	client->pixels = (uint8_t *)(uintptr_t)address;
	client->mappedLength = size;
	client->mappedGeneration = client->info.modeGeneration;
	return kPearFBClientSuccess;
}

int32_t
pear_fb_client_open(PearFBClient *client)
{
	if (!client) {
		return -1;
	}
	*client = (PearFBClient){0};
	PearIOService service = IOServiceGetMatchingService(0,
	    IOServiceMatching("PearFramebuffer"));
	if (!service) {
		service = IOServiceGetMatchingService(0,
		    IOServiceMatching("PearVGAFramebuffer"));
	}
	if (!service) {
		return -1;
	}
	PearIOConnect connection = 0;
	int32_t result = IOServiceOpen(service, mach_task_self_, 0, &connection);
	(void)IOObjectRelease(service);
	if (result != kPearFBClientSuccess) {
		return result;
	}
	client->connection = connection;
	result = query_info(client, &client->info);
	if (result == kPearFBClientSuccess) {
		result = map_scanout(client);
	}
	if (result != kPearFBClientSuccess) {
		pear_fb_client_close(client);
	}
	return result;
}

int32_t
pear_fb_client_refresh(PearFBClient *client)
{
	if (!client || !client->connection) {
		return -1;
	}
	PearFBClientInfo info = {0};
	int32_t result = query_info(client, &info);
	if (result != kPearFBClientSuccess) {
		return result;
	}
	if (client->pixels && client->mappedGeneration != info.modeGeneration) {
		result = unmap_scanout(client);
		if (result != kPearFBClientSuccess) {
			return result;
		}
	}
	client->info = info;
	if (!client->pixels) {
		result = map_scanout(client);
	}
	return result;
}

int32_t
pear_fb_client_get_mode_count(PearFBClient *client, uint32_t *count)
{
	if (!client || !client->connection || !count) {
		return -1;
	}
	uint64_t output = 0;
	uint32_t outputCount = 1;
	int32_t result = IOConnectCallMethod(client->connection,
	    kPearFBUserClientGetModeCount, NULL, 0, NULL, 0, &output,
	    &outputCount, NULL, NULL);
	if (result == kPearFBClientSuccess &&
	    (outputCount != 1 || output > kPearFBMaxModes)) {
		return -1;
	}
	if (result == kPearFBClientSuccess) {
		*count = (uint32_t)output;
	}
	return result;
}

int32_t
pear_fb_client_get_mode(PearFBClient *client, uint32_t index,
    PearFBMode *mode)
{
	if (!client || !client->connection || !mode) {
		return -1;
	}
	uint64_t input = index;
	size_t outputSize = sizeof(*mode);
	int32_t result = IOConnectCallMethod(client->connection,
	    kPearFBUserClientGetMode, &input, 1, NULL, 0, NULL, NULL, mode,
	    &outputSize);
	return result == kPearFBClientSuccess && outputSize != sizeof(*mode)
	    ? -1 : result;
}

int32_t
pear_fb_client_set_mode(PearFBClient *client, uint32_t width,
    uint32_t height)
{
	if (!client || !client->connection) {
		return -1;
	}
	int32_t result = unmap_scanout(client);
	if (result != kPearFBClientSuccess) {
		return result;
	}
	const uint64_t input[2] = {width, height};
	result = IOConnectCallMethod(client->connection,
	    kPearFBUserClientSetMode, input, 2, NULL, 0, NULL, NULL, NULL, NULL);
	if (result != kPearFBClientSuccess) {
		/* The old mode may still be active; restore its mapping if possible. */
		if (query_info(client, &client->info) == kPearFBClientSuccess) {
			(void)map_scanout(client);
		}
		return result;
	}
	result = query_info(client, &client->info);
	if (result == kPearFBClientSuccess) {
		result = map_scanout(client);
	}
	return result;
}

int32_t
pear_fb_client_acquire_display(PearFBClient *client)
{
	if (!client || !client->connection || !client->pixels) {
		return -1;
	}
	return IOConnectCallStructMethod(client->connection,
	    kPearFBUserClientAcquireDisplay, NULL, 0, NULL, NULL);
}

int32_t
pear_fb_client_present(PearFBClient *client, const PearFBRect *rectangle)
{
	if (!client || !client->connection || !client->pixels ||
	    client->mappedGeneration == 0) {
		return -1;
	}
	PearFBRect full = {0, 0, client->info.width, client->info.height};
	const PearFBRect *rect = rectangle ? rectangle : &full;
	if (rect->width == 0 || rect->height == 0 ||
	    rect->x > client->info.width || rect->y > client->info.height ||
	    rect->width > client->info.width - rect->x ||
	    rect->height > client->info.height - rect->y) {
		return -1;
	}
	return IOConnectCallStructMethod(client->connection,
	    kPearFBUserClientPresent, rect, sizeof(*rect), NULL, NULL);
}

void
pear_fb_client_close(PearFBClient *client)
{
	if (!client) {
		return;
	}
	if (client->connection) {
		(void)unmap_scanout(client);
		(void)IOServiceClose(client->connection);
	}
	*client = (PearFBClient){0};
}
