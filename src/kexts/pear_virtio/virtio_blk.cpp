/* SPDX-License-Identifier: MIT
 *
 * Modern VirtIO PCI block driver on the shared split-ring transport.
 *
 * This first increment is a boot-time read-only validation: it negotiates
 * VERSION_1, reads the device capacity through a normal virtqueue request, and
 * verifies sector 0 against the data QEMU was given. It publishes an IOKit
 * service so later work can adapt a real IOMedia/IOBlockStorageDriver on top.
 */
#include <libkern/libkern.h>
#include <IOKit/IODeviceMemory.h>
#include <IOKit/IOLib.h>
#include <IOKit/IOService.h>
#include <stdint.h>
#include <string.h>
#include "virtio_common.h"

using namespace pearvirtio;

#define super IOService

static constexpr uint64_t kFeatureVersion1 = 1ULL << 32;
static constexpr uint16_t kQueueSize = 8;
static constexpr uint32_t kSectorSize = 512;

/* virtio_blk request types. */
enum : uint32_t {
	kBlkRequestIn = 0,
	kBlkRequestOut = 1,
};

/* Device-specific config offsets. */
enum : uint32_t {
	kBlkConfigCapacity = 0,
};

struct VirtioBlkRequest {
	uint32_t type;
	uint32_t reserved;
	uint64_t sector;
};

class PearVirtIOBlock : public IOService {
	OSDeclareDefaultStructors(PearVirtIOBlock);

	Transport fTransport;
	SplitQueue fQueue;
	DmaPage fRequestPage;
	DmaPage fDataPage;
	uint64_t fCapacitySectors;

	bool submitRequest(uint32_t type, uint64_t sector, uint32_t length);
	IOReturn waitForCompletion(uint8_t *statusOut);

public:
	virtual bool init(OSDictionary *dictionary = NULL) override;
	virtual bool start(IOService *provider) override;
	virtual void stop(IOService *provider) override;
	virtual void free(void) override;
};

OSDefineMetaClassAndStructors(PearVirtIOBlock, IOService);

bool
PearVirtIOBlock::init(OSDictionary *dictionary)
{
	if (!super::init(dictionary)) {
		return false;
	}
	fQueue = {};
	fRequestPage = {};
	fDataPage = {};
	fCapacitySectors = 0;
	return true;
}

bool
PearVirtIOBlock::submitRequest(uint32_t type, uint64_t sector, uint32_t length)
{
	/*
	 * The request page carries the three virtio_blk descriptors:
	 *   0: device-readable request header
	 *   1: device-readable or writable sector data
	 *   2: device-writable status byte
	 * Keeping the layout in one page makes the IOVA arithmetic explicit and
	 * keeps the ring and the payload cache-coherent through one DMA object.
	 */
	VirtioBlkRequest *header = (VirtioBlkRequest *)fRequestPage.bytes;
	header->type = type;
	header->reserved = 0;
	header->sector = sector;
	uint8_t *data = fDataPage.bytes;
	uint8_t *status = fRequestPage.bytes + 1024;

	VirtQueueDescriptor *descriptors = (VirtQueueDescriptor *)fQueue.ring.bytes;
	descriptors[0].address = fRequestPage.iova;
	descriptors[0].length = sizeof(VirtioBlkRequest);
	descriptors[0].flags = kDescriptorNext;
	descriptors[0].next = 1;
	descriptors[1].address = fDataPage.iova;
	descriptors[1].length = length;
	/* The data descriptor must chain on to the status descriptor. */
	descriptors[1].flags = (uint16_t)(kDescriptorNext |
	    (type == kBlkRequestIn ? kDescriptorWrite : 0));
	descriptors[1].next = 2;
	descriptors[2].address = fRequestPage.iova + 1024;
	descriptors[2].length = 1;
	descriptors[2].flags = kDescriptorWrite;
	descriptors[2].next = 0;
	(void)data;

	*status = 0xFF;
	uint16_t *availableRing =
	    (uint16_t *)(fQueue.ring.bytes + fQueue.availableOffset + 4);
	volatile uint16_t *availableIndex =
	    (volatile uint16_t *)(fQueue.ring.bytes + fQueue.availableOffset + 2);
	availableRing[0] = 0;
	__asm__ volatile("" ::: "memory");
	*availableIndex = 1;
	fTransport.synchronize(true);
	fTransport.notifyQueue(0, &fQueue);
	return true;
}

IOReturn
PearVirtIOBlock::waitForCompletion(uint8_t *statusOut)
{
	volatile uint16_t *used =
	    (volatile uint16_t *)(fQueue.ring.bytes + fQueue.usedOffset + 2);
	for (unsigned int attempt = 0; attempt < 2000; ++attempt) {
		fTransport.synchronize(false);
		if (*used != 0) {
			const uint8_t status = fRequestPage.bytes[1024];
			if (statusOut) {
				*statusOut = status;
			}
			return status == 0 ? kIOReturnSuccess : kIOReturnIOError;
		}
		IOSleep(1);
	}
	return kIOReturnTimeout;
}

bool
PearVirtIOBlock::start(IOService *provider)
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

	uint64_t features = 0;
	if (!fTransport.negotiate(kFeatureVersion1, kFeatureVersion1, &features)) {
		return fTransport.fail("block feature negotiation failed");
	}
	if (!fTransport.featuresOk()) {
		return false;
	}
	if (read16(common, kCommonNumQueues) < 1 ||
	    fTransport.deviceConfigLength() < 8) {
		return fTransport.fail("block config or request queue is unavailable");
	}
	/* Capacity is a little-endian 64-bit sector count. */
	uint8_t capacity[8] = {};
	if (!fTransport.readDeviceConfig(kBlkConfigCapacity, capacity,
	    sizeof(capacity))) {
		return fTransport.fail("block capacity is unavailable");
	}
	for (unsigned int index = 0; index < 8; ++index) {
		fCapacitySectors |= (uint64_t)capacity[index] << (index * 8);
	}
	IOLog("PearVirtIOBlock: block capacity %llu sectors (%llu bytes)\n",
	    (unsigned long long)fCapacitySectors,
	    (unsigned long long)(fCapacitySectors * kSectorSize));
	if (fCapacitySectors == 0 ||
	    !fTransport.allocateQueue(0, &fQueue, kQueueSize) ||
	    !fTransport.allocatePage(&fRequestPage) ||
	    !fTransport.allocatePage(&fDataPage) ||
	    !fTransport.configureQueue(0, &fQueue)) {
		return fTransport.fail("block queue setup failed");
	}

	/* Bus mastering is enabled only after every ring mapping is published. */
	if (provider->callPlatformFunction("PearPCIUpdateCommand", false,
	    (void *)(uintptr_t)4, (void *)(uintptr_t)0, NULL, NULL) !=
	    kIOReturnSuccess) {
		return fTransport.fail("PCI owner could not enable block DMA");
	}
	if (!fTransport.driverOk()) {
		return false;
	}
	IOLog("PearVirtIOBlock: block DRIVER_OK with DMA-backed request queue\n");

	if (!submitRequest(kBlkRequestIn, 0, kSectorSize)) {
		return fTransport.fail("block request submission failed");
	}
	uint8_t status = 0xFF;
	IOReturn result = waitForCompletion(&status);
	if (result != kIOReturnSuccess) {
		IOLog("PearVirtIOBlock: block sector 0 failed (status %u, %d)\n",
		    (unsigned)status, result);
		return fTransport.fail("block read validation failed");
	}
	const uint8_t *sector = fDataPage.bytes;
	/* The test image puts its marker at 0x200 and an MBR signature at 0x1FE. */
	if (sector[0x1FE] != 0x55 || sector[0x1FF] != 0xAA) {
		return fTransport.fail("block sector 0 is not the expected disk image");
	}
	IOLog("PearVirtIOBlock: block read sector 0 (MBR signature 55aa)\n");
	registerService();
	return true;
}

void
PearVirtIOBlock::stop(IOService *provider)
{
	if (provider) {
		(void)provider->callPlatformFunction("PearPCIUpdateCommand", false,
		    (void *)(uintptr_t)0, (void *)(uintptr_t)4, NULL, NULL);
	}
	fTransport.reset();
	super::stop(provider);
}

void
PearVirtIOBlock::free(void)
{
	fTransport.release();
	super::free();
}
