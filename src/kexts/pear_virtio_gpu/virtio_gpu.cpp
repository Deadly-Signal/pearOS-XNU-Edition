/* SPDX-License-Identifier: MIT
 *
 * Modern VirtIO GPU 2D driver: control queue, display info, resource creation
 * and a host-visible scanout framebuffer.
 *
 * The driver publishes the live scanout through `PearFramebuffer`, a pearOS
 * display service (see pear_framebuffer.h). Apple's IOFramebuffer is part of
 * the unported IOGraphicsFamily, so the service is the display contract until
 * that family exists: it owns mode enumeration/switching, pixel access and
 * presentation, and never exposes virtio-gpu details to its consumers.
 */
#include <libkern/libkern.h>
#include <IOKit/IODeviceMemory.h>
#include <IOKit/IOLib.h>
#include <IOKit/IOService.h>
#include <stdint.h>
#include <string.h>
#include "pear_framebuffer.h"
#include "gpu_console.h"
#include "virtio_common.h"

#define super IOService

using namespace pearvirtio;

extern "C" bool pear_video_console_uses_gop(void);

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
	kGpuCmdResourceUnref = 0x0107,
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

struct GpuTransferToHost2d {
	GpuCtrlHeader header;
	GpuRect rect;
	uint64_t offset;
	uint32_t resourceId;
	uint32_t padding;
};

struct GpuResourceUnref {
	GpuCtrlHeader header;
	uint32_t resourceId;
	uint32_t padding;
};

static constexpr uint32_t kMaxScanoutWidth = 1920;
static constexpr uint32_t kMaxScanoutHeight = 1080;
static constexpr uint16_t kQueueSize = 8;

/*
 * Advertised modes. GET_DISPLAY_INFO reports only the mode the host window is
 * currently resized for, so the service offers this small fixed set and lets
 * the device reject anything it cannot scan out.
 */
static constexpr PearFBMode kModes[] = {
	{1280, 800, {0, 0}},
	{1024, 768, {0, 0}},
	{800, 600, {0, 0}},
	{640, 480, {0, 0}},
};

class PearFramebuffer;

class PearVirtIOGpu : public IOService {
	OSDeclareDefaultStructors(PearVirtIOGpu);

	Transport fTransport;
	SplitQueue fControlQueue;
	DmaBuffer fRequest;
	DmaBuffer fResponse;
	/*
	 * Two member slots, never stack copies: a DmaBuffer carries a 1024-entry
	 * segment list, and the kernel stack is only 16 KiB. A mode change builds
	 * the inactive slot, switches to it, then frees the old one.
	 */
	DmaBuffer fScanouts[2];
	uint32_t fScanoutIndex;
	uint32_t fWidth;
	uint32_t fHeight;
	uint32_t fResourceId;
	uint32_t fNextResourceId;
	uint16_t fAvailIndex;
	uint16_t fUsedSeen;
	IOService *fDisplay;   /* published PearFramebuffer service, not retained */
	PearGpuConsole fConsole;
	/* One control queue: console refreshes and display-client calls serialize. */
	IOLock *fControlLock;

	static bool consoleInfo(void *context, PearFBInfo *out);
	static uint8_t *consolePixels(void *context, uint32_t *length,
	    uint32_t *stride);
	static bool consolePresent(void *context, const PearFBRect &rect);

	/*
	 * Submit one control command and wait for its response. The response
	 * header's type must be `expected`; any virtio_gpu error type fails the
	 * command. The request/response buffers must already be DMA-mapped.
	 */
	bool submit(DmaBuffer *request, uint32_t requestLength,
	    uint32_t expectedType, DmaBuffer *response);
	/* Serialized body: the console thread and display clients share one queue. */
	bool submitLocked(DmaBuffer *request, uint32_t requestLength,
	    uint32_t expectedType, DmaBuffer *response);

	/* Create a resource of the given size, attach it and scan it out. */
	bool createScanout(uint32_t width, uint32_t height);
	void drawBootPattern();
	DmaBuffer &scanout() { return fScanouts[fScanoutIndex]; }
	const DmaBuffer &scanout() const { return fScanouts[fScanoutIndex]; }

public:
	virtual bool init(OSDictionary *dictionary = NULL) override;
	virtual bool start(IOService *provider) override;
	virtual void stop(IOService *provider) override;
	virtual void free(void) override;

	/* Display-service operations, called by PearFramebuffer. */
	bool info(PearFBInfo *out) const;
	uint32_t modeCount() const;
	bool mode(uint32_t index, PearFBMode *out) const;
	bool setMode(uint32_t width, uint32_t height);
	uint8_t *pixels(uint32_t *length, uint32_t *stride) const;
	bool present(const PearFBRect &rect);
	void publishDisplay();
	void detachDisplay() { fDisplay = NULL; }
};

/*
 * The published display service. Consumers never see virtio-gpu: they open
 * this IOService and use the platform functions in pear_framebuffer.h. The
 * adapter does not retain the device, so a consumer that outlives it only gets
 * kIOReturnOffline instead of a stale method call.
 */
class PearFramebuffer : public IOService {
	OSDeclareDefaultStructors(PearFramebuffer);

	PearVirtIOGpu *fDevice;
	uint32_t fModeGeneration;

public:
	bool initForDevice(PearVirtIOGpu *device);
	/* Drop the device pointer when the scanout owner stops. */
	void invalidate();
	virtual IOReturn callPlatformFunction(const char *functionName,
	    bool waitForFunction, void *param1, void *param2,
	    void *param3, void *param4) override;
	virtual void stop(IOService *provider) override;
};

/*
 * Minimal display client in the same bundle: the boot test proves the service
 * is consumable by negotiating a mode, painting the mapped scanout and reading
 * pixels back. A userspace display server will use the same calls through an
 * IOUserClient; keeping the client separate proves the service, not the driver.
 */
class PearFBTest : public IOService {
	OSDeclareDefaultStructors(PearFBTest);

public:
	virtual bool start(IOService *provider) override;
};

OSDefineMetaClassAndStructors(PearVirtIOGpu, IOService);
OSDefineMetaClassAndStructors(PearFramebuffer, IOService);
OSDefineMetaClassAndStructors(PearFBTest, IOService);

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
	/* Clear in place: assigning a braced temporary would copy 16 KiB through
	 * the (16 KiB) kernel stack. */
	memset(&fScanouts[0], 0, sizeof(fScanouts[0]));
	memset(&fScanouts[1], 0, sizeof(fScanouts[1]));
	fScanoutIndex = 0;
	fWidth = 0;
	fHeight = 0;
	fResourceId = 0;
	fNextResourceId = 1;
	fAvailIndex = 0;
	fUsedSeen = 0;
	fDisplay = NULL;
	fControlLock = IOLockAlloc();
	if (!fControlLock) {
		return false;
	}
	return true;
}

bool
PearVirtIOGpu::consoleInfo(void *context, PearFBInfo *out)
{
	return ((PearVirtIOGpu *)context)->info(out);
}

uint8_t *
PearVirtIOGpu::consolePixels(void *context, uint32_t *length, uint32_t *stride)
{
	return ((PearVirtIOGpu *)context)->pixels(length, stride);
}

bool
PearVirtIOGpu::consolePresent(void *context, const PearFBRect &rect)
{
	return ((PearVirtIOGpu *)context)->present(rect);
}

bool
PearVirtIOGpu::submit(DmaBuffer *request, uint32_t requestLength,
    uint32_t expectedType, DmaBuffer *response)
{
	if (!fControlLock) {
		return false;
	}
	IOLockLock(fControlLock);
	const bool result = submitLocked(request, requestLength, expectedType,
	    response);
	IOLockUnlock(fControlLock);
	return result;
}

bool
PearVirtIOGpu::submitLocked(DmaBuffer *request, uint32_t requestLength,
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
		IOLog("PearVirtIOGpu: %s control completion\n", fTransport.interruptMode());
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

	if (!createScanout(width, height)) {
		return fTransport.fail("GPU scanout setup failed");
	}
	drawBootPattern();
	if (!present({0, 0, fWidth, fHeight})) {
		return fTransport.fail("GPU initial present failed");
	}
	IOLog("PearVirtIOGpu: 2D scanout active %ux%u (%u bytes, %u DMA segments)\n",
	    fWidth, fHeight, scanout().length, scanout().segmentCount);
	publishDisplay();
	registerService();
	return true;
}

/*
 * Publish the display service as a child of this device. The adapter is
 * separate from the driver so a display client depends only on the framebuffer
 * contract, and so mode/pixel policy can grow without touching virtio code.
 */
void
PearVirtIOGpu::publishDisplay()
{
	PearFramebuffer *display =
	    OSDynamicCast(PearFramebuffer, OSMetaClass::allocClassWithName("PearFramebuffer"));
	if (!display) {
		IOLog("PearVirtIOGpu: display service allocation failed\n");
		return;
	}
	if (!display->initForDevice(this) || !display->attach(this) ||
	    !display->start(this)) {
		IOLog("PearVirtIOGpu: display service start failed\n");
		display->release();
		return;
	}
	fDisplay = display;

	/*
	 * There is one XNU video console. A directly visible GOP is the boot
	 * display; do not replace it merely because a secondary GPU matched.
	 * VirtIO-only guests have no linear GOP and still need host presentation.
	 * Start the console before publishing the service to its test client.
	 */
	if (pear_video_console_uses_gop()) {
		IOLog("PearVirtIOGpu: keeping the firmware text console\n");
	} else {
		PearConsoleDevice console = {this, consoleInfo, consolePixels, consolePresent};
		if (fConsole.start(console)) {
			IOLog("PearVirtIOGpu: kernel console mirrored to the scanout\n");
		}
	}
	display->registerService();
	IOLog("PearVirtIOGpu: framebuffer service published, modes=%u\n",
	    (unsigned)modeCount());
}

/*
 * Build a complete scanout: DMA buffer, 2D resource, backing list and the
 * SET_SCANOUT that makes it live. Only after the device accepts the new
 * scanout is the previous resource retired, so a failed mode change leaves the
 * old, working mode in place.
 */
bool
PearVirtIOGpu::createScanout(uint32_t width, uint32_t height)
{
	if (!fTransport.common() || width == 0 || height == 0 ||
	    width > kMaxScanoutWidth || height > kMaxScanoutHeight ||
	    width > UINT32_MAX / 4 / height) {
		return false;
	}
	const uint32_t framebufferLength = width * height * 4;
	/* Build into the inactive slot so a failure leaves the live mode intact. */
	const uint32_t nextIndex = fScanoutIndex ^ 1U;
	DmaBuffer &buffer = fScanouts[nextIndex];
	if (buffer.memory) {
		fTransport.releaseBuffer(&buffer);
	}
	if (!fTransport.allocateBuffer(framebufferLength, &buffer)) {
		IOLog("PearVirtIOGpu: framebuffer allocation failed\n");
		return false;
	}
	const uint32_t resourceId = fNextResourceId++;
	GpuResourceCreate2d create = {};
	create.header.type = kGpuCmdResourceCreate2d;
	create.resourceId = resourceId;
	create.format = kGpuFormatB8G8R8X8Unorm;
	create.width = width;
	create.height = height;
	memcpy(fRequest.bytes, &create, sizeof(create));
	if (!submit(&fRequest, sizeof(create), kGpuRespOkNoData, &fResponse)) {
		fTransport.releaseBuffer(&buffer);
		return false;
	}

	/*
	 * Attach every DMA segment, not just the first page: a multi-megabyte
	 * framebuffer is not guaranteed to be one contiguous device range. The
	 * control request buffer is one page, so a runaway segment count is a hard
	 * error rather than a truncated list.
	 */
	GpuResourceAttachBacking attach = {};
	attach.header.type = kGpuCmdResourceAttachBacking;
	attach.resourceId = resourceId;
	attach.entryCount = buffer.segmentCount;
	const uint32_t attachLength = sizeof(attach) +
	    buffer.segmentCount * sizeof(GpuMemEntry);
	if (attachLength > fRequest.length) {
		fTransport.releaseBuffer(&buffer);
		return false;
	}
	memcpy(fRequest.bytes, &attach, sizeof(attach));
	GpuMemEntry *entries =
	    (GpuMemEntry *)(fRequest.bytes + sizeof(attach));
	for (uint32_t index = 0; index < buffer.segmentCount; ++index) {
		entries[index].address = buffer.segments[index].iova;
		entries[index].length = buffer.segments[index].length;
	}
	if (!submit(&fRequest, attachLength, kGpuRespOkNoData, &fResponse)) {
		fTransport.releaseBuffer(&buffer);
		return false;
	}

	GpuSetScanout scanout = {};
	scanout.header.type = kGpuCmdSetScanout;
	scanout.rect.width = width;
	scanout.rect.height = height;
	scanout.scanoutId = 0;
	scanout.resourceId = resourceId;
	memcpy(fRequest.bytes, &scanout, sizeof(scanout));
	if (!submit(&fRequest, sizeof(scanout), kGpuRespOkNoData, &fResponse)) {
		fTransport.releaseBuffer(&buffer);
		return false;
	}

	const uint32_t previous = fResourceId;
	const uint32_t previousIndex = fScanoutIndex;
	fScanoutIndex = nextIndex;
	fResourceId = resourceId;
	fWidth = width;
	fHeight = height;
	fTransport.synchronize(true);

	if (previous != 0) {
		GpuResourceUnref unref = {};
		unref.header.type = kGpuCmdResourceUnref;
		unref.resourceId = previous;
		memcpy(fRequest.bytes, &unref, sizeof(unref));
		if (!submit(&fRequest, sizeof(unref), kGpuRespOkNoData, &fResponse)) {
			IOLog("PearVirtIOGpu: resource %u was not unref'd\n", previous);
		}
	}
	if (previousIndex != fScanoutIndex && fScanouts[previousIndex].memory) {
		fTransport.releaseBuffer(&fScanouts[previousIndex]);
	}
	return true;
}

/* A recognisable start image: colour bands plus a white positioning marker. */
void
PearVirtIOGpu::drawBootPattern()
{
	uint32_t *pixels = (uint32_t *)scanout().bytes;
	for (uint32_t y = 0; y < fHeight; ++y) {
		for (uint32_t x = 0; x < fWidth; ++x) {
			/* B8G8R8X8: low byte is blue, then green, red, unused. */
			uint32_t colour;
			if (y < fHeight / 3) {
				colour = 0x00202020U;
			} else if (y < (2 * fHeight) / 3) {
				colour = 0x00408040U;
			} else {
				colour = 0x00204080U;
			}
			if (x >= 64 && x < 128 && y >= 64 && y < 128) {
				colour = 0x00FFFFFFU;
			}
			pixels[y * fWidth + x] = colour;
		}
	}
	fTransport.synchronize(true);
}

bool
PearVirtIOGpu::info(PearFBInfo *out) const
{
	if (!out || !scanout().memory || fWidth == 0 || fHeight == 0) {
		return false;
	}
	*out = {};
	out->width = fWidth;
	out->height = fHeight;
	out->stride = fWidth * 4;
	out->depth = 32;
	out->format = kPearFBPixelBGRX;
	out->modeCount = modeCount();
	out->base = scanout().memory->getPhysicalAddress();
	out->length = scanout().length;
	return true;
}

uint32_t
PearVirtIOGpu::modeCount() const
{
	return sizeof(kModes) / sizeof(kModes[0]);
}

bool
PearVirtIOGpu::mode(uint32_t index, PearFBMode *out) const
{
	if (!out || index >= modeCount()) {
		return false;
	}
	*out = kModes[index];
	return true;
}

bool
PearVirtIOGpu::setMode(uint32_t width, uint32_t height)
{
	bool advertised = false;
	for (uint32_t index = 0; index < modeCount(); ++index) {
		if (kModes[index].width == width && kModes[index].height == height) {
			advertised = true;
			break;
		}
	}
	if (!advertised) {
		IOLog("PearVirtIOGpu: mode %ux%u is not advertised\n",
		    (unsigned)width, (unsigned)height);
		return false;
	}
	if (width == fWidth && height == fHeight) {
		return true;
	}
	/* The console draws into the live scanout; hold it during the swap. */
	fConsole.suspend();
	bool switched = createScanout(width, height);
	if (switched) {
		/* A mode change clears the visible surface; consumers redraw. */
		memset(scanout().bytes, 0, scanout().length);
		fTransport.synchronize(true);
		switched = present({0, 0, fWidth, fHeight});
	}
	fConsole.resume();
	if (!switched) {
		IOLog("PearVirtIOGpu: mode change to %ux%u failed\n",
		    (unsigned)width, (unsigned)height);
		return false;
	}
	IOLog("PearVirtIOGpu: mode change active %ux%u\n",
	    (unsigned)fWidth, (unsigned)fHeight);
	return true;
}

uint8_t *
PearVirtIOGpu::pixels(uint32_t *length, uint32_t *stride) const
{
	if (!scanout().bytes || fWidth == 0 || fHeight == 0) {
		return NULL;
	}
	if (length) {
		*length = scanout().length;
	}
	if (stride) {
		*stride = fWidth * 4;
	}
	return scanout().bytes;
}

/*
 * Push a rectangle to the host. The guest writes the DMA backing, so a
 * TRANSFER_TO_HOST_2D must precede the FLUSH; without it the host may show
 * stale content from the previous frame.
 */
bool
PearVirtIOGpu::present(const PearFBRect &rect)
{
	if (!fTransport.common() || fResourceId == 0 || fWidth == 0 ||
	    fHeight == 0) {
		return false;
	}
	GpuRect area = {};
	area.x = rect.x < fWidth ? rect.x : 0;
	area.y = rect.y < fHeight ? rect.y : 0;
	area.width = rect.width && rect.x + rect.width <= fWidth
	    ? rect.width : fWidth - area.x;
	area.height = rect.height && rect.y + rect.height <= fHeight
	    ? rect.height : fHeight - area.y;
	if (area.width == 0 || area.height == 0) {
		return false;
	}
	fTransport.synchronize(true);

	GpuTransferToHost2d transfer = {};
	transfer.header.type = kGpuCmdTransferToHost2d;
	transfer.rect = area;
	transfer.offset = (uint64_t)area.y * fWidth * 4 + (uint64_t)area.x * 4;
	transfer.resourceId = fResourceId;
	memcpy(fRequest.bytes, &transfer, sizeof(transfer));
	if (!submit(&fRequest, sizeof(transfer), kGpuRespOkNoData, &fResponse)) {
		IOLog("PearVirtIOGpu: transfer of %ux%u at %u,%u failed\n",
		    (unsigned)area.width, (unsigned)area.height,
		    (unsigned)area.x, (unsigned)area.y);
		return false;
	}

	GpuResourceFlush flush = {};
	flush.header.type = kGpuCmdResourceFlush;
	flush.rect = area;
	flush.resourceId = fResourceId;
	memcpy(fRequest.bytes, &flush, sizeof(flush));
	if (!submit(&fRequest, sizeof(flush), kGpuRespOkNoData, &fResponse)) {
		IOLog("PearVirtIOGpu: flush failed\n");
		return false;
	}
	return true;
}

void
PearVirtIOGpu::stop(IOService *provider)
{
	fConsole.stop();
	if (fDisplay) {
		PearFramebuffer *display = OSDynamicCast(PearFramebuffer, fDisplay);
		if (display) {
			display->invalidate();
		}
		fDisplay = NULL;
	}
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
	fConsole.stop();
	if (fDisplay) {
		PearFramebuffer *display = OSDynamicCast(PearFramebuffer, fDisplay);
		if (display) {
			display->invalidate();
			display->terminate(kIOServiceSynchronous);
			display->release();
		}
		fDisplay = NULL;
	}
	fTransport.releaseBuffer(&fScanouts[0]);
	fTransport.releaseBuffer(&fScanouts[1]);
	fTransport.releaseBuffer(&fRequest);
	fTransport.releaseBuffer(&fResponse);
	fTransport.release();
	if (fControlLock) {
		IOLockFree(fControlLock);
		fControlLock = NULL;
	}
	super::free();
}

/*
 * Display service. Every entry point re-checks the device pointer: a client
 * that holds the service across a device stop gets a clean error, never a
 * stale transport call.
 */
bool
PearFramebuffer::initForDevice(PearVirtIOGpu *device)
{
	if (!device || !super::init()) {
		return false;
	}
	fDevice = device;
	fModeGeneration = 0;
	/* Registry metadata lets a display client filter without a probe. */
	setProperty("pearos,framebuffer", "virtio-gpu-2d");
	PearFBInfo info = {};
	if (device->info(&info)) {
		setProperty("width", info.width, 32);
		setProperty("height", info.height, 32);
		setProperty("stride", info.stride, 32);
		setProperty("depth", info.depth, 32);
		setProperty("format", info.format, 32);
		setProperty("framebuffer-base", info.base, 64);
		setProperty("framebuffer-length", info.length, 32);
	}
	return true;
}

void
PearFramebuffer::invalidate()
{
	fDevice = NULL;
}

void
PearFramebuffer::stop(IOService *)
{
	fDevice = NULL;
}

IOReturn
PearFramebuffer::callPlatformFunction(const char *name, bool wait,
    void *a, void *b, void *c, void *d)
{
	if (!name) {
		return kIOReturnBadArgument;
	}
	PearVirtIOGpu *device = fDevice;
	if (!device) {
		return kIOReturnOffline;
	}
	const bool getInfo = !strcmp(name, kPearFBGetInfoFunction);
	const bool getModes = !strcmp(name, kPearFBGetModesFunction);
	const bool setMode = !strcmp(name, kPearFBSetModeFunction);
	const bool mapPixels = !strcmp(name, kPearFBMapPixelsFunction);
	const bool present = !strcmp(name, kPearFBPresentFunction);
	if (!getInfo && !getModes && !setMode && !mapPixels && !present) {
		return super::callPlatformFunction(name, wait, a, b, c, d);
	}

	if (getInfo) {
		return device->info((PearFBInfo *)a) ? kIOReturnSuccess
		                                     : kIOReturnNotReady;
	}
	if (getModes) {
		if (!a || !b) {
			return kIOReturnBadArgument;
		}
		PearFBMode *modes = (PearFBMode *)a;
		uint32_t capacity = c ? (uint32_t)(uintptr_t)c : 0;
		uint32_t count = 0;
		while (count < capacity && device->mode(count, &modes[count])) {
			++count;
		}
		*(uint32_t *)b = count;
		return kIOReturnSuccess;
	}
	if (setMode) {
		uint32_t width = (uint32_t)(uintptr_t)a;
		uint32_t height = (uint32_t)(uintptr_t)b;
		if (!device->setMode(width, height)) {
			return kIOReturnUnsupported;
		}
		/* Keep the registry description in step with the new mode. */
		PearFBInfo info = {};
		if (device->info(&info)) {
			setProperty("width", info.width, 32);
			setProperty("height", info.height, 32);
			setProperty("stride", info.stride, 32);
			setProperty("framebuffer-length", info.length, 32);
			setProperty("mode-generation", ++fModeGeneration, 32);
		}
		return kIOReturnSuccess;
	}
	if (mapPixels) {
		PearFBPixels *view = (PearFBPixels *)a;
		if (!view) {
			return kIOReturnBadArgument;
		}
		uint32_t length = 0;
		uint32_t stride = 0;
		uint8_t *bytes = device->pixels(&length, &stride);
		if (!bytes) {
			return kIOReturnNotReady;
		}
		view->bytes = bytes;
		view->length = length;
		view->stride = stride;
		return kIOReturnSuccess;
	}
	PearFBRect *rect = (PearFBRect *)a;
	PearFBRect whole = {};
	if (!rect) {
		PearFBInfo info = {};
		if (!device->info(&info)) {
			return kIOReturnNotReady;
		}
		whole.width = info.width;
		whole.height = info.height;
		rect = &whole;
	}
	if (!device->present(*rect)) {
		return kIOReturnIOError;
	}
	return kIOReturnSuccess;
}

/* FNV-1a over a strided sample of the scanout: cheap but sensitive to layout. */
static uint32_t
framebufferChecksum(const uint8_t *bytes, uint32_t length, uint32_t stride)
{
	uint32_t sum = 2166136261U;
	const uint32_t rows = stride ? length / stride : 0;
	for (uint32_t y = 0; y < rows; ++y) {
		const uint32_t *row =
		    (const uint32_t *)(bytes + (uint64_t)y * stride);
		for (uint32_t x = 0; x < stride / 4; x += 7) {
			sum = (sum ^ row[x]) * 16777619U;
		}
	}
	return sum;
}

bool
PearFBTest::start(IOService *provider)
{
	if (!provider || !super::start(provider)) {
		return false;
	}
	if (!provider->open(this)) {
		IOLog("PearFBTest: display service is busy\n");
		return false;
	}
	PearFBInfo info = {};
	if (provider->callPlatformFunction(kPearFBGetInfoFunction, false, &info,
	    NULL, NULL, NULL) != kIOReturnSuccess || info.width == 0 ||
	    info.height == 0 || info.stride < info.width * 4 ||
	    info.depth != 32 || info.format != kPearFBPixelBGRX ||
	    info.length < info.stride * info.height) {
		IOLog("PearFBTest: invalid display description\n");
		provider->close(this);
		return false;
	}
	IOLog("PearFBTest: service reports %ux%u stride %u depth %u base 0x%llx\n",
	    info.width, info.height, info.stride, info.depth,
	    (unsigned long long)info.base);

	PearFBMode modes[kPearFBMaxModes] = {};
	uint32_t count = 0;
	if (provider->callPlatformFunction(kPearFBGetModesFunction, false, modes,
	    &count, (void *)(uintptr_t)kPearFBMaxModes, NULL) != kIOReturnSuccess ||
	    count == 0 || count > kPearFBMaxModes) {
		IOLog("PearFBTest: no display modes advertised\n");
		provider->close(this);
		return false;
	}
	uint32_t wantWidth = 0;
	uint32_t wantHeight = 0;
	for (uint32_t index = 0; index < count; ++index) {
		if (modes[index].width == 1024 && modes[index].height == 768) {
			wantWidth = modes[index].width;
			wantHeight = modes[index].height;
		}
	}
	if (wantWidth == 0) {
		IOLog("PearFBTest: 1024x768 is not advertised\n");
		provider->close(this);
		return false;
	}
	IOLog("PearFBTest: %u modes advertised, switching to %ux%u\n",
	    count, wantWidth, wantHeight);
	if (provider->callPlatformFunction(kPearFBSetModeFunction, false,
	    (void *)(uintptr_t)wantWidth, (void *)(uintptr_t)wantHeight,
	    NULL, NULL) != kIOReturnSuccess) {
		IOLog("PearFBTest: mode switch failed\n");
		provider->close(this);
		return false;
	}

	PearFBInfo active = {};
	PearFBPixels view = {};
	if (provider->callPlatformFunction(kPearFBGetInfoFunction, false, &active,
	    NULL, NULL, NULL) != kIOReturnSuccess ||
	    active.width != wantWidth || active.height != wantHeight ||
	    provider->callPlatformFunction(kPearFBMapPixelsFunction, false, &view,
	    NULL, NULL, NULL) != kIOReturnSuccess || !view.bytes ||
	    view.length < active.stride * active.height) {
		IOLog("PearFBTest: mode did not become current\n");
		provider->close(this);
		return false;
	}
	IOLog("PearFBTest: mode %ux%u current, %u bytes mapped\n",
	    active.width, active.height, view.length);

	/*
	 * On a secondary display, the mode and mapped-pixel contract above
	 * must still work, but the boot console belongs to GOP. Do not wait for
	 * text that should never be drawn here or overwrite that display.
	 */
	if (pear_video_console_uses_gop()) {
		if (provider->callPlatformFunction(kPearFBPresentFunction, false, NULL,
		    NULL, NULL, NULL) != kIOReturnSuccess) {
			IOLog("PearFBTest: secondary display present failed\n");
			provider->close(this);
			return false;
		}
		IOLog("PearFBTest: secondary display mapping verified\n");
		IOLog("PearFBTest: framebuffer service verified\n");
		provider->close(this);
		return true;
	}

	/*
	 * The primary VirtIO scanout carries the kernel text console. Wait for
	 * the console thread to render at the new geometry, then read it back.
	 */
	uint32_t lit = 0;
	for (unsigned attempt = 0; attempt < 300; ++attempt) {
		lit = 0;
		for (uint32_t y = 0; y < active.height && y < 128; ++y) {
			const uint32_t *row =
			    (const uint32_t *)(view.bytes + (uint64_t)y * view.stride);
			for (uint32_t x = 0; x < active.width; ++x) {
				if ((row[x] & 0x00FFFFFFU) != 0) {
					++lit;
				}
			}
		}
		if (lit > 200) {
			break;
		}
		IOSleep(10);
	}
	if (lit <= 200) {
		IOLog("PearFBTest: no console text on the scanout\n");
		provider->close(this);
		return false;
	}
	if (provider->callPlatformFunction(kPearFBPresentFunction, false, NULL,
	    NULL, NULL, NULL) != kIOReturnSuccess) {
		IOLog("PearFBTest: present failed\n");
		provider->close(this);
		return false;
	}
	IOLog("PearFBTest: console text present, %u lit pixels in the first rows\n",
	    lit);
	IOLog("PearFBTest: mode %ux%u painted, checksum 0x%08x\n", active.width,
	    active.height, framebufferChecksum(view.bytes, active.length,
	    view.stride));
	IOLog("PearFBTest: framebuffer service verified\n");
	provider->close(this);
	return true;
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
