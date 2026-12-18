/* SPDX-License-Identifier: MIT */
#include "pear_framebuffer_iokit.h"

#include <device.h>
#include <mach/host_special_ports.h>
#include <mach/ndr.h>

#include <string.h>

/*
 * This is the narrow userspace IOKit bridge used by PearFramebuffer. It calls
 * XNU's public device.defs MIG RPCs directly, so the pearOS display client does
 * not require the unbuilt IOKit.framework. The generated deviceUser.c comes
 * from the pinned XNU source at build time.
 */
extern PearMachPort mach_host_self(void);
extern int32_t host_get_special_port(PearMachPort host, int32_t node,
    int32_t which, PearMachPort *port);
extern int32_t mach_port_deallocate(PearMachPort task, PearMachPort name);
extern PearMachPort mach_task_self_;

static const char kPearFramebufferMatching[] =
    "<dict><key>IOProviderClass</key><string>PearFramebuffer</string></dict>";
static const char kPearVGAFramebufferMatching[] =
    "<dict><key>IOProviderClass</key><string>PearVGAFramebuffer</string></dict>";
static const char kPearHIDServiceMatching[] =
    "<dict><key>IOProviderClass</key><string>PearHIDService</string></dict>";

static int32_t
copy_main_port(PearMachPort requestedPort, PearMachPort *mainPort)
{
	if (!mainPort) {
		return -1;
	}
	if (requestedPort) {
		*mainPort = requestedPort;
		return 0;
	}

	PearMachPort host = mach_host_self();
	if (!host) {
		return -1;
	}
	int32_t result = host_get_special_port(host, HOST_LOCAL_NODE,
	    HOST_IO_MAIN_PORT, mainPort);
	(void)mach_port_deallocate(mach_task_self_, host);
	return result;
}

PearIOService
IOServiceGetMatchingService(PearMachPort masterPort, void *matching)
{
	if (!matching) {
		return 0;
	}
	PearMachPort mainPort = 0;
	if (copy_main_port(masterPort, &mainPort) != 0) {
		return 0;
	}

	PearIOService service = 0;
	const char *serialized = (const char *)matching;
	const size_t matchingLength = strlen(serialized) + 1;
	if (matchingLength > sizeof(io_struct_inband_t)) {
		(void)mach_port_deallocate(mach_task_self_, mainPort);
		return 0;
	}
	int32_t result = io_service_get_matching_service_bin(mainPort,
	    (char *)serialized, (mach_msg_type_number_t)matchingLength,
	    &service);
	(void)mach_port_deallocate(mach_task_self_, mainPort);
	return result == 0 ? service : 0;
}

void *
IOServiceMatching(const char *name)
{
	/* Only serialize known display and input classes. */
	if (!name) {
		return NULL;
	}
	if (strcmp(name, "PearFramebuffer") == 0) {
		return (void *)kPearFramebufferMatching;
	}
	if (strcmp(name, "PearVGAFramebuffer") == 0) {
		return (void *)kPearVGAFramebufferMatching;
	}
	if (strcmp(name, "PearHIDService") == 0) {
		return (void *)kPearHIDServiceMatching;
	}
	return NULL;
}

int32_t
IOServiceOpen(PearIOService service, PearMachPort owningTask, uint32_t type,
    PearIOConnect *connection)
{
	if (!service || !connection) {
		return -1;
	}
	*connection = 0;
	int32_t serviceResult = -1;
	PearIOConnect opened = 0;
	int32_t result = io_service_open_extended(service, owningTask, type,
	    NDR_record, NULL, 0, &serviceResult, &opened);
	if (result != 0) {
		return result;
	}
	if (serviceResult == 0) {
		*connection = opened;
	}
	return serviceResult;
}

int32_t
IOObjectRelease(PearIOObject object)
{
	if (!object) {
		return 0;
	}
	return mach_port_deallocate(mach_task_self_, object);
}

int32_t
IOServiceClose(PearIOConnect connection)
{
	return connection ? io_service_close(connection) : 0;
}

int32_t
IOConnectCallMethod(PearIOConnect connection, uint32_t selector,
    const uint64_t *scalarInput, uint32_t scalarInputCount,
    const void *structureInput, size_t structureInputSize,
    uint64_t *scalarOutput, uint32_t *scalarOutputCount,
    void *structureOutput, size_t *structureOutputSize)
{
	if (!connection || scalarInputCount > 16 ||
	    structureInputSize > sizeof(io_struct_inband_t) ||
	    (scalarInputCount && !scalarInput) ||
	    (structureInputSize && !structureInput) ||
	    (scalarOutputCount && *scalarOutputCount > 16) ||
	    (structureOutputSize &&
	        *structureOutputSize > sizeof(io_struct_inband_t))) {
		return -1;
	}

	io_scalar_inband64_t scalarIn = {};
	io_scalar_inband64_t scalarOut = {};
	io_struct_inband_t structureIn = {};
	io_struct_inband_t structureOut = {};
	if (scalarInputCount) {
		memcpy(scalarIn, scalarInput,
		    scalarInputCount * sizeof(scalarIn[0]));
	}
	if (structureInputSize) {
		memcpy(structureIn, structureInput, structureInputSize);
	}

	mach_msg_type_number_t scalarOutCount =
	    scalarOutputCount ? *scalarOutputCount : 0;
	mach_msg_type_number_t structureOutCount =
	    structureOutputSize ? (mach_msg_type_number_t)*structureOutputSize : 0;
	mach_vm_size_t oolOutputSize = 0;
	int32_t result = io_connect_method(connection, selector, scalarIn,
	    scalarInputCount, structureIn,
	    (mach_msg_type_number_t)structureInputSize, 0, 0, structureOut,
	    &structureOutCount, scalarOut, &scalarOutCount, 0, &oolOutputSize);
	if (result != 0) {
		return result;
	}
	if (scalarOutCount > 16 ||
	    structureOutCount > sizeof(io_struct_inband_t)) {
		return -1;
	}
	if (scalarOutputCount) {
		if (scalarOutput && scalarOutCount) {
			memcpy(scalarOutput, scalarOut,
			    scalarOutCount * sizeof(scalarOut[0]));
		}
		*scalarOutputCount = scalarOutCount;
	}
	if (structureOutputSize) {
		if (structureOutput && structureOutCount) {
			memcpy(structureOutput, structureOut, structureOutCount);
		}
		*structureOutputSize = structureOutCount;
	}
	return 0;
}

int32_t
IOConnectCallStructMethod(PearIOConnect connection, uint32_t selector,
    const void *input, size_t inputSize, void *output, size_t *outputSize)
{
	return IOConnectCallMethod(connection, selector, NULL, 0, input,
	    inputSize, NULL, NULL, output, outputSize);
}

int32_t
IOConnectMapMemory64(PearIOConnect connection, uint32_t memoryType,
    PearMachPort intoTask, PearMachAddress *address, PearMachSize *size,
    uint32_t options)
{
	if (!connection || !address || !size) {
		return -1;
	}
	return io_connect_map_memory_into_task(connection, memoryType, intoTask,
	    (mach_vm_address_t *)address, (mach_vm_size_t *)size, options);
}

int32_t
IOConnectUnmapMemory64(PearIOConnect connection, uint32_t memoryType,
    PearMachPort fromTask, PearMachAddress address)
{
	return connection ? io_connect_unmap_memory_from_task(connection,
	    memoryType, fromTask, address) : -1;
}
