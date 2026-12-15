/* SPDX-License-Identifier: MIT
 *
 * Shared modern VirtIO PCI transport plumbing for the pearOS device kexts.
 *
 * Both the network and block drivers use the same layout: a PCI capability
 * chain that points at common-config (type 1), notify (type 2) and
 * device-specific (type 4) windows inside the same 64-bit BAR. This header
 * keeps that discovery, MMIO and DMA handling in one reviewed place instead of
 * duplicating it per device.
 */
#ifndef PEAR_VIRTIO_COMMON_H
#define PEAR_VIRTIO_COMMON_H

#include <IOKit/IODMACommand.h>
#include <IOKit/IOBufferMemoryDescriptor.h>
#include <IOKit/IODeviceMemory.h>
#include <IOKit/IOLib.h>
#include <IOKit/IOMemoryDescriptor.h>
#include <IOKit/IOService.h>
#include <libkern/c++/OSNumber.h>
#include <kern/task.h>
#include <stdint.h>

namespace pearvirtio {

/* VirtIO 1.x common-configuration register offsets. */
enum : uint32_t {
	kCommonDeviceFeatureSelect = 0x00,
	kCommonDeviceFeature = 0x04,
	kCommonDriverFeatureSelect = 0x08,
	kCommonDriverFeature = 0x0C,
	kCommonMsixConfig = 0x10,
	kCommonNumQueues = 0x12,
	kCommonDeviceStatus = 0x14,
	kCommonConfigGeneration = 0x15,
	kCommonQueueSelect = 0x16,
	kCommonQueueSize = 0x18,
	kCommonQueueMsixVector = 0x1A,
	kCommonQueueEnable = 0x1C,
	kCommonQueueNotifyOffset = 0x1E,
	kCommonQueueDesc = 0x20,
	kCommonQueueDriver = 0x28,
	kCommonQueueDevice = 0x30,
	kCommonQueueMinimum = 0x38,
};

enum : uint8_t {
	kStatusAcknowledge = 1,
	kStatusDriver = 2,
	kStatusDriverOk = 4,
	kStatusFeaturesOk = 8,
	kStatusDeviceNeedsReset = 64,
};

/* A single 4 KiB DMA-backed page, mapped to one device-visible IOVA. */
struct DmaPage {
	IOBufferMemoryDescriptor *memory;
	IODMACommand *command;
	uint8_t *bytes;
	uint64_t iova;
};

/* Split-ring layout inside one DmaPage. */
struct SplitQueue {
	DmaPage ring;
	uint16_t size;
	uint16_t notifyOffset;
	uint32_t availableOffset;
	uint32_t usedOffset;
};

struct VirtQueueDescriptor {
	uint64_t address;
	uint32_t length;
	uint16_t flags;
	uint16_t next;
};

/* One device-visible scatter/gather run of a larger buffer. */
struct DmaSegment {
	uint64_t iova;
	uint32_t length;
};

/*
 * A multi-page buffer described by several DMA segments. VirtIO attach-backing
 * and multi-buffer requests need the segment list, not one contiguous IOVA, and
 * a large allocation (a framebuffer) is not guaranteed to map contiguously.
 */
struct DmaBuffer {
	IOBufferMemoryDescriptor *memory;
	IODMACommand *command;
	uint8_t *bytes;
	uint32_t length;
	/* One entry per discontiguous run; a 4 KiB-aligned buffer can need one per
	 * page, so allow a page per MiB-scale framebuffer. */
	DmaSegment segments[1024];
	uint32_t segmentCount;
};

struct VirtQueueUsedElement {
	uint32_t id;
	uint32_t length;
};

enum : uint16_t {
	kDescriptorNext = 1,
	kDescriptorWrite = 2,
};

/*
 * Capability walker and queue helpers. A driver embeds one Transport and calls
 * probe() before touching device state.
 */
class Transport {
public:
	Transport()
		: fBarMaps{}
		, fCommon(NULL)
		, fNotify(NULL)
		, fDeviceConfig(NULL)
		, fCommonLength(0)
		, fNotifyLength(0)
		, fNotifyMultiplier(0)
		, fDeviceConfigLength(0)
		, fNotifyBar(0xFF)
		, fMappedBars(0)
		, fPages{}
		, fPageCount(0)
		, fQueues{}
	{
	}

	bool probe(IOService *pciProvider);
	void release();

	/* Release one allocated DmaBuffer (safe to call on a zeroed buffer). */
	void releaseBuffer(DmaBuffer *buffer);

	/* The transport is not copyable; it owns pages and mappings. */
	Transport(const Transport &) = delete;
	Transport &operator=(const Transport &) = delete;

	volatile uint8_t *common() const
	{
		return fCommon;
	}

	bool allocatePage(DmaPage *page);
	bool allocateBuffer(uint32_t length, DmaBuffer *buffer,
	    IOOptionBits memoryOptions = 0);
	bool allocateQueue(uint16_t index, SplitQueue *queue, uint16_t size);
	bool configureQueue(uint16_t index, SplitQueue *queue, IOService *interruptProvider = NULL);
	bool waitForInterrupt();
	bool hasInterrupt() const { return fInterruptProvider != NULL; }
	const char *interruptMode() const { return fIntx ? "INTx" : "MSI-X"; }
	void notifyQueue(uint16_t index, SplitQueue *queue);
	void synchronize(bool toDevice);
	/* Acknowledge reset before reconfiguring or unmapping DMA buffers. */
	bool reset();

	/* Device-specific config window (capability type 4), if present. */
	volatile uint8_t *deviceConfig() const
	{
		return fDeviceConfig;
	}

	uint32_t deviceConfigLength() const
	{
		return fDeviceConfigLength;
	}

	/* Read a field with the virtio config-generation retry protocol. */
	bool readDeviceConfig(uint8_t offset, uint8_t *dest, uint32_t length);

	/* Negotiate one 64-bit feature word pair; returns the accepted value. */
	bool negotiate(uint64_t offered, uint64_t required, uint64_t *accepted);

	/* FEATURES_OK must be written before queues are programmed. */
	bool featuresOk();

	/* Transition to DRIVER_OK once queues are configured. */
	bool driverOk();

	/* Report a fatal problem and leave the device in the reset state. */
	bool fail(const char *message);

private:
	IOService *fInterruptProvider = NULL;
	bool fIntx = false;
	uint8_t fIsrBar = 0xff;
	uint32_t fIsrOffset = 0;
	IOMemoryMap *fBarMaps[6];
	volatile uint8_t *fCommon;
	volatile uint8_t *fNotify;
	volatile uint8_t *fDeviceConfig;
	uint32_t fCommonLength;
	uint32_t fNotifyLength;
	uint32_t fNotifyMultiplier;
	uint32_t fDeviceConfigLength;
	uint8_t fNotifyBar;
	uint8_t fMappedBars;
	/*
	 * Two queue pairs need four ring pages plus sixteen packet pages. Keep
	 * room for the block and GPU personalities and future queue growth.
	 */
	DmaPage fPages[64];
	uint32_t fPageCount;
	SplitQueue fQueues[16];

	bool mapBar(IOService *provider, uint8_t bar);
};

/* Config-space helpers that every device driver needs. */
bool readConfigDword(IOService *provider, uint8_t offset, uint32_t *value);
bool readConfigByte(IOService *provider, uint8_t offset, uint8_t *value);

/* Small helpers shared by the device drivers. */
void write16(volatile uint8_t *base, uint32_t offset, uint16_t value);
uint16_t read16(volatile uint8_t *base, uint32_t offset);
void write32(volatile uint8_t *base, uint32_t offset, uint32_t value);
uint32_t read32(volatile uint8_t *base, uint32_t offset);
void write64(volatile uint8_t *base, uint32_t offset, uint64_t value);

} /* namespace pearvirtio */

#endif /* PEAR_VIRTIO_COMMON_H */
