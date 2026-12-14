/* SPDX-License-Identifier: MIT
 *
 * Modern VirtIO PCI block driver on the shared split-ring transport.
 *
 * Supports read, write and flush requests against a real virtio-blk device. At
 * boot it runs a self-test: read sector 0 (MBR signature), write a marker to a
 * high sector, flush it to the host, read it back and compare. That covers the
 * three request types a filesystem needs, and the read-back proves the write
 * actually reached QEMU's backing store.
 *
 * The request ring is reused synchronously with monotonically advancing
 * available/used indices; the device owns the used index, so it must never be
 * reset between requests.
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
/* A request payload has to fit one DMA page, one descriptor. */
static constexpr uint32_t kMaxTransfer = 4096;

/* virtio_blk request types. */
enum : uint32_t {
	kBlkRequestIn = 0,
	kBlkRequestOut = 1,
	kBlkRequestFlush = 4,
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
	DmaPage fHeaderPage;
	DmaPage fDataPage;
	uint64_t fCapacitySectors;
	uint16_t fAvailIndex;
	uint16_t fUsedSeen;

	/* Read, write or flush `length` bytes at `sector`. */
	IOReturn performRequest(uint32_t type, uint64_t sector, uint32_t length);
	IOReturn waitForUsed(uint8_t *statusOut);
	bool selfTest();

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
	fHeaderPage = {};
	fDataPage = {};
	fCapacitySectors = 0;
	fAvailIndex = 0;
	fUsedSeen = 0;
	return true;
}

IOReturn
PearVirtIOBlock::performRequest(uint32_t type, uint64_t sector, uint32_t length)
{
	if (length > kMaxTransfer || sector >= fCapacitySectors ||
	    (type != kBlkRequestFlush &&
	    (length == 0 || length % kSectorSize != 0 ||
	    sector + length / kSectorSize > fCapacitySectors))) {
		return kIOReturnBadArgument;
	}

	/*
	 * Header page layout: the 16-byte request header at offset 0 and the
	 * one-byte status at offset 16, so both live in the same DMA-mapped page
	 * while the data uses its own page.
	 */
	VirtioBlkRequest *header = (VirtioBlkRequest *)fHeaderPage.bytes;
	header->type = type;
	header->reserved = 0;
	header->sector = sector;
	uint8_t *status = fHeaderPage.bytes + 16;
	*status = 0xFF;

	/*
	 * Each request gets its own descriptor slots. QEMU retires a chain by its
	 * head id, and reusing one fixed head for successive synchronous requests
	 * leaves the device tracking a stale chain, so later requests never
	 * complete. Three descriptors per request and a ring of eight therefore allow
	 * two in-flight slots; this driver is strictly serial, so a rotating pair of
	 * chains is enough.
	 */
	VirtQueueDescriptor *descriptors = (VirtQueueDescriptor *)fQueue.ring.bytes;
	const uint16_t chain = (uint16_t)((fAvailIndex & 1U) * 3U);
	VirtQueueDescriptor *head = &descriptors[chain];

	head[0].address = fHeaderPage.iova;
	head[0].length = sizeof(VirtioBlkRequest);
	head[0].flags = kDescriptorNext;
	head[0].next = (uint16_t)(chain + 1);

	if (type == kBlkRequestFlush) {
		/* A flush carries no data descriptor; chain header straight to status. */
		head[1].address = fHeaderPage.iova + 16;
		head[1].length = 1;
		head[1].flags = kDescriptorWrite;
		head[1].next = 0;
	} else {
		head[1].address = fDataPage.iova;
		head[1].length = length;
		/* Device-writable only for reads, and it always chains to status. */
		head[1].flags = (uint16_t)(kDescriptorNext |
		    (type == kBlkRequestIn ? kDescriptorWrite : 0));
		head[1].next = (uint16_t)(chain + 2);
		head[2].address = fHeaderPage.iova + 16;
		head[2].length = 1;
		head[2].flags = kDescriptorWrite;
		head[2].next = 0;
	}

	uint16_t *availableRing =
	    (uint16_t *)(fQueue.ring.bytes + fQueue.availableOffset + 4);
	volatile uint16_t *availableIndex =
	    (volatile uint16_t *)(fQueue.ring.bytes + fQueue.availableOffset + 2);
	availableRing[fAvailIndex % fQueue.size] = chain;
	__asm__ volatile("" ::: "memory");
	*availableIndex = (uint16_t)(fAvailIndex + 1);
	fTransport.synchronize(true);
	fTransport.notifyQueue(0, &fQueue);
	return kIOReturnSuccess;
}

IOReturn
PearVirtIOBlock::waitForUsed(uint8_t *statusOut)
{
	volatile uint16_t *used =
	    (volatile uint16_t *)(fQueue.ring.bytes + fQueue.usedOffset + 2);
	for (unsigned int attempt = 0; attempt < 5000; ++attempt) {
		fTransport.synchronize(false);
		if (*used != fUsedSeen) {
			/* The request is retired, so the next one may take the other chain. */
			++fUsedSeen;
			++fAvailIndex;
			const uint8_t status = fHeaderPage.bytes[16];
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
PearVirtIOBlock::selfTest()
{
	/*
	 * 1. Read sector 0 and confirm the disk image's MBR signature.
	 */
	IOReturn result = performRequest(kBlkRequestIn, 0, kSectorSize);
	uint8_t status = 0xFF;
	if (result != kIOReturnSuccess) {
		return false;
	}
	result = waitForUsed(&status);
	if (result != kIOReturnSuccess) {
		IOLog("PearVirtIOBlock: sector 0 read failed (status %u, %d)\n",
		    (unsigned)status, result);
		return false;
	}
	const uint8_t *sector = fDataPage.bytes;
	if (sector[0x1FE] != 0x55 || sector[0x1FF] != 0xAA) {
		IOLog("PearVirtIOBlock: sector 0 is not the expected disk image\n");
		return false;
	}
	IOLog("PearVirtIOBlock: block read sector 0 (MBR signature 55aa)\n");

	/*
	 * 2. Write a marker to the last sector, flush, read it back and compare. The
	 * last sector is chosen so the self-test never disturbs a filesystem that
	 * starts at sector 0.
	 */
	const uint64_t target = fCapacitySectors - 1;
	static const char marker[] = "PEAROS-VIRTIO-BLK-WRITE";
	memset(fDataPage.bytes, 0, kSectorSize);
	memcpy(fDataPage.bytes, marker, sizeof(marker));
	if (performRequest(kBlkRequestOut, target, kSectorSize) != kIOReturnSuccess) {
		return false;
	}
	result = waitForUsed(&status);
	if (result != kIOReturnSuccess) {
		IOLog("PearVirtIOBlock: write to sector %llu failed (status %u, %d)\n",
		    (unsigned long long)target, (unsigned)status, result);
		return false;
	}
	IOLog("PearVirtIOBlock: block wrote marker to sector %llu\n",
	    (unsigned long long)target);

	/* 3. Flush forces the host to persist the write before the read-back. */
	if (performRequest(kBlkRequestFlush, 0, 0) != kIOReturnSuccess) {
		return false;
	}
	result = waitForUsed(&status);
	if (result != kIOReturnSuccess) {
		IOLog("PearVirtIOBlock: flush failed (status %u, %d)\n",
		    (unsigned)status, result);
		return false;
	}
	IOLog("PearVirtIOBlock: block flush completed\n");

	/* 4. Read the sector back and compare against what was written. */
	memset(fDataPage.bytes, 0xA5, kSectorSize);
	if (performRequest(kBlkRequestIn, target, kSectorSize) != kIOReturnSuccess) {
		return false;
	}
	result = waitForUsed(&status);
	if (result != kIOReturnSuccess) {
		IOLog("PearVirtIOBlock: read-back failed (status %u, %d)\n",
		    (unsigned)status, result);
		return false;
	}
	if (memcmp(fDataPage.bytes, marker, sizeof(marker)) != 0) {
		IOLog("PearVirtIOBlock: read-back data does not match the write\n");
		return false;
	}
	IOLog("PearVirtIOBlock: block write/read-back verified at sector %llu\n",
	    (unsigned long long)target);
	return true;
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
	    !fTransport.allocatePage(&fHeaderPage) ||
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

	if (!selfTest()) {
		return fTransport.fail("block self-test failed");
	}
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
