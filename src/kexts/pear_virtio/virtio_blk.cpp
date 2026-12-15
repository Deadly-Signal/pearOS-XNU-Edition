/* SPDX-License-Identifier: MIT
 *
 * VirtIO block device adapted to IOStorageFamily.
 *
 * `PearVirtIOBlock` is the IOKit `IOBlockStorageDevice` provider: it owns the
 * virtio-blk request queue and answers the storage stack's `doAsyncReadWrite`,
 * size and write-protection queries. IOStorageFamily's existing
 * `IOBlockStorageDriver` matches this provider and publishes the `IOMedia` that
 * a filesystem (ext4 here) mounts.
 *
 * One outstanding request sleeps for its queue interrupt. Accepted requests
 * invoke the storage completion once,
 * outside the queue lock so that IOStorageFamily can submit another request.
 */
#include <IOKit/IOLocks.h>
#include <IOKit/storage/IOBlockStorageDevice.h>
#include "virtio_common.h"

extern "C" boolean_t PE_parse_boot_argn(const char *, void *, int);

using namespace pearvirtio;

#define super IOBlockStorageDevice

static constexpr uint64_t kFeatureVersion1 = 1ULL << 32;
static constexpr uint64_t kFeatureReadOnly = 1ULL << 5;
static constexpr uint64_t kFeatureFlush = 1ULL << 9;
static constexpr uintptr_t kPCIBusMaster = 1U << 2;
static constexpr uint16_t kAvailNoInterrupt = 1;
static constexpr uint16_t kQueueSize = 8;
static constexpr uint32_t kSectorSize = 512;
static constexpr uint32_t kMaxTransfer = 4096;

enum : uint32_t {
	kBlkRequestIn = 0,
	kBlkRequestOut = 1,
	kBlkRequestFlush = 4,
};

enum : uint32_t {
	kBlkConfigCapacity = 0,
};

enum : uint8_t {
	kBlkStatusOk = 0,
	kBlkStatusIOError = 1,
	kBlkStatusUnsupported = 2,
};

struct VirtioBlkRequest {
	uint32_t type;
	uint32_t reserved;
	uint64_t sector;
};

class PearVirtIOBlock : public IOBlockStorageDevice {
	OSDeclareDefaultStructors(PearVirtIOBlock);

	Transport fTransport;
	SplitQueue fQueue;
	DmaPage fHeaderPage;
	DmaPage fDataPage;
	IOLock *fRequestLock;
	uint64_t fFeatures;
	uint64_t fCapacitySectors;
	uint16_t fQueueIndex;
	bool fOnline;
	bool fDMAExposed;
	bool fTestRecovery;

	IOReturn performRequest(uint32_t type, uint64_t sector, uint32_t length);
	IOReturn multiTransfer(IOMemoryDescriptor *buffer, UInt64 block,
	    UInt64 length, uint32_t type, UInt64 *transferred);
	IOReturn flush();
	bool bringUpTransport(IOService *provider);
	bool recoverTransport(IOService *provider);
	void tearDown(IOService *provider);

public:
	virtual bool init(OSDictionary *dictionary = NULL) override;
	virtual bool start(IOService *provider) override;
	virtual void stop(IOService *provider) override;
	virtual void free(void) override;

	/* IOBlockStorageDevice */
	virtual IOReturn doEjectMedia(void) override;
	virtual IOReturn doFormatMedia(UInt64 byteCapacity) override;
	virtual UInt32 doGetFormatCapacities(UInt64 *capacities,
	    UInt32 capacitiesMaxCount) const override;
	virtual IOReturn doSynchronizeCache(void) override;
	virtual IOReturn reportBlockSize(UInt64 *blockSize) override;
	virtual IOReturn reportEjectability(bool *isEjectable) override;
	virtual IOReturn reportMaxValidBlock(UInt64 *maxBlock) override;
	virtual IOReturn reportMediaState(bool *mediaPresent,
	    bool *changedState = 0) override;
	virtual IOReturn reportPollRequirements(bool *pollRequired,
	    bool *pollIsExpensive) override;
	virtual IOReturn reportRemovability(bool *isRemovable) override;
	virtual IOReturn reportWriteProtection(bool *isWriteProtected) override;
	virtual IOReturn getWriteCacheState(bool *enabled) override;
	virtual char *getVendorString(void) override;
	virtual char *getProductString(void) override;
	virtual char *getRevisionString(void) override;
	virtual char *getAdditionalDeviceInfoString(void) override;
	virtual IOReturn doAsyncReadWrite(IOMemoryDescriptor *buffer,
	    UInt64 block, UInt64 nblks, IOStorageAttributes *attributes,
	    IOStorageCompletion *completion) override;
};

OSDefineMetaClassAndStructors(PearVirtIOBlock, IOBlockStorageDevice);

bool
PearVirtIOBlock::init(OSDictionary *dictionary)
{
	if (!super::init(dictionary)) {
		return false;
	}
	fQueue = {};
	fHeaderPage = {};
	fDataPage = {};
	fRequestLock = IOLockAlloc();
	fFeatures = 0;
	fCapacitySectors = 0;
	fQueueIndex = 0;
	fOnline = false;
	fDMAExposed = false;
	fTestRecovery = false;
	return fRequestLock != NULL;
}

bool
PearVirtIOBlock::bringUpTransport(IOService *provider)
{
	if (!fTransport.probe(provider) || !fTransport.reset()) {
		return false;
	}
	volatile uint8_t *common = fTransport.common();
	common[kCommonDeviceStatus] = kStatusAcknowledge;
	__asm__ volatile("" ::: "memory");
	common[kCommonDeviceStatus] = kStatusAcknowledge | kStatusDriver;
	__asm__ volatile("" ::: "memory");

	if (!fTransport.negotiate(kFeatureVersion1 | kFeatureReadOnly | kFeatureFlush,
	    kFeatureVersion1, &fFeatures)) {
		return fTransport.fail("block feature negotiation failed");
	}
	if (!fTransport.featuresOk()) {
		return false;
	}
	if (read16(common, kCommonNumQueues) < 1 ||
	    fTransport.deviceConfigLength() < 8) {
		return fTransport.fail("block config or request queue is unavailable");
	}
	uint8_t capacity[8] = {};
	if (!fTransport.readDeviceConfig(kBlkConfigCapacity, capacity,
	    sizeof(capacity))) {
		return fTransport.fail("block capacity is unavailable");
	}
	for (unsigned int index = 0; index < 8; ++index) {
		fCapacitySectors |= (uint64_t)capacity[index] << (index * 8);
	}
	if (fCapacitySectors == 0 ||
	    fCapacitySectors > UINT64_MAX / kSectorSize ||
	    !fTransport.allocateQueue(0, &fQueue, kQueueSize) ||
	    !fTransport.allocatePage(&fHeaderPage) ||
	    !fTransport.allocatePage(&fDataPage) ||
	    !fTransport.configureQueue(0, &fQueue, provider)) {
		return fTransport.fail("block queue setup failed");
	}
	write16(fQueue.ring.bytes, fQueue.availableOffset,
	    fTransport.hasInterrupt() ? 0 : kAvailNoInterrupt);
	fTransport.synchronize(true);

	fDMAExposed = true;
	uint32_t command;
	if (provider->callPlatformFunction("PearPCIUpdateCommand", false,
	    (void *)kPCIBusMaster, NULL, NULL, NULL) !=
	    kIOReturnSuccess || !readConfigDword(provider, 0x04, &command) ||
	    (command & kPCIBusMaster) == 0) {
		return fTransport.fail("PCI owner could not enable block DMA");
	}
	return fTransport.driverOk();
}

void
PearVirtIOBlock::tearDown(IOService *provider)
{
	fOnline = false;
	const bool reset = fTransport.reset();
	if (fDMAExposed && provider &&
	    provider->callPlatformFunction("PearPCIUpdateCommand", false,
	    NULL, (void *)kPCIBusMaster, NULL, NULL) != kIOReturnSuccess) {
		IOLog("PearVirtIOBlock: could not clear PCI bus mastering\n");
	}
	if (reset || !fDMAExposed) {
		fTransport.release();
		fDMAExposed = false;
	} else {
		/* Clearing bus mastering alone cannot retire an in-flight transaction. */
		IOLog("PearVirtIOBlock: reset unconfirmed, keeping DMA mappings pinned\n");
	}
}

bool
PearVirtIOBlock::recoverTransport(IOService *provider)
{
	if (!provider) return false;
	tearDown(provider);
	fQueueIndex = 0;
	if (!bringUpTransport(provider)) {
		IOLog("PearVirtIOBlock: reset recovery failed\n");
		return false;
	}
	IOLog("PearVirtIOBlock: reset recovery complete, %llu sectors\n",
	    (unsigned long long)fCapacitySectors);
	return true;
}

IOReturn
PearVirtIOBlock::performRequest(uint32_t type, uint64_t sector, uint32_t length)
{
	if (!fOnline) {
		return kIOReturnOffline;
	}
	volatile uint8_t *common = fTransport.common();
	if (common[kCommonDeviceStatus] & kStatusDeviceNeedsReset) {
		fOnline = recoverTransport(getProvider());
		return kIOReturnOffline;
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
	constexpr uint32_t kStatusOffset = sizeof(VirtioBlkRequest);
	volatile uint8_t *status = fHeaderPage.bytes + kStatusOffset;
	*status = 0xFF;

	/*
	 * The lock keeps one chain in flight. Once it appears in the used
	 * ring, those descriptors and both DMA pages belong to the driver again.
	 */
	VirtQueueDescriptor *head = (VirtQueueDescriptor *)fQueue.ring.bytes;

	head[0].address = fHeaderPage.iova;
	head[0].length = sizeof(VirtioBlkRequest);
	head[0].flags = kDescriptorNext;
	head[0].next = 1;

	if (type == kBlkRequestFlush) {
		head[1].address = fHeaderPage.iova + kStatusOffset;
		head[1].length = 1;
		head[1].flags = kDescriptorWrite;
		head[1].next = 0;
	} else {
		head[1].address = fDataPage.iova;
		head[1].length = length;
		head[1].flags = (uint16_t)(kDescriptorNext |
		    (type == kBlkRequestIn ? kDescriptorWrite : 0));
		head[1].next = 2;
		head[2].address = fHeaderPage.iova + kStatusOffset;
		head[2].length = 1;
		head[2].flags = kDescriptorWrite;
		head[2].next = 0;
	}

	uint16_t *availableRing =
	    (uint16_t *)(fQueue.ring.bytes + fQueue.availableOffset + 4);
	volatile uint16_t *availableIndex =
	    (volatile uint16_t *)(fQueue.ring.bytes + fQueue.availableOffset + 2);
	const uint16_t slot = fQueueIndex % fQueue.size;
	availableRing[slot] = 0;
	__asm__ volatile("" ::: "memory");
	*availableIndex = ++fQueueIndex;
	fTransport.synchronize(true);
	fTransport.notifyQueue(0, &fQueue);

	const volatile uint16_t *used =
	    (volatile uint16_t *)(fQueue.ring.bytes + fQueue.usedOffset + 2);
	const volatile VirtQueueUsedElement *elements =
	    (volatile VirtQueueUsedElement *)(fQueue.ring.bytes + fQueue.usedOffset + 4);
	const uint32_t expected = type == kBlkRequestIn ? length + 1 : 1;
	for (unsigned int attempt = 0; attempt < 5000; ++attempt) {
		// Even a fast completion must have a corresponding external event.
		// The used ring, not the interrupt alone, transfers DMA ownership.
		if (fTransport.hasInterrupt() && !fTransport.waitForInterrupt()) {
			IOLog("PearVirtIOBlock: %s wait failed\n", fTransport.interruptMode());
			break;
		}
		fTransport.synchronize(false);
		if (common[kCommonDeviceStatus] & kStatusDeviceNeedsReset) {
			fOnline = recoverTransport(getProvider());
			return kIOReturnOffline;
		}
		const uint16_t usedIndex = *used;
		if (usedIndex == fQueueIndex) {
			/* On x86, the used-index load precedes the device's data/status loads. */
			__asm__ volatile("" ::: "memory");
			const uint32_t written = elements[slot].length;
			if (elements[slot].id != 0 || written == 0 || written > expected) {
				break;
			}
			switch (*status) {
			case kBlkStatusOk:
				if (fTransport.hasInterrupt() && (fQueueIndex == 1 || type == kBlkRequestFlush)) {
					IOLog("PearVirtIOBlock: %s completion type=%u used=%u\n",
					    fTransport.interruptMode(), type, usedIndex);
				}
				return written == expected ? kIOReturnSuccess : kIOReturnUnderrun;
			case kBlkStatusIOError:
				return kIOReturnIOError;
			case kBlkStatusUnsupported:
				return kIOReturnUnsupported;
			default:
				break;
			}
			break;
		}
		if (usedIndex != (uint16_t)(fQueueIndex - 1)) {
			break;
		}
		if (!fTransport.hasInterrupt()) {
			IOSleep(1);
		}
	}
	/* Never reuse pages if the device may still own the pending request. */
	const IOReturn result = *used == (uint16_t)(fQueueIndex - 1)
	    ? kIOReturnTimeout : kIOReturnIOError;
	IOLog("PearVirtIOBlock: invalid or missing completion for request %u\n", type);
	fOnline = recoverTransport(getProvider());
	return result;
}

/*
 * Run one transfer. The data page is one 4 KiB DMA segment, so transfers are
 * split into kMaxTransfer chunks, each a complete virtio request.
 */
IOReturn
PearVirtIOBlock::multiTransfer(IOMemoryDescriptor *buffer, UInt64 block,
    UInt64 length, uint32_t type, UInt64 *transferred)
{
	while (*transferred < length) {
		const UInt64 offset = *transferred;
		const uint32_t chunk = (uint32_t)IOMin(length - offset, kMaxTransfer);
		if (type == kBlkRequestOut) {
			/* Writes copy the caller's data into the DMA page first. */
			const IOByteCount copied = buffer->readBytes(offset,
			    fDataPage.bytes, chunk);
			if (copied != chunk) {
				return kIOReturnVMError;
			}
		}
		const IOReturn result = performRequest(type, block + offset / kSectorSize,
		    chunk);
		if (result != kIOReturnSuccess) {
			return result;
		}
		if (type == kBlkRequestIn) {
			const IOByteCount copied = buffer->writeBytes(offset,
			    fDataPage.bytes, chunk);
			*transferred += copied;
			if (copied != chunk) {
				return kIOReturnVMError;
			}
		} else {
			*transferred += chunk;
		}
	}
	return kIOReturnSuccess;
}

IOReturn
PearVirtIOBlock::doAsyncReadWrite(IOMemoryDescriptor *buffer, UInt64 block,
    UInt64 nblks, IOStorageAttributes *attributes,
    IOStorageCompletion *completion)
{
	if (!buffer || !completion || !completion->action || nblks == 0 ||
	    block >= fCapacitySectors || nblks > fCapacitySectors - block ||
	    nblks * kSectorSize != buffer->getLength()) {
		return kIOReturnBadArgument;
	}
	const IODirection direction = buffer->getDirection();
	if (direction != kIODirectionOut && direction != kIODirectionIn) {
		return kIOReturnBadArgument;
	}
	const bool write = direction == kIODirectionOut;
	if (write && (fFeatures & kFeatureReadOnly)) {
		return kIOReturnNotWritable;
	}
	UInt64 transferred = 0;
	IOReturn result = kIOReturnOffline;
	IOLockLock(fRequestLock);
	if (fOnline) {
		result = multiTransfer(buffer, block, buffer->getLength(),
		    write ? kBlkRequestOut : kBlkRequestIn, &transferred);
		if (result == kIOReturnSuccess && write && attributes &&
		    (attributes->options & kIOStorageOptionForceUnitAccess)) {
			result = flush();
		}
	}
	IOLockUnlock(fRequestLock);

	/*
	 * IOStorageFamily prepares and owns this descriptor before calling us.
	 * Once we invoke completion, return success even if the I/O itself failed;
	 * a failing return would make IOBlockStorageDriver complete it a second time.
	 */
	completion->action(completion->target, completion->parameter, result, transferred);
	return kIOReturnSuccess;
}

IOReturn
PearVirtIOBlock::flush()
{
	if (!fOnline) {
		return kIOReturnOffline;
	}
	/* Without FLUSH or CONFIG_WCE, virtio-blk writes are write-through. */
	return (fFeatures & kFeatureFlush) && !(fFeatures & kFeatureReadOnly)
	    ? performRequest(kBlkRequestFlush, 0, 0) : kIOReturnSuccess;
}

IOReturn
PearVirtIOBlock::doSynchronizeCache(void)
{
	IOLockLock(fRequestLock);
	const IOReturn result = flush();
	IOLockUnlock(fRequestLock);
	return result;
}

IOReturn
PearVirtIOBlock::doEjectMedia(void)
{
	/* A fixed virtio disk cannot be physically ejected. */
	return kIOReturnUnsupported;
}

IOReturn
PearVirtIOBlock::doFormatMedia(UInt64 byteCapacity)
{
	(void)byteCapacity;
	return kIOReturnUnsupported;
}

UInt32
PearVirtIOBlock::doGetFormatCapacities(UInt64 *capacities,
    UInt32 capacitiesMaxCount) const
{
	if (capacities && capacitiesMaxCount != 0) {
		capacities[0] = fCapacitySectors * kSectorSize;
	}
	return 1;
}

IOReturn
PearVirtIOBlock::reportBlockSize(UInt64 *blockSize)
{
	if (!blockSize) {
		return kIOReturnBadArgument;
	}
	*blockSize = kSectorSize;
	return kIOReturnSuccess;
}

IOReturn
PearVirtIOBlock::reportEjectability(bool *isEjectable)
{
	if (!isEjectable) {
		return kIOReturnBadArgument;
	}
	*isEjectable = false;
	return kIOReturnSuccess;
}

IOReturn
PearVirtIOBlock::reportMaxValidBlock(UInt64 *maxBlock)
{
	if (!maxBlock) {
		return kIOReturnBadArgument;
	}
	*maxBlock = fCapacitySectors - 1;
	return kIOReturnSuccess;
}

IOReturn
PearVirtIOBlock::reportMediaState(bool *mediaPresent, bool *changedState)
{
	if (!mediaPresent) {
		return kIOReturnBadArgument;
	}
	IOLockLock(fRequestLock);
	*mediaPresent = fOnline;
	IOLockUnlock(fRequestLock);
	if (changedState) {
		*changedState = false;
	}
	return kIOReturnSuccess;
}

IOReturn
PearVirtIOBlock::reportPollRequirements(bool *pollRequired,
    bool *pollIsExpensive)
{
	if (!pollRequired || !pollIsExpensive) {
		return kIOReturnBadArgument;
	}
	*pollRequired = false;
	*pollIsExpensive = false;
	return kIOReturnSuccess;
}

IOReturn
PearVirtIOBlock::reportRemovability(bool *isRemovable)
{
	if (!isRemovable) {
		return kIOReturnBadArgument;
	}
	*isRemovable = false;
	return kIOReturnSuccess;
}

IOReturn
PearVirtIOBlock::reportWriteProtection(bool *isWriteProtected)
{
	if (!isWriteProtected) {
		return kIOReturnBadArgument;
	}
	*isWriteProtected = (fFeatures & kFeatureReadOnly) != 0;
	return kIOReturnSuccess;
}

IOReturn
PearVirtIOBlock::getWriteCacheState(bool *enabled)
{
	if (!enabled) {
		return kIOReturnBadArgument;
	}
	*enabled = (fFeatures & (kFeatureFlush | kFeatureReadOnly)) == kFeatureFlush;
	return kIOReturnSuccess;
}

bool
PearVirtIOBlock::start(IOService *provider)
{
	if (!provider || !super::start(provider)) {
		return false;
	}
	if (!bringUpTransport(provider)) {
		tearDown(provider);
		return false;
	}
	unsigned recovery = 0;
	(void)PE_parse_boot_argn("pear_virtio_test_recovery", &recovery,
	    sizeof(recovery));
	fTestRecovery = recovery != 0;
	if (fTestRecovery) {
		IOLog("PearVirtIOBlock: injected reset recovery\n");
		if (!recoverTransport(provider)) {
			return false;
		}
	}
	fOnline = true;
	IOLog("PearVirtIOBlock: block ready %llu sectors (%s, %s)\n",
	    (unsigned long long)fCapacitySectors,
	    (fFeatures & kFeatureReadOnly) ? "read-only" : "writable",
	    (fFeatures & kFeatureFlush) ? "flush supported" : "write-through");
	registerService();
	return true;
}

void
PearVirtIOBlock::stop(IOService *provider)
{
	IOLockLock(fRequestLock);
	tearDown(provider);
	IOLockUnlock(fRequestLock);
	super::stop(provider);
}

char *
PearVirtIOBlock::getVendorString(void)
{
	return (char *)"pearOS";
}

char *
PearVirtIOBlock::getProductString(void)
{
	return (char *)"VirtIO Block Device";
}

char *
PearVirtIOBlock::getRevisionString(void)
{
	return (char *)"0.1.0";
}

char *
PearVirtIOBlock::getAdditionalDeviceInfoString(void)
{
	return (char *)"virtio-blk over the pearOS split-ring transport";
}

void
PearVirtIOBlock::free(void)
{
	/* stop() normally did this; release the lock even on partial-start paths. */
	if (fRequestLock) {
		IOLockFree(fRequestLock);
		fRequestLock = NULL;
	}
	super::free();
}
