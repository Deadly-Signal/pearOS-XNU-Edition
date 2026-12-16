/* SPDX-License-Identifier: MIT
 *
 * Implementation of the shared modern VirtIO PCI transport.
 *
 * The PCI provider (PearPCIScan) owns configuration space; this file only uses
 * the provider-mediated read/command operations and the validated IOKit MMIO
 * and DMA APIs. No device-visible memory is ever a raw guest virtual address.
 */
#include <mach/kmod.h>
#include <libkern/libkern.h>
#include <string.h>
#include "virtio_common.h"

namespace pearvirtio {

static const char *const kBarSizeKeys[6] = {
	"bar0-size", "bar1-size", "bar2-size",
	"bar3-size", "bar4-size", "bar5-size"
};
static const char *const kBarMemoryIndexKeys[6] = {
	"bar0-memory-index", "bar1-memory-index", "bar2-memory-index",
	"bar3-memory-index", "bar4-memory-index", "bar5-memory-index"
};

bool
readConfigDword(IOService *provider, uint8_t offset, uint32_t *value)
{
	return value && (offset & 3U) == 0 &&
	    provider->callPlatformFunction("PearPCIReadConfigDword", false,
	        (void *)(uintptr_t)offset, value, NULL, NULL) == kIOReturnSuccess;
}

bool
readConfigByte(IOService *provider, uint8_t offset, uint8_t *value)
{
	uint32_t dword = 0;
	if (!value || !readConfigDword(provider, (uint8_t)(offset & ~3U),
	    &dword)) {
		return false;
	}
	*value = (uint8_t)(dword >> ((offset & 3U) * 8));
	return true;
}

void
write16(volatile uint8_t *base, uint32_t offset, uint16_t value)
{
	*(volatile uint16_t *)(base + offset) = value;
	__asm__ volatile("" ::: "memory");
}

uint16_t
read16(volatile uint8_t *base, uint32_t offset)
{
	return *(volatile uint16_t *)(base + offset);
}

void
write32(volatile uint8_t *base, uint32_t offset, uint32_t value)
{
	*(volatile uint32_t *)(base + offset) = value;
	__asm__ volatile("" ::: "memory");
}

uint32_t
read32(volatile uint8_t *base, uint32_t offset)
{
	return *(volatile uint32_t *)(base + offset);
}

void
write64(volatile uint8_t *base, uint32_t offset, uint64_t value)
{
	*(volatile uint64_t *)(base + offset) = value;
	__asm__ volatile("" ::: "memory");
}

bool
Transport::mapBar(IOService *provider, uint8_t bar)
{
	if (bar >= 6 || (fMappedBars & (1U << bar)) != 0) {
		return bar < 6;
	}
	OSNumber *memoryIndex = OSDynamicCast(OSNumber,
	    provider->getProperty(kBarMemoryIndexKeys[bar]));
	if (!memoryIndex ||
	    memoryIndex->unsigned32BitValue() >= provider->getDeviceMemoryCount()) {
		IOLog("PearVirtIO: BAR%u has no validated memory index\n",
		    (unsigned)bar);
		return false;
	}
	fBarMaps[bar] = provider->mapDeviceMemoryWithIndex(
	    memoryIndex->unsigned32BitValue(), kIOMapDefaultCache);
	if (!fBarMaps[bar] || !fBarMaps[bar]->getVirtualAddress()) {
		IOLog("PearVirtIO: could not map BAR%u\n", (unsigned)bar);
		return false;
	}
	fMappedBars |= (uint8_t)(1U << bar);
	return true;
}

bool
Transport::probe(IOService *provider)
{
	uint32_t header = 0;
	uint8_t capability = 0;
	if (!provider ||
	    !readConfigDword(provider, 0x04, &header) ||
	    ((header >> 16) & 0x10) == 0 ||
	    !readConfigByte(provider, 0x34, &capability)) {
		IOLog("PearVirtIO: PCI capability list is unavailable\n");
		return false;
	}

	uint8_t mask = 0;
	bool visited[256] = {};
	uint32_t notifyCount = 0;
	for (uint32_t walk = 0; capability != 0 && walk < 48; ++walk) {
		if (capability < 0x40 || capability > 0xFC ||
		    (capability & 3) != 0 || visited[capability]) {
			IOLog("PearVirtIO: malformed or cyclic capability chain\n");
			return false;
		}
		visited[capability] = true;
		uint8_t head[4];
		for (uint8_t index = 0; index < 4; ++index) {
			if (!readConfigByte(provider, (uint8_t)(capability + index),
			    &head[index])) {
				return false;
			}
		}
		const uint8_t next = head[1];
		if (head[0] == 0x09) {
			const uint8_t length = head[2];
			const uint8_t type = head[3];
			if (length < 16 || (uint16_t)capability + length > 0x100) {
				IOLog("PearVirtIO: invalid vendor capability length\n");
				return false;
			}
			if (type == 5) {
				/* Shared-memory config access is not needed yet. */
				capability = next;
				continue;
			}
			uint8_t bar = 0;
			uint32_t offset = 0;
			uint32_t windowLength = 0;
			if (!readConfigByte(provider, (uint8_t)(capability + 4), &bar) ||
			    !readConfigDword(provider, (uint8_t)(capability + 8), &offset) ||
			    !readConfigDword(provider, (uint8_t)(capability + 12),
			    &windowLength)) {
				return false;
			}
			if (type < 1 || type > 5 || bar >= 6 || windowLength == 0) {
				IOLog("PearVirtIO: invalid capability type %u BAR%u\n",
				    (unsigned)type, (unsigned)bar);
				return false;
			}
			OSNumber *barSize = OSDynamicCast(OSNumber,
			    provider->getProperty(kBarSizeKeys[bar]));
			if (!barSize ||
			    (uint64_t)offset + windowLength > barSize->unsigned64BitValue()) {
				IOLog("PearVirtIO: capability extends beyond BAR%u\n",
				    (unsigned)bar);
				return false;
			}
			if (!mapBar(provider, bar)) {
				return false;
			}
			uint8_t *base = (uint8_t *)fBarMaps[bar]->getVirtualAddress();

			if (type == 1) {
				fCommon = base + offset;
				fCommonLength = windowLength;
			} else if (type == 2) {
				uint32_t multiplier = 0;
				if (length < 20 ||
				    !readConfigDword(provider, (uint8_t)(capability + 16),
				    &multiplier) || multiplier == 0) {
					IOLog("PearVirtIO: invalid notify capability\n");
					return false;
				}
				fNotify = base + offset;
				fNotifyBar = bar;
				fNotifyLength = windowLength;
				fNotifyMultiplier = multiplier;
				++notifyCount;
			} else if (type == 3) {
				if (fIsrBar != 0xff) return false;
				fIsrBar = bar;
				fIsrOffset = offset;
			} else if (type == 4) {
				fDeviceConfig = base + offset;
				fDeviceConfigLength = windowLength;
			}
			mask |= (uint8_t)(1U << (type - 1));
		}
		capability = next;
	}

	if (capability != 0 || (mask & 0x0F) != 0x0F || notifyCount == 0 ||
	    !fCommon || !fNotify || fCommonLength < kCommonQueueMinimum ||
	    fDeviceConfigLength == 0) {
		IOLog("PearVirtIO: required modern capabilities are incomplete\n");
		return false;
	}
	return true;
}

void
Transport::release()
{
	for (uint32_t index = 0; index < fPageCount; ++index) {
		if (fPages[index].command) {
			(void)fPages[index].command->clearMemoryDescriptor(true);
			fPages[index].command->release();
		}
		if (fPages[index].memory) {
			fPages[index].memory->release();
		}
		fPages[index] = {};
	}
	fPageCount = 0;
	for (unsigned int index = 0; index < 6; ++index) {
		if (fBarMaps[index]) {
			fBarMaps[index]->release();
			fBarMaps[index] = NULL;
		}
	}
	fMappedBars = 0;
	fCommon = NULL;
	fNotify = NULL;
	fDeviceConfig = NULL;
	fIsrBar = 0xff;
	fIsrOffset = 0;
}

bool
Transport::allocatePage(DmaPage *page)
{
	constexpr UInt32 kPageSize = 4096;
	if (!page || fPageCount >= sizeof(fPages) / sizeof(fPages[0])) {
		return false;
	}
	page->memory = IOBufferMemoryDescriptor::inTaskWithOptions(kernel_task,
	    kIODirectionInOut, kPageSize, kPageSize);
	page->command = IODMACommand::withSpecification(
	    kIODMACommandOutputHost64, 64, kPageSize,
	    IODMACommand::kMapped, kPageSize, kPageSize);
	if (!page->memory || !page->command ||
	    page->command->setMemoryDescriptor(page->memory, true) != kIOReturnSuccess) {
		IOLog("PearVirtIO: DMA page allocation/prepare failed\n");
		return false;
	}
	IODMACommand::Segment64 segment = {};
	UInt32 count = 1;
	UInt64 offset = 0;
	if (page->command->gen64IOVMSegments(&offset, &segment, &count) !=
	    kIOReturnSuccess || count != 1 || segment.fLength != kPageSize) {
		IOLog("PearVirtIO: DMA page is not one contiguous segment\n");
		return false;
	}
	page->bytes = (uint8_t *)page->memory->getBytesNoCopy();
	if (!page->bytes) {
		IOLog("PearVirtIO: DMA page has no kernel mapping\n");
		return false;
	}
	memset(page->bytes, 0, kPageSize);
	page->iova = segment.fIOVMAddr;
	fPages[fPageCount++] = *page;
	return true;
}

bool
Transport::allocateBuffer(uint32_t length, DmaBuffer *buffer,
    IOOptionBits memoryOptions)
{
	if (!buffer || length == 0) {
		return false;
	}
	/*
	 * Clear only the scalar fields. `DmaBuffer` embeds the (large) segment
	 * array, so `*buffer = DmaBuffer()` would put a multi-KiB temporary on the
	 * 16 KiB kernel stack and fault; segmentCount is the only live state.
	 */
	buffer->memory = NULL;
	buffer->command = NULL;
	buffer->bytes = NULL;
	buffer->length = 0;
	buffer->segmentCount = 0;
	buffer->memory = IOBufferMemoryDescriptor::inTaskWithOptions(kernel_task,
	    kIODirectionInOut | memoryOptions, length, 4096);
	buffer->command = IODMACommand::withSpecification(
	    kIODMACommandOutputHost64, 64, 0,
	    IODMACommand::kMapped, 0, 1);
	if (!buffer->memory || !buffer->command ||
	    buffer->command->setMemoryDescriptor(buffer->memory, true) !=
	    kIOReturnSuccess) {
		IOLog("PearVirtIO: DMA buffer allocation/prepare failed\n");
		return false;
	}
	buffer->bytes = (uint8_t *)buffer->memory->getBytesNoCopy();
	if (!buffer->bytes) {
		IOLog("PearVirtIO: DMA buffer has no kernel mapping\n");
		return false;
	}
	memset(buffer->bytes, 0, length);
	buffer->length = length;
	buffer->segmentCount = 0;

	UInt64 offset = 0;
	while (offset < length) {
		IODMACommand::Segment64 segment = {};
		UInt32 count = 1;
		const IOReturn result = buffer->command->gen64IOVMSegments(
		    &offset, &segment, &count);
		if (result != kIOReturnSuccess || count != 1 ||
		    segment.fLength == 0 ||
		    buffer->segmentCount == sizeof(buffer->segments) /
		    sizeof(buffer->segments[0])) {
			IOLog("PearVirtIO: DMA buffer segment walk failed\n");
			return false;
		}
		buffer->segments[buffer->segmentCount].iova = segment.fIOVMAddr;
		buffer->segments[buffer->segmentCount].length =
		    (uint32_t)segment.fLength;
		++buffer->segmentCount;
	}
	return true;
}

void
Transport::releaseBuffer(DmaBuffer *buffer)
{
	if (!buffer) {
		return;
	}
	if (buffer->command) {
		(void)buffer->command->clearMemoryDescriptor(true);
		buffer->command->release();
	}
	if (buffer->memory) {
		buffer->memory->release();
	}
	buffer->memory = NULL;
	buffer->command = NULL;
	buffer->bytes = NULL;
	buffer->length = 0;
	buffer->segmentCount = 0;
}

bool
Transport::allocateQueue(uint16_t index, SplitQueue *queue, uint16_t size)
{
	constexpr uint32_t kPageSize = 4096;
	if (!queue || index >= 16 || size == 0 || size > 128 ||
	    !allocatePage(&queue->ring)) {
		return false;
	}
	queue->size = size;
	queue->availableOffset = (uint32_t)size * sizeof(VirtQueueDescriptor);
	/* available ring: u16 flags + u16 idx + size * u16 ring, then align. */
	queue->usedOffset =
	    (queue->availableOffset + 6 + (uint32_t)size * 2 + 3) & ~3U;
	if (queue->usedOffset + 6 + (uint32_t)size * 8 > kPageSize) {
		return false;
	}
	(void)index;
	return true;
}

bool
Transport::configureQueue(uint16_t index, SplitQueue *queue, IOService *interruptProvider)
{
	if (!fCommon || !queue || index >= 16) {
		return false;
	}
	write16(fCommon, kCommonQueueSelect, index);
	if (read16(fCommon, kCommonQueueSize) < queue->size ||
	    read16(fCommon, kCommonQueueEnable) != 0) {
		IOLog("PearVirtIO: queue %u unavailable or already enabled\n",
		    (unsigned)index);
		return false;
	}
	queue->notifyOffset = read16(fCommon, kCommonQueueNotifyOffset);
	if ((uint64_t)queue->notifyOffset * fNotifyMultiplier + sizeof(uint16_t) >
	    fNotifyLength) {
		IOLog("PearVirtIO: queue %u notify offset is outside its window\n",
		    (unsigned)index);
		return false;
	}
	// Bind entry zero before enabling a serialized queue. A device without
	// MSI-X retains its polling path, but a failed route must not go unnoticed.
	if (interruptProvider && interruptProvider->getProperty("pci-msix-capability-offset")) {
		// RX and TX may share the same vector and a single queue consumer.
		const IOReturn routeResult =
		    fInterruptProvider && fInterruptProvider != interruptProvider ?
		    kIOReturnBusy : (!fInterruptProvider ? interruptProvider->callPlatformFunction(
		    "PearPCISetMSIX", false, this, NULL, NULL, NULL) : kIOReturnSuccess);
		if (routeResult != kIOReturnSuccess) {
			IOLog("PearVirtIO: could not route MSI-X (status 0x%x)\n",
			    (unsigned)routeResult);
			return false;
		}
		fInterruptProvider = interruptProvider;
		write16(fCommon, kCommonQueueMsixVector, 0);
		if (read16(fCommon, kCommonQueueMsixVector) != 0) {
			IOLog("PearVirtIO: queue rejected MSI-X entry zero\n");
			return false;
		}
	} else if (interruptProvider && interruptProvider->getProperty("pci-intx-gsi")) {
		IOReturn routeResult = kIOReturnSuccess;
		if (fInterruptProvider && fInterruptProvider != interruptProvider) {
			routeResult = kIOReturnBusy;
		} else if (!fInterruptProvider) {
			OSNumber *memoryIndex = fIsrBar < 6 ? OSDynamicCast(OSNumber,
			    interruptProvider->getProperty(kBarMemoryIndexKeys[fIsrBar])) : NULL;
			routeResult = memoryIndex ? interruptProvider->callPlatformFunction(
			    "PearPCISetINTx", false, this,
			    (void *)(uintptr_t)memoryIndex->unsigned32BitValue(),
			    (void *)(uintptr_t)fIsrOffset, NULL) : kIOReturnBadArgument;
		}
		if (routeResult != kIOReturnSuccess) {
			IOLog("PearVirtIO: could not route INTx (status 0x%x)\n",
			    (unsigned)routeResult);
			return false;
		}
		if (!fInterruptProvider) {
			fInterruptProvider = interruptProvider;
			fIntx = true;
		}
	}
	write16(fCommon, kCommonQueueSize, queue->size);
	write64(fCommon, kCommonQueueDesc, queue->ring.iova);
	write64(fCommon, kCommonQueueDriver, queue->ring.iova + queue->availableOffset);
	write64(fCommon, kCommonQueueDevice, queue->ring.iova + queue->usedOffset);
	write16(fCommon, kCommonQueueEnable, 1);
	if (read16(fCommon, kCommonQueueEnable) != 1) {
		IOLog("PearVirtIO: device did not enable queue %u\n", (unsigned)index);
		return false;
	}
	IOLog("PearVirtIO: queue %u enabled size=%u desc=0x%llx avail=0x%llx used=0x%llx\n",
	    (unsigned)index, (unsigned)queue->size,
	    (unsigned long long)queue->ring.iova,
	    (unsigned long long)(queue->ring.iova + queue->availableOffset),
	    (unsigned long long)(queue->ring.iova + queue->usedOffset));
	return true;
}

void
Transport::notifyQueue(uint16_t index, SplitQueue *queue)
{
	if (!fNotify || !queue || fNotifyBar >= 6) {
		return;
	}
	volatile uint8_t *notify =
	    fNotify + (uint64_t)queue->notifyOffset * fNotifyMultiplier;
	*(volatile uint16_t *)notify = index;
	__asm__ volatile("" ::: "memory");
}

void
Transport::synchronize(bool toDevice)
{
	const IOOptionBits options = toDevice ? kIODirectionOut : kIODirectionIn;
	for (uint32_t index = 0; index < fPageCount; ++index) {
		if (fPages[index].command) {
			(void)fPages[index].command->synchronize(options);
		}
	}
}

bool
Transport::waitForInterrupt()
{
	return fInterruptProvider && fInterruptProvider->callPlatformFunction(
	    fIntx ? "PearPCIWaitINTx" : "PearPCIWaitMSIX", false, NULL, NULL, NULL, NULL) == kIOReturnSuccess;
}

bool
Transport::reset()
{
	if (!fCommon) {
		return true;
	}
	/* Modern PCI resets queues through the Device Status register. */
	fCommon[kCommonDeviceStatus] = 0;
	if (fInterruptProvider) {
		IOReturn result = fInterruptProvider->callPlatformFunction(
		    fIntx ? "PearPCISetINTx" : "PearPCISetMSIX", false,
		    NULL, NULL, NULL, NULL);
		if (result != kIOReturnSuccess) return false;
		fInterruptProvider = NULL;
		fIntx = false;
	}
	for (unsigned int attempt = 0; attempt < 1000; ++attempt) {
		if (fCommon[kCommonDeviceStatus] == 0) {
			return true;
		}
		IOSleep(1);
	}
	IOLog("PearVirtIO: device did not acknowledge reset\n");
	return false;
}

bool
Transport::negotiate(uint64_t offered, uint64_t required, uint64_t *accepted)
{
	if (!fCommon || !accepted || (offered & required) != required) {
		IOLog("PearVirtIO: device is missing a required feature\n");
		return false;
	}
	uint32_t low = 0;
	uint32_t high = 0;
	write32(fCommon, kCommonDeviceFeatureSelect, 0);
	low = read32(fCommon, kCommonDeviceFeature);
	write32(fCommon, kCommonDeviceFeatureSelect, 1);
	high = read32(fCommon, kCommonDeviceFeature);
	const uint64_t deviceFeatures = ((uint64_t)high << 32) | low;
	const uint64_t selected = deviceFeatures & (required | offered);
	if ((selected & required) != required) {
		IOLog("PearVirtIO: device does not offer the required features\n");
		return false;
	}
	write32(fCommon, kCommonDriverFeatureSelect, 0);
	write32(fCommon, kCommonDriverFeature, (uint32_t)selected);
	write32(fCommon, kCommonDriverFeatureSelect, 1);
	write32(fCommon, kCommonDriverFeature, (uint32_t)(selected >> 32));
	*accepted = selected;
	return true;
}

bool
Transport::featuresOk()
{
	if (!fCommon) {
		return false;
	}
	const uint8_t status =
	    (uint8_t)(fCommon[kCommonDeviceStatus] | kStatusFeaturesOk);
	fCommon[kCommonDeviceStatus] = status;
	__asm__ volatile("" ::: "memory");
	if ((fCommon[kCommonDeviceStatus] & kStatusFeaturesOk) == 0) {
		IOLog("PearVirtIO: device rejected negotiated features\n");
		reset();
		return false;
	}
	return true;
}

bool
Transport::driverOk()
{
	if (!fCommon) {
		return false;
	}
	fCommon[kCommonDeviceStatus] =
	    (uint8_t)(fCommon[kCommonDeviceStatus] | kStatusDriverOk);
	__asm__ volatile("" ::: "memory");
	return (fCommon[kCommonDeviceStatus] & kStatusDriverOk) != 0 ||
	    fail("device rejected DRIVER_OK");
}

bool
Transport::readDeviceConfig(uint8_t offset, uint8_t *dest, uint32_t length)
{
	if (!fDeviceConfig || !dest || (uint32_t)offset + length > fDeviceConfigLength) {
		return false;
	}
	for (unsigned int attempt = 0; attempt < 3; ++attempt) {
		/* The generation byte lives in the common window, not device config. */
		const uint8_t generation = fCommon[kCommonConfigGeneration];
		__asm__ volatile("" ::: "memory");
		for (uint32_t index = 0; index < length; ++index) {
			dest[index] = fDeviceConfig[offset + index];
		}
		__asm__ volatile("" ::: "memory");
		if (generation == fCommon[kCommonConfigGeneration]) {
			return true;
		}
	}
	return false;
}

bool
Transport::fail(const char *message)
{
	IOLog("PearVirtIO: %s\n", message ? message : "fatal transport error");
	reset();
	return false;
}

} /* namespace pearvirtio */
