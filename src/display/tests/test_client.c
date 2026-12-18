/* SPDX-License-Identifier: MIT */
#include "../pear_framebuffer_client.h"
#include "../pear_framebuffer_iokit.h"
#include "../pear_hid_client.h"

#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static uint8_t fake_scanout[4096];
static PearFBClientInfo fake_info = {
	.width = 32,
	.height = 32,
	.stride = 128,
	.depth = 32,
	.format = kPearFBPixelBGRX,
	.modeCount = 2,
	.length = sizeof(fake_scanout),
	.modeGeneration = 1,
};
static uint32_t map_count;
static uint32_t unmap_count;
static uint32_t present_count;
static uint32_t active_mode;
static uint32_t hid_read_count;
static bool primary_framebuffer_available = true;
PearMachPort mach_task_self_ = 1;

PearIOService
IOServiceGetMatchingService(PearMachPort masterPort, void *matching)
{
	(void)masterPort;
	assert(matching != NULL);
	if (matching == (void *)1) {
		return primary_framebuffer_available ? 1 : 0;
	}
	return matching == (void *)2 ? 3 : matching == (void *)6 ? 1 : 0;
}

void *
IOServiceMatching(const char *name)
{
	if (strcmp(name, "PearFramebuffer") == 0) {
		return (void *)1;
	}
	if (strcmp(name, "PearVGAFramebuffer") == 0) {
		return (void *)6;
	}
	if (strcmp(name, "PearHIDService") == 0) {
		return (void *)2;
	}
	return NULL;
}

int32_t
IOServiceOpen(PearIOService service, PearMachPort owningTask, uint32_t type,
    PearIOConnect *connection)
{
	assert((service == 1 || service == 3) &&
	    owningTask == mach_task_self_ &&
	    type == (service == 3 ? kPearHIDDesktopConnection : 0));
	*connection = service == 1 ? 2 : 4;
	return 0;
}

int32_t
IOObjectRelease(PearIOObject object)
{
	assert(object == 1 || object == 3);
	return 0;
}

int32_t
IOServiceClose(PearIOConnect connection)
{
	assert(connection == 2 || connection == 4);
	return 0;
}

int32_t
IOConnectCallMethod(PearIOConnect connection, uint32_t selector,
    const uint64_t *scalarInput, uint32_t scalarInputCount,
    const void *structureInput, size_t structureInputSize,
    uint64_t *scalarOutput, uint32_t *scalarOutputCount,
    void *structureOutput, size_t *structureOutputSize)
{
	assert(connection == 2 || connection == 4);
	if (connection == 4) {
		assert(selector == kPearHIDReadEventsSelector);
		assert(scalarInput && scalarInputCount == 1);
		assert(*scalarInput == (hid_read_count == 0 ? 0 : 2));
		assert(structureInput == NULL && structureInputSize == 0);
		assert(structureOutput && structureOutputSize);
		PearHIDEventBatch *batch = structureOutput;
		memset(batch, 0, sizeof(*batch));
		if (hid_read_count == 0) {
			batch->count = 2;
			batch->nextSequence = 2;
			batch->events[0] = (PearHIDEvent){
				.sequence = 1,
				.type = kPearHIDKey,
				.usagePage = kPearHIDKeyboardPage,
				.code = 0x04,
				.value = 1,
			};
			batch->events[1] = (PearHIDEvent){
				.sequence = 2,
				.type = kPearHIDRelative,
				.code = 0,
				.value = 4,
			};
		} else {
			batch->nextSequence = 2;
		}
		*structureOutputSize = sizeof(*batch);
		++hid_read_count;
		return 0;
	}
	if (selector == kPearFBUserClientGetModeCount) {
		assert(scalarInputCount == 0 && scalarOutputCount &&
		    *scalarOutputCount == 1);
		scalarOutput[0] = fake_info.modeCount;
		return 0;
	}
	if (selector == kPearFBUserClientGetMode) {
		assert(scalarInputCount == 1 && scalarInput && structureOutput &&
		    structureOutputSize);
		assert(scalarInput[0] < fake_info.modeCount);
		PearFBMode *mode = structureOutput;
		mode->width = scalarInput[0] ? 16 : 32;
		mode->height = scalarInput[0] ? 16 : 32;
		*structureOutputSize = sizeof(*mode);
		return 0;
	}
	if (selector == kPearFBUserClientSetMode) {
		assert(scalarInputCount == 2 && scalarInput);
		active_mode = (uint32_t)scalarInput[0];
		fake_info.width = (uint32_t)scalarInput[0];
		fake_info.height = (uint32_t)scalarInput[1];
		fake_info.stride = fake_info.width * 4;
		fake_info.length = fake_info.stride * fake_info.height;
		++fake_info.modeGeneration;
		return 0;
	}
	(void)structureInput;
	(void)structureInputSize;
	(void)scalarOutput;
	(void)structureOutput;
	return -1;
}

int32_t
IOConnectCallStructMethod(PearIOConnect connection, uint32_t selector,
    const void *input, size_t inputSize, void *output, size_t *outputSize)
{
	assert(connection == 2);
	if (selector == kPearFBUserClientGetInfo) {
		assert(output && outputSize && *outputSize == sizeof(fake_info));
		*(PearFBClientInfo *)output = fake_info;
		*outputSize = sizeof(fake_info);
		return 0;
	}
	if (selector == kPearFBUserClientPresent) {
		assert(input && inputSize == sizeof(PearFBRect));
		++present_count;
		return 0;
	}
	return -1;
}

int32_t
IOConnectMapMemory64(PearIOConnect connection, uint32_t memoryType,
    PearMachPort intoTask, PearMachAddress *address, PearMachSize *size,
    uint32_t options)
{
	assert(connection == 2 && memoryType == kPearFBUserClientMemoryScanout);
	assert(intoTask == mach_task_self_ && options == kPearIOMapAnywhere);
	*address = (PearMachAddress)(uintptr_t)fake_scanout;
	*size = sizeof(fake_scanout);
	++map_count;
	return 0;
}

int32_t
IOConnectUnmapMemory64(PearIOConnect connection, uint32_t memoryType,
    PearMachPort fromTask, PearMachAddress address)
{
	assert(connection == 2 && memoryType == kPearFBUserClientMemoryScanout);
	assert(fromTask == mach_task_self_ &&
	    address == (PearMachAddress)(uintptr_t)fake_scanout);
	++unmap_count;
	return 0;
}

int
main(void)
{
	PearFBClient client;
	assert(pear_fb_client_open(&client) == 0);
	assert(client.pixels == fake_scanout && client.info.width == 32);
	assert(client.info.modeGeneration == client.mappedGeneration);

	uint32_t count = 0;
	assert(pear_fb_client_get_mode_count(&client, &count) == 0);
	assert(count == 2);
	PearFBMode mode = {0};
	assert(pear_fb_client_get_mode(&client, 1, &mode) == 0);
	assert(mode.width == 16 && mode.height == 16);

	PearFBRect rect = {1, 2, 8, 9};
	assert(pear_fb_client_present(&client, &rect) == 0);
	assert(present_count == 1);
	assert(pear_fb_client_set_mode(&client, 16, 16) == 0);
	assert(active_mode == 16 && map_count == 2 && unmap_count == 1);
	assert(client.info.width == 16 && client.mappedGeneration == 2);
	assert(pear_fb_client_present(&client, NULL) == 0);
	assert(present_count == 2);

	/* A mode change by another client is picked up with a remap on refresh. */
	fake_info.width = 32;
	fake_info.height = 32;
	fake_info.stride = 128;
	fake_info.length = sizeof(fake_scanout);
	++fake_info.modeGeneration;
	assert(pear_fb_client_refresh(&client) == 0);
	assert(client.info.width == 32 && client.mappedGeneration == 3);
	assert(map_count == 3 && unmap_count == 2);
	pear_fb_client_close(&client);
	assert(client.connection == 0 && client.pixels == NULL);
	assert(unmap_count == 3);
	/* A VGA-only machine must fall back to its distinct display service. */
	primary_framebuffer_available = false;
	assert(pear_fb_client_open(&client) == 0);
	assert(client.connection == 2 && client.pixels == fake_scanout);
	pear_fb_client_close(&client);
	primary_framebuffer_available = true;

	PearHIDClient hid = {0};
	assert(pear_hid_client_open(&hid) == 0);
	assert(hid.connection == 4 && hid.lastSequence == 0);
	PearHIDEventBatch events = {0};
	assert(pear_hid_client_read(&hid, &events) == 0);
	assert(events.count == 2 && events.nextSequence == 2);
	assert(events.events[0].code == 0x04 && events.events[0].value == 1);
	assert(hid.lastSequence == 2);
	assert(pear_hid_client_read(&hid, &events) == 0);
	assert(events.count == 0 && events.nextSequence == 2);
	pear_hid_client_close(&hid);
	assert(hid.connection == 0 && hid.lastSequence == 0);
	puts("PASS: PearFramebuffer userspace client open/query/map/mode/present lifecycle");
	return 0;
}
