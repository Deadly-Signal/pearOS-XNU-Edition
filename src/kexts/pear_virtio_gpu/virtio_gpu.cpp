/* SPDX-License-Identifier: MIT
 *
 * Modern VirtIO GPU 2D driver: control queue, display info, resource creation
 * and a host-visible scanout framebuffer.
 *
 * The boot validation is deliberately the whole 2D "clear" path: query the
 * scanout, create a 2D resource, attach backing memory, fill it from the CPU and
 * publish it as the scanout. If QEMU accepts every command and reports a
 * scanout size, the driver has a working framebuffer it can later hand to an
 * IOFramebuffer adapter.
 */
#include <libkern/libkern.h>
#include <IOKit/IODeviceMemory.h>
#include <IOKit/IOLib.h>
#include <IOKit/IOService.h>
#include <stdint.h>
#include <string.h>
#include "virtio_common.h"

#define super IOService

using namespace pearvirtio;

#define VIRTIO_GPU_DRIVER_VERSION "0.1.0"

static constexpr uint64_t kFeatureVersion1 = 1ULL << 32;
static constexpr uint64_t kFeatureResourceUuid = 1ULL << 49;

/* virtio_gpu_ctrl_type values used here. */
enum : uint32_t {
	kGpuCmdGetDisplayInfo = 0x0100,
	kGpuRespOkNoData = 0x1100,
	kGpuRespOkDisplayInfo = 0x1101,
	kGpuCmdResourceCreate2d = 0x0101,
	kGpuCmdResourceAttachBacking = 0x0106,
	kGpuCmdSetScanout = 0x0103,
	kGpuCmdResourceFlush = 0x0104,
	kGpuCmdTransferToHost2d = 0x0105,
};

enum : uint32_t {
	kGpuFormatB8G8R8X8Unorm = 2,
};

/* Request header layout shared by every control command. */
struct GpuCtrlHeader {
	uint32_t type;
	uint32_t flags;
	uint64_t fenceId;
	uint32_t ctxId;
	uint32_t padding;
};

struct GpuRect {
	uint32_t x;
	uint32_t y;
	uint32_t width;
	uint32_t height;
};

struct GpuDisplayOne {
	GpuRect rect;
	uint32_t enabled;
	uint32_t flags;
};

struct GpuDisplayInfo {
	GpuCtrlHeader header;
	GpuDisplayOne pmodes[16];
};

struct GpuResourceCreate2d {
	GpuCtrlHeader header;
	uint32_t resourceId;
	uint32_t format;
	uint32_t width;
	uint32_t height;
};

struct GpuMemEntry {
	uint64_t address;
	uint32_t length;
	uint32_t padding;
};

struct GpuResourceAttachBacking {
	GpuCtrlHeader header;
	uint32_t resourceId;
	uint32_t entryCount;
};

struct GpuSetScanout {
	GpuCtrlHeader header;
	GpuRect rect;
	uint32_t scanoutId;
	uint32_t resourceId;
};

struct GpuResourceFlush {
	GpuCtrlHeader header;
	GpuRect rect;
	uint32_t resourceId;
	uint32_t padding;
};

static constexpr uint32_t kMaxScanoutWidth = 1920;
static constexpr uint32_t kMaxScanoutHeight = 1080;
static constexpr uint32_t kResourceId = 1;
static constexpr uint16_t kQueueSize = 8;

class PearVirtIOGpu : public IOService {
	OSDeclareDefaultStructors(PearVirtIOGpu);

	Transport fTransport;
	SplitQueue fControlQueue;
	DmaBuffer fRequest;
	DmaBuffer fResponse;
	DmaBuffer fFramebuffer;
	uint32_t fWidth;
	uint32_t fHeight;
	uint16_t fAvailIndex;
	uint16_t fUsedSeen;

	/*
	 * Submit one control command and wait for its response. The response
	 * header's type must be `expected`; any virtio_gpu error type fails the
	 * command. The request/response buffers must already be DMA-mapped.
	 */
	bool submit(DmaBuffer *request, uint32_t requestLength,
	    uint32_t expectedType, DmaBuffer *response);

public:
	virtual bool init(OSDictionary *dictionary = NULL) override;
	virtual bool start(IOService *provider) override;
	virtual void stop(IOService *provider) override;
	virtual void free(void) override;
};

OSDefineMetaClassAndStructors(PearVirtIOGpu, IOService);

bool
PearVirtIOGpu::init(OSDictionary *dictionary)
{
	if (!super::init(dictionary)) {
		return false;
	}
	/* Scalar-only clears; DmaBuffer embeds a large segment array. */
	fControlQueue = {};
	fRequest.memory = NULL;
	fRequest.command = NULL;
	fRequest.bytes = NULL;
	fRequest.length = 0;
	fRequest.segmentCount = 0;
	fResponse.memory = NULL;
	fResponse.command = NULL;
	fResponse.bytes = NULL;
	fResponse.length = 0;
	fResponse.segmentCount = 0;
	fFramebuffer.memory = NULL;
	fFramebuffer.command = NULL;
	fFramebuffer.bytes = NULL;
	fFramebuffer.length = 0;
	fFramebuffer.segmentCount = 0;
	fWidth = 0;
	fHeight = 0;
	fAvailIndex = 0;
	fUsedSeen = 0;
	return true;
}

bool
PearVirtIOGpu::submit(DmaBuffer *request, uint32_t requestLength,
    uint32_t expectedType, DmaBuffer *response)
{
	/*
	 * The control queue chain is fixed: descriptor 0 is the device-readable
	 * request and descriptor 1 is the device-writable response. Both buffers are
	 * DMA-mapped by allocateBuffer(), so each is addressed by its IOVA segments.
	 * Requests here fit one segment (the large attach request is page backed).
	 */
	if (!request || requestLength == 0 || requestLength > request->length ||
	    request->segmentCount != 1 ||
	    fControlQueue.size < 2) {
		return false;
	}
	memset(response ? response->bytes : NULL, 0,
	    response ? response->length : 0);

	VirtQueueDescriptor *descriptors =
	    (VirtQueueDescriptor *)fControlQueue.ring.bytes;
	for (uint16_t head = 0; head + 1 < fControlQueue.size; head += 2) {
		descriptors[head].address = request->segments[0].iova;
		descriptors[head].length = requestLength;
		descriptors[head].flags = kDescriptorNext;
		descriptors[head].next = (uint16_t)(head + 1);
		descriptors[head + 1].address =
		    response ? response->segments[0].iova : 0;
		descriptors[head + 1].length = response ? response->length : 0;
		descriptors[head + 1].flags = kDescriptorWrite;
		descriptors[head + 1].next = 0;
	}

	uint16_t *availableRing =
	    (uint16_t *)(fControlQueue.ring.bytes +
	        fControlQueue.availableOffset + 4);
	volatile uint16_t *availableIndex =
	    (volatile uint16_t *)(fControlQueue.ring.bytes +
	        fControlQueue.availableOffset + 2);
	volatile uint16_t *usedIndex =
	    (volatile uint16_t *)(fControlQueue.ring.bytes +
	        fControlQueue.usedOffset + 2);
	/*
	 * Advance the ring cursors monotonically. Resetting the available index or
	 * the device-owned used index makes the device lose track of the queue and
	 * every later command times out, so both counters live across submissions
	 * and descriptor slots are reused modulo the ring size.
	 */
	const uint16_t requestSlot = (uint16_t)(fAvailIndex % fControlQueue.size);
	availableRing[requestSlot] = (uint16_t)(requestSlot & ~1U);
	__asm__ volatile("" ::: "memory");
	*availableIndex = (uint16_t)(fAvailIndex + 1);
	fTransport.synchronize(true);
	fTransport.notifyQueue(0, &fControlQueue);

	bool completed = false;
	for (unsigned int attempt = 0; attempt < 2000; ++attempt) {
		if (fTransport.hasInterrupt() && !fTransport.waitForInterrupt()) {
			break;
		}
		fTransport.synchronize(false);
		if (*usedIndex != fUsedSeen) {
			// Only one control chain can be outstanding on this queue.
			if (*usedIndex != (uint16_t)(fUsedSeen + 1)) {
				return false;
			}
			fUsedSeen = *usedIndex;
			completed = true;
			break;
		}
		if (!fTransport.hasInterrupt()) {
			IOSleep(1);
		}
	}
	if (!completed) {
		IOLog("PearVirtIOGpu: control command 0x%x timed out\n",
		    (unsigned)expectedType);
		return false;
	}

	const GpuCtrlHeader *header = (const GpuCtrlHeader *)response->bytes;
	if (header->type != expectedType) {
		IOLog("PearVirtIOGpu: expected response 0x%x, got 0x%x\n",
		    (unsigned)expectedType, (unsigned)header->type);
		return false;
	}
	++fAvailIndex;
	if (fTransport.hasInterrupt() && fAvailIndex == 1) {
		IOLog("PearVirtIOGpu: MSI-X control completion\n");
	}
	return true;
}

bool
PearVirtIOGpu::start(IOService *provider)
{
	if (!super::start(provider) || !provider) {
		return false;
	}
	if (!fTransport.probe(provider)) {
		return false;
	}
	volatile uint8_t *common = fTransport.common();
	fTransport.reset();
	common[kCommonDeviceStatus] = kStatusAcknowledge;
	__asm__ volatile("" ::: "memory");
	common[kCommonDeviceStatus] = kStatusAcknowledge | kStatusDriver;
	__asm__ volatile("" ::: "memory");

	/*
	 * Only VERSION_1 and RESOURCE_UUID are needed for this 2D path; VERSION_1
	 * is mandatory for a modern device, while RESOURCE_UUID is what makes
	 * QEMU accept resource ids without a UUID payload.
	 */
	uint64_t features = 0;
	if (!fTransport.negotiate(kFeatureVersion1 | kFeatureResourceUuid,
	    kFeatureVersion1, &features)) {
		return fTransport.fail("GPU feature negotiation failed");
	}
	if (!fTransport.featuresOk()) {
		return false;
	}
	if (read16(common, kCommonNumQueues) < 2) {
		return fTransport.fail("GPU control queue is unavailable");
	}
	IOLog("PearVirtIOGpu: negotiated VERSION_1%s\n",
	    (features & kFeatureResourceUuid) ? " and RESOURCE_UUID" : "");

	if (!fTransport.allocateQueue(0, &fControlQueue, kQueueSize) ||
	    !fTransport.allocateBuffer(4096, &fRequest) ||
	    !fTransport.allocateBuffer(4096, &fResponse) ||
	    !fTransport.configureQueue(0, &fControlQueue, provider)) {
		return fTransport.fail("GPU control queue setup failed");
	}
	if (provider->callPlatformFunction("PearPCIUpdateCommand", false,
	    (void *)(uintptr_t)4, (void *)(uintptr_t)0, NULL, NULL) !=
	    kIOReturnSuccess) {
		return fTransport.fail("PCI owner could not enable GPU DMA");
	}
	if (!fTransport.driverOk()) {
		return false;
	}
	IOLog("PearVirtIOGpu: DRIVER_OK with DMA-backed control queue\n");

	/* GET_DISPLAY_INFO: pick the first enabled scanout. */
	GpuCtrlHeader getInfo = {};
	getInfo.type = kGpuCmdGetDisplayInfo;
	memcpy(fRequest.bytes, &getInfo, sizeof(getInfo));
	if (!submit(&fRequest, sizeof(getInfo), kGpuRespOkDisplayInfo,
	    &fResponse)) {
		return fTransport.fail("GPU display info query failed");
	}
	const GpuDisplayInfo *info = (const GpuDisplayInfo *)fResponse.bytes;
	uint32_t width = 0;
	uint32_t height = 0;
	for (unsigned int index = 0; index < 16; ++index) {
		if (info->pmodes[index].enabled != 0 &&
		    info->pmodes[index].rect.width != 0 &&
		    info->pmodes[index].rect.height != 0) {
			width = info->pmodes[index].rect.width;
			height = info->pmodes[index].rect.height;
			break;
		}
	}
	if (width == 0 || height == 0 || width > kMaxScanoutWidth ||
	    height > kMaxScanoutHeight) {
		return fTransport.fail("GPU reported no usable scanout");
	}
	IOLog("PearVirtIOGpu: display 0 %ux%u enabled\n", width, height);

	const uint32_t framebufferLength = width * height * 4;
	if (!fTransport.allocateBuffer(framebufferLength, &fFramebuffer)) {
		return fTransport.fail("GPU framebuffer allocation failed");
	}

	GpuResourceCreate2d create = {};
	create.header.type = kGpuCmdResourceCreate2d;
	create.resourceId = kResourceId;
	create.format = kGpuFormatB8G8R8X8Unorm;
	create.width = width;
	create.height = height;
	memcpy(fRequest.bytes, &create, sizeof(create));
	if (!submit(&fRequest, sizeof(create), kGpuRespOkNoData, &fResponse)) {
		return fTransport.fail("GPU 2D resource creation failed");
	}

	/*
	 * Attach every DMA segment, not just the first page: a multi-megabyte
	 * framebuffer is not guaranteed to be one contiguous device range. The
	 * control request buffer is one page, so a runaway segment count is a hard
	 * error rather than a truncated list.
	 */
	GpuResourceAttachBacking attach = {};
	attach.header.type = kGpuCmdResourceAttachBacking;
	attach.resourceId = kResourceId;
	attach.entryCount = fFramebuffer.segmentCount;
	const uint32_t attachLength = sizeof(attach) +
	    fFramebuffer.segmentCount * sizeof(GpuMemEntry);
	if (attachLength > fRequest.length) {
		return fTransport.fail("GPU backing list does not fit one request");
	}
	memcpy(fRequest.bytes, &attach, sizeof(attach));
	GpuMemEntry *entries =
	    (GpuMemEntry *)(fRequest.bytes + sizeof(attach));
	for (uint32_t index = 0; index < fFramebuffer.segmentCount; ++index) {
		entries[index].address = fFramebuffer.segments[index].iova;
		entries[index].length = fFramebuffer.segments[index].length;
	}
	if (!submit(&fRequest, attachLength, kGpuRespOkNoData, &fResponse)) {
		return fTransport.fail("GPU backing attach failed");
	}

	/* Fill the CPU-visible backing with a recognisable 2D test pattern. */
	uint32_t *pixels = (uint32_t *)fFramebuffer.bytes;
	for (uint32_t y = 0; y < height; ++y) {
		for (uint32_t x = 0; x < width; ++x) {
			/* B8G8R8X8: low byte is blue, then green, red, unused. */
			pixels[y * width + x] = (x < width / 2)
			    ? 0x00204080U     /* dark blue left half */
			    : 0x00804020U;    /* dark orange right half */
		}
	}
	fTransport.synchronize(true);

	GpuSetScanout scanout = {};
	scanout.header.type = kGpuCmdSetScanout;
	scanout.rect.width = width;
	scanout.rect.height = height;
	scanout.scanoutId = 0;
	scanout.resourceId = kResourceId;
	memcpy(fRequest.bytes, &scanout, sizeof(scanout));
	if (!submit(&fRequest, sizeof(scanout), kGpuRespOkNoData, &fResponse)) {
		return fTransport.fail("GPU scanout publish failed");
	}

	GpuResourceFlush flush = {};
	flush.header.type = kGpuCmdResourceFlush;
	flush.rect.width = width;
	flush.rect.height = height;
	flush.resourceId = kResourceId;
	memcpy(fRequest.bytes, &flush, sizeof(flush));
	if (!submit(&fRequest, sizeof(flush), kGpuRespOkNoData, &fResponse)) {
		return fTransport.fail("GPU resource flush failed");
	}

	fWidth = width;
	fHeight = height;
	IOLog("PearVirtIOGpu: 2D scanout active %ux%u (%u bytes, %u DMA segments)\n",
	    width, height, framebufferLength, fFramebuffer.segmentCount);
	registerService();
	return true;
}

void
PearVirtIOGpu::stop(IOService *provider)
{
	if (provider) {
		(void)provider->callPlatformFunction("PearPCIUpdateCommand", false,
		    (void *)(uintptr_t)0, (void *)(uintptr_t)4, NULL, NULL);
	}
	fTransport.reset();
	super::stop(provider);
}

void
PearVirtIOGpu::free(void)
{
	fTransport.releaseBuffer(&fFramebuffer);
	fTransport.releaseBuffer(&fRequest);
	fTransport.releaseBuffer(&fResponse);
	fTransport.release();
	super::free();
}

static kern_return_t
pear_virtio_gpu_start(kmod_info_t *info, void *data)
{
	printf("PearVirtIOGpu: GPU kext loaded (id %u)\n", info->id);
	return KERN_SUCCESS;
}

static kern_return_t
pear_virtio_gpu_stop(kmod_info_t *info, void *data)
{
	printf("PearVirtIOGpu: GPU kext unloaded (id %u)\n", info->id);
	return KERN_SUCCESS;
}

KMOD_EXPLICIT_DECL(pear_virtio_gpu, VIRTIO_GPU_DRIVER_VERSION,
    pear_virtio_gpu_start, pear_virtio_gpu_stop);
