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
#include <IOKit/IOKitKeys.h>
#include <IOKit/IOLib.h>
#include <IOKit/IOService.h>
#include <IOKit/IOUserClient.h>
#include <stdint.h>
#include <string.h>
#include <pearos/pear_framebuffer.h>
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
	{1280, 720, {0, 0}},
	{1024, 768, {0, 0}},
	{800, 600, {0, 0}},
	{640, 480, {0, 0}},
};

class PearFramebuffer;
class PearFramebufferUserClient;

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
	/* Serialized with mode changes by PearFramebuffer::fClientLock. */
	IOUserClient *fDisplayOwner = nullptr;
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
	bool createScanoutLocked(uint32_t width, uint32_t height);
	bool presentLocked(const PearFBRect &rect);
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
	IOReturn setDisplayOwner(IOUserClient *client, bool acquire);
	uint8_t *pixels(uint32_t *length, uint32_t *stride) const;
	IOMemoryDescriptor *copyFramebufferMemory() const;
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
	IOLock *fClientLock;
	IOReturn callPlatformFunctionLocked(const char *name, void *param1,
	    void *param2, void *param3, void *param4);

public:
	bool initForDevice(PearVirtIOGpu *device);
	/* Drop the device pointer when the scanout owner stops. */
	void invalidate();
	virtual void free(void) override;
	virtual IOReturn callPlatformFunction(const char *functionName,
	    bool waitForFunction, void *param1, void *param2,
	    void *param3, void *param4) override;
	virtual void stop(IOService *provider) override;
	IOReturn userPlatformFunction(const char *name, void *param1, void *param2,
	    void *param3, void *param4, uint32_t *modeGeneration = NULL);
	IOReturn userPresent(const PearFBRect *rect, uint32_t modeGeneration);
	IOReturn setDisplayOwner(IOUserClient *client, bool acquire);
	IOMemoryDescriptor *copyFramebufferMemory(uint32_t *modeGeneration);
};

/*
 * Userspace display-server connection. The mapped scanout is the live DMA
 * buffer, not the GPU's MMIO or PCI BARs; all control calls are checked and
 * serialized by IOUserClient's default locking properties.
 */
class PearFramebufferUserClient : public IOUserClient {
	OSDeclareDefaultStructors(PearFramebufferUserClient);

	PearFramebuffer *fService;
	uint32_t fMappedGeneration;

public:
	virtual bool initWithTask(task_t owningTask, void *securityID, UInt32 type,
	    OSDictionary *properties) override;
	virtual bool start(IOService *provider) override;
	virtual void stop(IOService *provider) override;
	virtual IOReturn clientClose(void) override;
	virtual IOReturn externalMethod(uint32_t selector,
	    IOExternalMethodArguments *arguments,
	    IOExternalMethodDispatch *dispatch = NULL,
	    OSObject *target = NULL, void *reference = NULL) override;
	virtual IOReturn clientMemoryForType(UInt32 type, IOOptionBits *options,
	    IOMemoryDescriptor **memory) override;

	IOReturn getInfo(IOExternalMethodArguments *arguments);
	IOReturn getModeCount(IOExternalMethodArguments *arguments);
	IOReturn getMode(IOExternalMethodArguments *arguments);
	IOReturn setMode(IOExternalMethodArguments *arguments);
	IOReturn acquireDisplay() {
		return fService && fMappedGeneration
		    ? fService->setDisplayOwner(this, true) : kIOReturnNotReady;
	}
	IOReturn present(IOExternalMethodArguments *arguments);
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
OSDefineMetaClassAndStructors(PearFramebufferUserClient, IOUserClient);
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

	/*
	 * A device error is still a completed queue element. Retire its available
	 * slot before interpreting the response, or the next submission republishes
	 * the same avail index and the device will stop consuming this queue.
	 */
	++fAvailIndex;
	const GpuCtrlHeader *header = (const GpuCtrlHeader *)response->bytes;
	if (header->type != expectedType) {
		const GpuCtrlHeader *command =
		    (const GpuCtrlHeader *)request->bytes;
		IOLog("PearVirtIOGpu: command 0x%x expected response 0x%x, "
		    "got 0x%x (fence=%llu)\n",
		    (unsigned)command->type, (unsigned)expectedType,
		    (unsigned)header->type, (unsigned long long)command->fenceId);
		return false;
	}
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
	/* Protect request construction and resource replacement from console DMA. */
	IOLockLock(fControlLock);
	const bool ok = createScanoutLocked(width, height);
	IOLockUnlock(fControlLock);
	return ok;
}

bool
PearVirtIOGpu::createScanoutLocked(uint32_t width, uint32_t height)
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
	/*
	 * The scanout must be visible in both kernel and display-server address
	 * spaces. Other VirtIO buffers remain kernel-only.
	 */
	if (!fTransport.allocateBuffer(framebufferLength, &buffer,
	    kIOMemoryKernelUserShared)) {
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
	if (!submitLocked(&fRequest, sizeof(create), kGpuRespOkNoData, &fResponse)) {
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
	if (!submitLocked(&fRequest, attachLength, kGpuRespOkNoData, &fResponse)) {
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
	if (!submitLocked(&fRequest, sizeof(scanout), kGpuRespOkNoData, &fResponse)) {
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
		if (!submitLocked(&fRequest, sizeof(unref), kGpuRespOkNoData, &fResponse)) {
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

IOReturn
PearVirtIOGpu::setDisplayOwner(IOUserClient *client, bool acquire)
{
	if (acquire) {
		if (fDisplayOwner) {
			return fDisplayOwner == client ? kIOReturnSuccess : kIOReturnBusy;
		}
		/* Wait for both glyph rendering and the outstanding flush. */
		fConsole.suspend();
		fDisplayOwner = client;
		IOLog("PearVirtIOGpu: compositor acquired scanout\n");
	} else if (fDisplayOwner == client) {
		fDisplayOwner = nullptr;
		fConsole.resume();
		IOLog("PearVirtIOGpu: compositor released scanout\n");
	}
	return kIOReturnSuccess;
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
	/* A compositor lease spans scanout replacements and failed switches. */
	if (!fDisplayOwner) {
		fConsole.resume();
	}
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

IOMemoryDescriptor *
PearVirtIOGpu::copyFramebufferMemory() const
{
	IOBufferMemoryDescriptor *memory = scanout().memory;
	if (!memory) {
		return NULL;
	}
	memory->retain();
	return memory;
}

/*
 * Push a rectangle to the host. The guest writes the DMA backing, so a
 * TRANSFER_TO_HOST_2D must precede the FLUSH; without it the host may show
 * stale content from the previous frame.
 */
bool
PearVirtIOGpu::present(const PearFBRect &rect)
{
	/* A concurrent transfer must never overwrite a pending flush's header. */
	IOLockLock(fControlLock);
	const bool ok = presentLocked(rect);
	IOLockUnlock(fControlLock);
	return ok;
}

bool
PearVirtIOGpu::presentLocked(const PearFBRect &rect)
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
	if (!submitLocked(&fRequest, sizeof(transfer), kGpuRespOkNoData, &fResponse)) {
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
	if (!submitLocked(&fRequest, sizeof(flush), kGpuRespOkNoData, &fResponse)) {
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
	fModeGeneration = 1;
	fClientLock = IOLockAlloc();
	if (!fClientLock) {
		return false;
	}
	/* Registry metadata lets a display client filter without a probe. */
	setProperty("pearos,framebuffer", "virtio-gpu-2d");
	setProperty("IOUserClientClass", "PearFramebufferUserClient");
	PearFBInfo info = {};
	if (device->info(&info)) {
		setProperty("width", info.width, 32);
		setProperty("height", info.height, 32);
		setProperty("stride", info.stride, 32);
		setProperty("depth", info.depth, 32);
		setProperty("format", info.format, 32);
		setProperty("framebuffer-length", info.length, 32);
		setProperty("mode-generation", fModeGeneration, 32);
	}
	return true;
}

void
PearFramebuffer::invalidate()
{
	if (fClientLock) {
		IOLockLock(fClientLock);
		fDevice = NULL;
		IOLockUnlock(fClientLock);
	}
}

void
PearFramebuffer::stop(IOService *)
{
	invalidate();
}

void
PearFramebuffer::free(void)
{
	if (fClientLock) {
		IOLockFree(fClientLock);
		fClientLock = NULL;
	}
	super::free();
}

IOReturn
PearFramebuffer::callPlatformFunction(const char *name, bool wait,
    void *a, void *b, void *c, void *d)
{
	if (!name) {
		return kIOReturnBadArgument;
	}
	const bool getInfo = !strcmp(name, kPearFBGetInfoFunction);
	const bool getModes = !strcmp(name, kPearFBGetModesFunction);
	const bool setMode = !strcmp(name, kPearFBSetModeFunction);
	const bool mapPixels = !strcmp(name, kPearFBMapPixelsFunction);
	const bool present = !strcmp(name, kPearFBPresentFunction);
	if (!getInfo && !getModes && !setMode && !mapPixels && !present) {
		return super::callPlatformFunction(name, wait, a, b, c, d);
	}

	if (!fClientLock) {
		return kIOReturnOffline;
	}
	IOLockLock(fClientLock);
	IOReturn result = callPlatformFunctionLocked(name, a, b, c, d);
	IOLockUnlock(fClientLock);
	return result;
}

IOReturn
PearFramebuffer::callPlatformFunctionLocked(const char *name, void *a,
    void *b, void *c, void *d)
{
	const bool getInfo = !strcmp(name, kPearFBGetInfoFunction);
	const bool getModes = !strcmp(name, kPearFBGetModesFunction);
	const bool setMode = !strcmp(name, kPearFBSetModeFunction);
	const bool mapPixels = !strcmp(name, kPearFBMapPixelsFunction);
	const bool present = !strcmp(name, kPearFBPresentFunction);
	PearVirtIOGpu *device = fDevice;
	if (!device) {
		return kIOReturnOffline;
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
		PearFBInfo previous = {};
		const bool hadPrevious = device->info(&previous);
		if (!device->setMode(width, height)) {
			return kIOReturnUnsupported;
		}
		/* Keep the registry description in step with the new mode. */
		PearFBInfo info = {};
		if (!device->info(&info)) {
			return kIOReturnNotReady;
		}
		setProperty("width", info.width, 32);
		setProperty("height", info.height, 32);
		setProperty("stride", info.stride, 32);
		setProperty("framebuffer-length", info.length, 32);
		if (!hadPrevious || previous.width != info.width ||
		    previous.height != info.height) {
			if (++fModeGeneration == 0) {
				/* Zero is reserved to mean that a client has no live map. */
				++fModeGeneration;
			}
			setProperty("mode-generation", fModeGeneration, 32);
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

IOReturn
PearFramebuffer::userPlatformFunction(const char *name, void *a, void *b,
    void *c, void *d, uint32_t *generation)
{
	if (!fClientLock) {
		return kIOReturnOffline;
	}
	IOLockLock(fClientLock);
	IOReturn result = callPlatformFunctionLocked(name, a, b, c, d);
	if (result == kIOReturnSuccess && generation) {
		*generation = fModeGeneration;
	}
	IOLockUnlock(fClientLock);
	return result;
}

IOReturn
PearFramebuffer::userPresent(const PearFBRect *rect, uint32_t generation)
{
	if (!fClientLock) {
		return kIOReturnOffline;
	}
	IOLockLock(fClientLock);
	IOReturn result = generation == fModeGeneration
	    ? callPlatformFunctionLocked(kPearFBPresentFunction,
	        (void *)rect, NULL, NULL, NULL)
	    : kIOReturnNotReady;
	IOLockUnlock(fClientLock);
	return result;
}

IOMemoryDescriptor *
PearFramebuffer::copyFramebufferMemory(uint32_t *generation)
{
	if (!fClientLock) {
		return NULL;
	}
	IOLockLock(fClientLock);
	PearVirtIOGpu *device = fDevice;
	IOMemoryDescriptor *memory = device
	    ? device->copyFramebufferMemory() : NULL;
	if (memory && generation) {
		*generation = fModeGeneration;
	}
	IOLockUnlock(fClientLock);
	return memory;
}

IOReturn
PearFramebuffer::setDisplayOwner(IOUserClient *client, bool acquire)
{
	IOLockLock(fClientLock);
	IOReturn result = fDevice ? fDevice->setDisplayOwner(client, acquire)
	    : kIOReturnOffline;
	IOLockUnlock(fClientLock);
	return result;
}

bool
PearFramebufferUserClient::initWithTask(task_t owningTask, void *securityID,
    UInt32 type, OSDictionary *properties)
{
	/*
	 * A writable scanout is a display-server resource. Keep it unavailable to
	 * ordinary processes; the kernel's in-bundle contract test is trusted.
	 */
	if (owningTask != kernel_task &&
	    clientHasPrivilege(securityID, kIOClientPrivilegeAdministrator) !=
	        kIOReturnSuccess) {
		return false;
	}
	return IOUserClient::initWithTask(owningTask, securityID, type,
	    properties);
}

bool
PearFramebufferUserClient::start(IOService *provider)
{
	if (!IOService::start(provider)) {
		return false;
	}
	fService = OSDynamicCast(PearFramebuffer, provider);
	fMappedGeneration = 0;
	if (!fService) {
		return false;
	}

	/* Serialize control and mapping requests for one display connection. */
	setProperty(kIOUserClientDefaultLockingKey, kOSBooleanTrue);
	setProperty(kIOUserClientDefaultLockingSetPropertiesKey, kOSBooleanTrue);
	setProperty(kIOUserClientDefaultLockingSingleThreadExternalMethodKey,
	    kOSBooleanTrue);
	return true;
}

void
PearFramebufferUserClient::stop(IOService *provider)
{
	/* Also reached on task death; only the owner's teardown resumes text. */
	if (fService) {
		fService->setDisplayOwner(this, false);
	}
	fService = NULL;
	fMappedGeneration = 0;
	IOService::stop(provider);
}

IOReturn
PearFramebufferUserClient::clientClose(void)
{
	if (!isInactive()) {
		terminate();
	}
	return kIOReturnSuccess;
}

IOReturn
PearFramebufferUserClient::clientMemoryForType(UInt32 type,
    IOOptionBits *options, IOMemoryDescriptor **memory)
{
	if (!options || !memory) {
		return kIOReturnBadArgument;
	}
	*options = 0;
	*memory = NULL;
	if (type != kPearFBUserClientMemoryScanout || !fService) {
		return kIOReturnBadArgument;
	}
	*memory = fService->copyFramebufferMemory(&fMappedGeneration);
	if (!*memory) {
		return kIOReturnNotReady;
	}
	/* Leave the linear scanout normally cached and writable by its compositor. */
	*options = kIOMapDefaultCache;
	return kIOReturnSuccess;
}

IOReturn
PearFramebufferUserClient::getInfo(IOExternalMethodArguments *arguments)
{
	if (!fService || !arguments || !arguments->structureOutput) {
		return kIOReturnNotReady;
	}
	PearFBInfo info = {};
	uint32_t generation = 0;
	if (fService->userPlatformFunction(kPearFBGetInfoFunction, &info,
	    NULL, NULL, NULL, &generation) != kIOReturnSuccess) {
		return kIOReturnNotReady;
	}
	PearFBClientInfo *out =
	    (PearFBClientInfo *)arguments->structureOutput;
	out->width = info.width;
	out->height = info.height;
	out->stride = info.stride;
	out->depth = info.depth;
	out->format = info.format;
	out->modeCount = info.modeCount;
	out->length = info.length;
	out->modeGeneration = generation;
	return kIOReturnSuccess;
}

IOReturn
PearFramebufferUserClient::getModeCount(IOExternalMethodArguments *arguments)
{
	if (!fService || !arguments || !arguments->scalarOutput) {
		return kIOReturnNotReady;
	}
	PearFBMode modes[kPearFBMaxModes] = {};
	uint32_t count = 0;
	IOReturn result = fService->userPlatformFunction(kPearFBGetModesFunction,
	    modes, &count, (void *)(uintptr_t)kPearFBMaxModes, NULL);
	if (result != kIOReturnSuccess || count > kPearFBMaxModes) {
		return result == kIOReturnSuccess ? kIOReturnError : result;
	}
	arguments->scalarOutput[0] = count;
	return kIOReturnSuccess;
}

IOReturn
PearFramebufferUserClient::getMode(IOExternalMethodArguments *arguments)
{
	if (!fService || !arguments || !arguments->scalarInput ||
	    !arguments->structureOutput) {
		return kIOReturnBadArgument;
	}
	const uint64_t index = arguments->scalarInput[0];
	if (index >= kPearFBMaxModes) {
		return kIOReturnBadArgument;
	}
	PearFBMode modes[kPearFBMaxModes] = {};
	uint32_t count = 0;
	IOReturn result = fService->userPlatformFunction(kPearFBGetModesFunction,
	    modes, &count, (void *)(uintptr_t)kPearFBMaxModes, NULL);
	if (result != kIOReturnSuccess) {
		return result;
	}
	if (index >= count || count > kPearFBMaxModes) {
		return kIOReturnBadArgument;
	}
	*(PearFBMode *)arguments->structureOutput = modes[index];
	return kIOReturnSuccess;
}

IOReturn
PearFramebufferUserClient::setMode(IOExternalMethodArguments *arguments)
{
	if (!fService || !arguments || !arguments->scalarInput) {
		return kIOReturnBadArgument;
	}
	if (arguments->scalarInput[0] > UINT32_MAX ||
	    arguments->scalarInput[1] > UINT32_MAX) {
		return kIOReturnBadArgument;
	}
	IOReturn result = fService->userPlatformFunction(kPearFBSetModeFunction,
	    (void *)(uintptr_t)arguments->scalarInput[0],
	    (void *)(uintptr_t)arguments->scalarInput[1], NULL, NULL);
	if (result == kIOReturnSuccess) {
		/* Force an explicit remap before drawing or presenting after a mode set. */
		fMappedGeneration = 0;
	}
	return result;
}

IOReturn
PearFramebufferUserClient::present(IOExternalMethodArguments *arguments)
{
	if (!fService || !arguments || !arguments->structureInput) {
		return kIOReturnBadArgument;
	}
	if (fMappedGeneration == 0) {
		return kIOReturnNotReady;
	}
	const PearFBRect *rect =
	    (const PearFBRect *)arguments->structureInput;
	return fService->userPresent(rect, fMappedGeneration);
}

static IOReturn
pearFBUserClientGetInfo(OSObject *target, void *,
    IOExternalMethodArguments *arguments)
{
	PearFramebufferUserClient *client =
	    OSDynamicCast(PearFramebufferUserClient, target);
	return client ? client->getInfo(arguments) : kIOReturnBadArgument;
}

static IOReturn
pearFBUserClientGetModeCount(OSObject *target, void *,
    IOExternalMethodArguments *arguments)
{
	PearFramebufferUserClient *client =
	    OSDynamicCast(PearFramebufferUserClient, target);
	return client ? client->getModeCount(arguments) : kIOReturnBadArgument;
}

static IOReturn
pearFBUserClientGetMode(OSObject *target, void *,
    IOExternalMethodArguments *arguments)
{
	PearFramebufferUserClient *client =
	    OSDynamicCast(PearFramebufferUserClient, target);
	return client ? client->getMode(arguments) : kIOReturnBadArgument;
}

static IOReturn
pearFBUserClientSetMode(OSObject *target, void *,
    IOExternalMethodArguments *arguments)
{
	PearFramebufferUserClient *client =
	    OSDynamicCast(PearFramebufferUserClient, target);
	return client ? client->setMode(arguments) : kIOReturnBadArgument;
}

static IOReturn
pearFBUserClientPresent(OSObject *target, void *,
    IOExternalMethodArguments *arguments)
{
	PearFramebufferUserClient *client =
	    OSDynamicCast(PearFramebufferUserClient, target);
	return client ? client->present(arguments) : kIOReturnBadArgument;
}

static IOReturn
pearFBUserClientAcquireDisplay(OSObject *target, void *, IOExternalMethodArguments *)
{
	PearFramebufferUserClient *client =
	    OSDynamicCast(PearFramebufferUserClient, target);
	return client ? client->acquireDisplay() : kIOReturnBadArgument;
}

IOReturn
PearFramebufferUserClient::externalMethod(uint32_t selector,
    IOExternalMethodArguments *arguments, IOExternalMethodDispatch *,
    OSObject *, void *)
{
	static IOExternalMethodDispatch dispatch[] = {
		{
			.function = pearFBUserClientGetInfo,
			.checkScalarInputCount = 0,
			.checkStructureInputSize = 0,
			.checkScalarOutputCount = 0,
			.checkStructureOutputSize = sizeof(PearFBClientInfo),
		},
		{
			.function = pearFBUserClientGetModeCount,
			.checkScalarInputCount = 0,
			.checkStructureInputSize = 0,
			.checkScalarOutputCount = 1,
			.checkStructureOutputSize = 0,
		},
		{
			.function = pearFBUserClientGetMode,
			.checkScalarInputCount = 1,
			.checkStructureInputSize = 0,
			.checkScalarOutputCount = 0,
			.checkStructureOutputSize = sizeof(PearFBMode),
		},
		{
			.function = pearFBUserClientSetMode,
			.checkScalarInputCount = 2,
			.checkStructureInputSize = 0,
			.checkScalarOutputCount = 0,
			.checkStructureOutputSize = 0,
		},
		{
			.function = pearFBUserClientPresent,
			.checkScalarInputCount = 0,
			.checkStructureInputSize = sizeof(PearFBRect),
			.checkScalarOutputCount = 0,
			.checkStructureOutputSize = 0,
		},
		{ .function = pearFBUserClientAcquireDisplay },
	};
	if (!arguments || selector >= sizeof(dispatch) / sizeof(dispatch[0])) {
		return kIOReturnBadArgument;
	}
	return IOUserClient::externalMethod(selector, arguments,
	    &dispatch[selector], this, NULL);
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

/*
 * Exercise the same IOUserClient entry points used by IOKitLib. The boot-time
 * client runs in kernel_task here, while the userspace library has a separate
 * host-side contract test for Mach-port and mapping lifecycle behavior.
 */
static bool
verifyPearFBUserClient(IOService *service, uint32_t width, uint32_t height)
{
	IOUserClient *baseClient = NULL;
	IOReturn result = service->newUserClient(kernel_task, kernel_task, 0,
	    NULL, &baseClient);
	PearFramebufferUserClient *client =
	    OSDynamicCast(PearFramebufferUserClient, baseClient);
	if (result != kIOReturnSuccess || !client) {
		IOLog("PearFBTest: IOUserClient creation failed 0x%x\n", result);
		if (baseClient) {
			baseClient->release();
		}
		return false;
	}

	PearFBClientInfo info = {};
	IOExternalMethodArguments args = {};
	args.structureOutput = &info;
	args.structureOutputSize = sizeof(info);
	bool ok = client->getInfo(&args) == kIOReturnSuccess &&
	    info.width == width && info.height == height &&
	    info.format == kPearFBPixelBGRX && info.modeGeneration != 0;

	uint64_t modeCount = 0;
	args = {};
	args.scalarOutput = &modeCount;
	args.scalarOutputCount = 1;
	ok = ok && client->getModeCount(&args) == kIOReturnSuccess &&
	    modeCount > 0 && modeCount <= kPearFBMaxModes;

	uint64_t modeIndex = 1;
	PearFBMode mode = {};
	args = {};
	args.scalarInput = &modeIndex;
	args.scalarInputCount = 1;
	args.structureOutput = &mode;
	args.structureOutputSize = sizeof(mode);
	ok = ok && client->getMode(&args) == kIOReturnSuccess &&
	    mode.width != 0 && mode.height != 0;

	const uint64_t requestedMode[2] = {width, height};
	args = {};
	args.scalarInput = requestedMode;
	args.scalarInputCount = 2;
	ok = ok && client->setMode(&args) == kIOReturnSuccess;

	IOOptionBits mapOptions = 0;
	IOMemoryDescriptor *memory = NULL;
	result = ok ? client->clientMemoryForType(
	    kPearFBUserClientMemoryScanout, &mapOptions, &memory)
	           : kIOReturnError;
	IOMemoryMap *mapping = NULL;
	if (result == kIOReturnSuccess && memory) {
		mapping = memory->createMappingInTask(kernel_task, 0,
		    kIOMapAnywhere | mapOptions);
	}
	if (!mapping || mapping->getSize() < info.length) {
		ok = false;
	} else {
		PearFBRect rect = {width - 1, height - 1, 1, 1};
		args = {};
		args.structureInput = &rect;
		args.structureInputSize = sizeof(rect);
		volatile uint32_t *pixels =
		    (volatile uint32_t *)mapping->getVirtualAddress();
		pixels[(uint64_t)(height - 1) * info.stride / 4 + width - 1] =
		    0x0000FF00U;
		ok = client->present(&args) == kIOReturnSuccess;
	}
	if (mapping) {
		mapping->release();
	}
	if (memory) {
		memory->release();
	}
	(void)client->clientClose();
	client->release();
	if (ok) {
		IOLog("PearFBTest: IOUserClient selectors and mapped scanout verified\n");
	}
	return ok;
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
	/* Boot the desktop at 720p: a wide 16:9 mode that stays light enough for
	 * the software compositor under emulation, unlike 1920x1080. */
	for (uint32_t index = 0; index < count; ++index) {
		if (modes[index].width == 1280 && modes[index].height == 720) {
			wantWidth = modes[index].width;
			wantHeight = modes[index].height;
			break;
		}
	}
	if (wantWidth == 0) {
		IOLog("PearFBTest: 1280x720 is not advertised\n");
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
	if (!verifyPearFBUserClient(provider, active.width, active.height)) {
		IOLog("PearFBTest: IOUserClient contract failed\n");
		provider->close(this);
		return false;
	}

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
