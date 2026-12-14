/* SPDX-License-Identifier: MIT
 *
 * Modern VirtIO PCI network transport with split-ring packet I/O.
 *
 * PCI bus mastering is enabled only after both DMA-backed queues are configured.
 */
#include <mach/kmod.h>
#include <libkern/libkern.h>
#include <IOKit/IODMACommand.h>
#include <IOKit/IOBufferMemoryDescriptor.h>
#include <IOKit/IODeviceMemory.h>
#include <IOKit/IOLib.h>
#include <IOKit/IOService.h>
#include <IOKit/IOMemoryDescriptor.h>
#include <libkern/c++/OSNumber.h>
#include <kern/task.h>
#include <stdint.h>

#define super IOService

/*
 * Every buffer that goes through a virtqueue starts with a virtio_net_hdr.
 * With VIRTIO_F_VERSION_1 (and no MRG_RXBUF/legacy layout) the header is
 * 12 bytes, not the 10-byte legacy size; using 10 shifted the Ethernet frame
 * and made QEMU parse a bogus destination MAC.
 */
static constexpr uint32_t kVirtioNetHeaderSize = 12;

struct VirtIOPciCapability {
	uint8_t type;
	uint8_t bar;
	uint32_t offset;
	uint32_t length;
	uint32_t notifyMultiplier;
};

struct VirtQueueDescriptor {
	uint64_t address;
	uint32_t length;
	uint16_t flags;
	uint16_t next;
};

struct VirtQueueUsedElement {
	uint32_t id;
	uint32_t length;
};

struct VirtioDmaPage {
	IOBufferMemoryDescriptor *memory;
	IODMACommand *command;
	uint8_t *virtualAddress;
	uint64_t iova;
};

struct VirtQueueDma {
	VirtioDmaPage ring;
	uint16_t queueSize;
	uint16_t notifyOffset;
	uint32_t availableOffset;
	uint32_t usedOffset;
};

class PearVirtIONet : public IOService {
	OSDeclareDefaultStructors(PearVirtIONet);

	IOMemoryMap *fBarMappings[6];
	uint8_t fMappedBarMask;
	uint8_t fCapabilityMask;
	uint8_t fNotifyCapabilityCount;
	uint8_t fCommonBar;
	uint32_t fCommonOffset;
	uint32_t fCommonLength;
	uint8_t fDeviceBar;
	uint32_t fDeviceOffset;
	uint32_t fDeviceLength;
	uint8_t fNotifyBar;
	uint32_t fNotifyOffset;
	uint32_t fNotifyLength;
	uint32_t fNotifyMultiplier;
	VirtQueueDma fQueues[2];
	VirtioDmaPage fRxPages[8];
	VirtioDmaPage fTxPage;

	bool allocateDmaPage(VirtioDmaPage *page);
	bool allocateQueue(uint16_t index, uint16_t queueSize);
	void synchronizeDma(bool toDevice);
	bool configureQueue(volatile uint8_t *common, uint16_t index);
	void notifyQueue(uint16_t index);
	bool sendDhcpDiscover(uint8_t mac[6]);
	bool receiveDhcpOffer(void);

public:
	virtual bool init(OSDictionary *dictionary = NULL) override;
	virtual bool start(IOService *provider) override;
	virtual void stop(IOService *provider) override;
	virtual void free(void) override;
};

OSDefineMetaClassAndStructors(PearVirtIONet, IOService);

static const char *const kBarSizeKeys[6] = {
	"bar0-size", "bar1-size", "bar2-size",
	"bar3-size", "bar4-size", "bar5-size"
};
static const char *const kBarMemoryIndexKeys[6] = {
	"bar0-memory-index", "bar1-memory-index", "bar2-memory-index",
	"bar3-memory-index", "bar4-memory-index", "bar5-memory-index"
};

static bool
read_config_byte(IOService *provider, uint8_t offset, uint8_t *value)
{
	uint32_t dword = 0;
	if (!value || provider->callPlatformFunction(
	    "PearPCIReadConfigDword", false, (void *)(uintptr_t)(offset & ~3U),
	    &dword, NULL, NULL) != kIOReturnSuccess) {
		return false;
	}
	*value = (uint8_t)(dword >> ((offset & 3U) * 8));
	return true;
}

static bool
read_config_dword(IOService *provider, uint8_t offset, uint32_t *value)
{
	return value && (offset & 3U) == 0 &&
	    provider->callPlatformFunction("PearPCIReadConfigDword", false,
	        (void *)(uintptr_t)offset, value, NULL, NULL) == kIOReturnSuccess;
}

bool
PearVirtIONet::init(OSDictionary *dictionary)
{
	if (!super::init(dictionary)) {
		return false;
	}
	for (unsigned int index = 0; index < 6; ++index) {
		fBarMappings[index] = NULL;
	}
	fMappedBarMask = 0;
	fCapabilityMask = 0;
	fNotifyCapabilityCount = 0;
	fCommonBar = 0xFF;
	fCommonOffset = 0;
	fCommonLength = 0;
	fDeviceBar = 0xFF;
	fDeviceOffset = 0;
	fDeviceLength = 0;
	fNotifyBar = 0xFF;
	fNotifyOffset = 0;
	fNotifyLength = 0;
	fNotifyMultiplier = 0;
	for (unsigned int index = 0; index < 2; ++index) {
		fQueues[index] = {};
	}
	for (unsigned int index = 0; index < 8; ++index) {
		fRxPages[index] = {};
	}
	fTxPage = {};
	return true;
}

bool
PearVirtIONet::allocateDmaPage(VirtioDmaPage *page)
{
	constexpr UInt32 kDmaPageSize = 4096;
	if (!page) {
		return false;
	}
	page->memory = IOBufferMemoryDescriptor::inTaskWithOptions(kernel_task,
	    kIODirectionInOut, kDmaPageSize, kDmaPageSize);
	page->command = IODMACommand::withSpecification(
	    kIODMACommandOutputHost64, 64, kDmaPageSize,
	    IODMACommand::kMapped, kDmaPageSize, kDmaPageSize);
	if (!page->memory || !page->command ||
	    page->command->setMemoryDescriptor(page->memory, true) !=
	        kIOReturnSuccess) {
		IOLog("PearVirtIO: DMA page allocation/prepare failed\n");
		return false;
	}

	IODMACommand::Segment64 segment = {};
	UInt32 segmentCount = 1;
	UInt64 dmaOffset = 0;
	if (page->command->gen64IOVMSegments(&dmaOffset, &segment,
	    &segmentCount) != kIOReturnSuccess || segmentCount != 1 ||
	    segment.fLength != kDmaPageSize) {
		IOLog("PearVirtIO: DMA page did not map as one segment\n");
		return false;
	}
	page->virtualAddress = (uint8_t *)page->memory->getBytesNoCopy();
	if (!page->virtualAddress) {
		IOLog("PearVirtIO: DMA page has no kernel virtual mapping\n");
		return false;
	}
	memset(page->virtualAddress, 0, kDmaPageSize);
	page->iova = segment.fIOVMAddr;
	return true;
}

bool
PearVirtIONet::allocateQueue(uint16_t index, uint16_t queueSize)
{
	if (index >= 2 || queueSize == 0 || queueSize > 8) {
		return false;
	}
	VirtQueueDma *queue = &fQueues[index];
	if (!allocateDmaPage(&queue->ring)) {
		return false;
	}
	queue->queueSize = queueSize;
	queue->availableOffset =
	    queueSize * sizeof(VirtQueueDescriptor);
	const uint32_t availableBytes = 6 + (uint32_t)queueSize * 2;
	queue->usedOffset =
	    (queue->availableOffset + availableBytes + 3) & ~3U;
	if (queue->usedOffset + 6 + (uint32_t)queueSize * 8 > 4096) {
		return false;
	}
	if (index == 0) {
		for (uint16_t buffer = 0; buffer < queueSize; ++buffer) {
			if (!allocateDmaPage(&fRxPages[buffer])) {
				return false;
			}
		}
	} else if (!allocateDmaPage(&fTxPage)) {
		return false;
	}
	return true;
}

bool
PearVirtIONet::configureQueue(volatile uint8_t *common, uint16_t index)
{
	if (!common || index >= 2) {
		return false;
	}
	VirtQueueDma *queue = &fQueues[index];
	uint8_t *ring = queue->ring.virtualAddress;
	const uint16_t queueSize = queue->queueSize;

	*(volatile uint16_t *)(common + 0x16) = index;
	__asm__ volatile("" ::: "memory");
	if (*(volatile uint16_t *)(common + 0x18) < queueSize ||
	    *(volatile uint16_t *)(common + 0x1C) != 0) {
		IOLog("PearVirtIO: queue %u unavailable or already enabled\n", index);
		return false;
	}
	queue->notifyOffset = *(volatile uint16_t *)(common + 0x1E);
	const uint64_t notifyByteOffset =
	    (uint64_t)queue->notifyOffset * fNotifyMultiplier;
	if (notifyByteOffset + sizeof(uint16_t) > fNotifyLength ||
	    fNotifyBar >= 6 || !fBarMappings[fNotifyBar]) {
		IOLog("PearVirtIO: queue %u notify offset is outside its BAR window\n",
		    index);
		return false;
	}

	if (index == 0) {
		/* Device-writable receive buffers are published before queue enable. */
		VirtQueueDescriptor *descriptors =
		    (VirtQueueDescriptor *)ring;
		volatile uint16_t *available =
		    (volatile uint16_t *)(ring + queue->availableOffset);
		uint16_t *availableRing =
		    (uint16_t *)(ring + queue->availableOffset + 4);
		for (uint16_t descriptor = 0; descriptor < queueSize; ++descriptor) {
			descriptors[descriptor].address = fRxPages[descriptor].iova;
			descriptors[descriptor].length = 4096;
			descriptors[descriptor].flags = 2; // VRING_DESC_F_WRITE
			descriptors[descriptor].next = 0;
			availableRing[descriptor] = descriptor;
		}
		__asm__ volatile("" ::: "memory");
		available[1] = queueSize;
		/* Publish descriptor contents before the device can observe them. */
		synchronizeDma(true);
	}

	*(volatile uint16_t *)(common + 0x18) = queueSize;
	*(volatile uint64_t *)(common + 0x20) = queue->ring.iova;
	*(volatile uint64_t *)(common + 0x28) =
	    queue->ring.iova + queue->availableOffset;
	*(volatile uint64_t *)(common + 0x30) =
	    queue->ring.iova + queue->usedOffset;
	__asm__ volatile("" ::: "memory");
	*(volatile uint16_t *)(common + 0x1C) = 1;
	__asm__ volatile("" ::: "memory");
	if (*(volatile uint16_t *)(common + 0x1C) != 1) {
		IOLog("PearVirtIO: device did not enable queue %u\n", index);
		return false;
	}
	IOLog("PearVirtIO: queue %u enabled size=%u desc=0x%llx avail=0x%llx used=0x%llx\n",
	    index, queueSize, (unsigned long long)queue->ring.iova,
	    (unsigned long long)(queue->ring.iova + queue->availableOffset),
	    (unsigned long long)(queue->ring.iova + queue->usedOffset));
	return true;
}

void
PearVirtIONet::synchronizeDma(bool toDevice)
{
	/*
	 * Keep cache maintenance explicit instead of assuming x86 coherence: the
	 * queue pages are ordinary kernel memory behind IODMACommand, so a mapper
	 * or non-coherent platform needs the same contract.
	 */
	const IOOptionBits options = toDevice ? kIODirectionOut : kIODirectionIn;
	for (unsigned int index = 0; index < 2; ++index) {
		if (fQueues[index].ring.command) {
			(void)fQueues[index].ring.command->synchronize(options);
		}
	}
	for (unsigned int index = 0; index < 8; ++index) {
		if (fRxPages[index].command) {
			(void)fRxPages[index].command->synchronize(options);
		}
	}
	if (fTxPage.command) {
		(void)fTxPage.command->synchronize(options);
	}
}

void
PearVirtIONet::notifyQueue(uint16_t index)
{
	const uint64_t notifyByteOffset =
	    (uint64_t)fQueues[index].notifyOffset * fNotifyMultiplier;
	volatile uint8_t *notify =
	    (volatile uint8_t *)fBarMappings[fNotifyBar]->getVirtualAddress() +
	    fNotifyOffset + notifyByteOffset;
	__asm__ volatile("" ::: "memory");
	*(volatile uint16_t *)notify = index;
}

bool
PearVirtIONet::sendDhcpDiscover(uint8_t mac[6])
{
	VirtQueueDma *queue = &fQueues[1];
	VirtQueueDescriptor *descriptors =
	    (VirtQueueDescriptor *)queue->ring.virtualAddress;
	uint8_t *packet = fTxPage.virtualAddress;
	const uint32_t frameLength = 14 + 20 + 8 + 300;
	// Modern virtio-net uses a 12-byte virtio_net_hdr: flags, gso_type,
	// header length fields, gso_size, csum_start and csum_offset.
	memset(packet, 0, kVirtioNetHeaderSize + frameLength);
	uint8_t *frame = (uint8_t *)packet + kVirtioNetHeaderSize;
	memset(frame, 0xFF, 6);
	memcpy(frame + 6, mac, 6);
	frame[12] = 0x08; frame[13] = 0x00;
	uint8_t *ip = frame + 14;
	ip[0] = 0x45;
	ip[2] = 0x01; ip[3] = 0x48; // 20-byte IP + UDP + 300-byte BOOTP
	ip[4] = 0x50; ip[5] = 0x52;
	ip[6] = 0x40; ip[8] = 64; ip[9] = 17;
	memset(ip + 16, 0xFF, 4);
	uint32_t checksum = 0;
	for (unsigned int word = 0; word < 10; ++word) {
		checksum += ((uint16_t)ip[word * 2] << 8) | ip[word * 2 + 1];
	}
	while (checksum >> 16) {
		checksum = (checksum & 0xFFFF) + (checksum >> 16);
	}
	checksum = (~checksum) & 0xFFFF;
	ip[10] = (uint8_t)(checksum >> 8);
	ip[11] = (uint8_t)checksum;

	uint8_t *udp = ip + 20;
	udp[0] = 0; udp[1] = 68;
	udp[2] = 0; udp[3] = 67;
	udp[4] = 1; udp[5] = 0x34; // 308 bytes
	uint8_t *bootp = udp + 8;
	bootp[0] = 1; bootp[1] = 1; bootp[2] = 6;
	bootp[4] = 0x50; bootp[5] = 0x45; bootp[6] = 0x41; bootp[7] = 0x52;
	bootp[10] = 0x80; // broadcast reply
	memcpy(bootp + 28, mac, 6);
	bootp[236] = 0x63; bootp[237] = 0x82;
	bootp[238] = 0x53; bootp[239] = 0x63;
	bootp[240] = 53; bootp[241] = 1; bootp[242] = 1; // DHCPDISCOVER
	bootp[243] = 55; bootp[244] = 4;
	bootp[245] = 1; bootp[246] = 3; bootp[247] = 6; bootp[248] = 15;
	bootp[249] = 61; bootp[250] = 7; bootp[251] = 1;
	memcpy(bootp + 252, mac, 6);
	bootp[258] = 255;

	descriptors[0].address = fTxPage.iova;
	descriptors[0].length = kVirtioNetHeaderSize + frameLength;
	descriptors[0].flags = 0;
	descriptors[0].next = 0;
	uint16_t *availableRing =
	    (uint16_t *)(queue->ring.virtualAddress +
	        queue->availableOffset + 4);
	volatile uint16_t *availableIndex =
	    (volatile uint16_t *)(queue->ring.virtualAddress +
	        queue->availableOffset + 2);
	availableRing[0] = 0;
	__asm__ volatile("" ::: "memory");
	*availableIndex = 1;
	synchronizeDma(true);
	notifyQueue(1);

	volatile uint16_t *usedIndex =
	    (volatile uint16_t *)(queue->ring.virtualAddress +
	        queue->usedOffset + 2);
	for (unsigned int attempt = 0; attempt < 2000; ++attempt) {
		__asm__ volatile("" ::: "memory");
		if (*usedIndex != 0) {
			IOLog("PearVirtIO: transmitted DHCPDISCOVER (%u bytes)\n",
			    kVirtioNetHeaderSize + frameLength);
			return true;
		}
		synchronizeDma(false);
		IOSleep(1);
	}
	IOLog("PearVirtIO: transmit queue did not complete DHCPDISCOVER\n");
	return false;
}

bool
PearVirtIONet::receiveDhcpOffer(void)
{
	VirtQueueDma *queue = &fQueues[0];
	volatile uint16_t *usedIndex =
	    (volatile uint16_t *)(queue->ring.virtualAddress +
	        queue->usedOffset + 2);
	uint16_t consumed = 0;
	for (unsigned int attempt = 0; attempt < 2000; ++attempt) {
		__asm__ volatile("" ::: "memory");
		synchronizeDma(false);
		const uint16_t available = *usedIndex;
		while (consumed != available) {
			VirtQueueUsedElement *used =
			    (VirtQueueUsedElement *)(queue->ring.virtualAddress +
			        queue->usedOffset + 4);
			VirtQueueUsedElement element = used[consumed % queue->queueSize];
			++consumed;
			IOLog("PearVirtIO: RX used descriptor=%u length=%u\n",
			    element.id, element.length);
			if (element.id >= queue->queueSize ||
			    element.length < kVirtioNetHeaderSize + 14 + 20 + 8 + 240) {
				IOLog("PearVirtIO: receive queue returned an invalid buffer\n");
				continue;
			}
			const uint8_t *frame =
			    fRxPages[element.id].virtualAddress + kVirtioNetHeaderSize;
			if (frame[12] != 0x08 || frame[13] != 0x00 ||
			    (frame[14] >> 4) != 4 || frame[23] != 17 ||
			    frame[34] != 0 || frame[35] != 67 ||
			    frame[36] != 0 || frame[37] != 68) {
				continue;
			}
			const uint8_t *bootp = frame + 42;
			if (bootp[236] != 0x63 || bootp[237] != 0x82 ||
			    bootp[238] != 0x53 || bootp[239] != 0x63) {
				continue;
			}
			for (uint32_t option = 240; option < 300;) {
				const uint8_t type = bootp[option++];
				if (type == 0) {
					continue;
				}
				if (type == 255 || option >= 300) {
					break;
				}
				const uint8_t length = bootp[option++];
				if (option + length > 300) {
					break;
				}
				if (type == 53 && length == 1 && bootp[option] == 2) {
					IOLog("PearVirtIO: received DHCPOFFER for %u.%u.%u.%u\n",
					    bootp[16], bootp[17], bootp[18], bootp[19]);
					return true;
				}
				option += length;
			}
		}
		IOSleep(1);
	}
	IOLog("PearVirtIO: receive queue timed out waiting for DHCPOFFER (used=%u)\n",
	    (unsigned)*usedIndex);
	return false;
}

bool
PearVirtIONet::start(IOService *provider)
{
	if (!super::start(provider) || !provider) {
		return false;
	}

	uint32_t status = 0;
	uint8_t capabilityPointer = 0;
	if (!read_config_dword(provider, 0x04, &status) ||
	    ((status >> 16) & 0x10) == 0 ||
	    !read_config_byte(provider, 0x34, &capabilityPointer)) {
		IOLog("PearVirtIO: PCI capability list is unavailable\n");
		return false;
	}

	bool visited[256] = {};
	uint32_t capabilityCount = 0;
	for (uint32_t walk = 0; capabilityPointer != 0 && walk < 48; ++walk) {
		if (capabilityPointer < 0x40 || capabilityPointer > 0xFC ||
		    (capabilityPointer & 3) != 0 || visited[capabilityPointer]) {
			IOLog("PearVirtIO: malformed or cyclic PCI capability chain\n");
			return false;
		}
		visited[capabilityPointer] = true;
		uint8_t header[4];
		for (uint8_t index = 0; index < 4; ++index) {
			if (!read_config_byte(provider, capabilityPointer + index,
			    &header[index])) {
				return false;
			}
		}
		uint8_t next = header[1];
		if (header[0] == 0x09) {
			const uint8_t length = header[2];
			if (length < 16 || capabilityCount == 48 ||
			    (uint16_t)capabilityPointer + length > 0x100) {
				IOLog("PearVirtIO: invalid vendor capability length\n");
				return false;
			}
			VirtIOPciCapability capability = {};
			capability.type = header[3];
			if (capability.type == 5) {
				/* PCI_CFG is a config-space proxy, not a BAR window. */
				if (length < 20) {
					IOLog("PearVirtIO: malformed PCI_CFG capability\n");
					return false;
				}
				++capabilityCount;
				capabilityPointer = next;
				continue;
			}
			if (!read_config_byte(provider, capabilityPointer + 4,
			    &capability.bar) ||
			    !read_config_dword(provider, capabilityPointer + 8,
			    &capability.offset) ||
			    !read_config_dword(provider, capabilityPointer + 12,
			    &capability.length)) {
				return false;
			}
			if (capability.type == 2) {
				if (length < 20 ||
				    !read_config_dword(provider, capabilityPointer + 16,
				    &capability.notifyMultiplier) ||
				    capability.notifyMultiplier == 0) {
					return false;
				}
				++fNotifyCapabilityCount;
				fNotifyBar = capability.bar;
				fNotifyOffset = capability.offset;
				fNotifyLength = capability.length;
				fNotifyMultiplier = capability.notifyMultiplier;
			}
			if (capability.type < 1 || capability.type > 5 ||
			    capability.bar >= 6 || capability.length == 0) {
				IOLog("PearVirtIO: invalid capability at 0x%x type=%u BAR%u length=0x%x\n",
				    capabilityPointer, capability.type, capability.bar,
				    capability.length);
				return false;
			}

			OSNumber *barSize = OSDynamicCast(OSNumber,
			    provider->getProperty(kBarSizeKeys[capability.bar]));
			OSNumber *memoryIndex = OSDynamicCast(OSNumber,
			    provider->getProperty(kBarMemoryIndexKeys[capability.bar]));
			uint64_t capEnd = (uint64_t)capability.offset + capability.length;
			if (!barSize || !memoryIndex || capEnd > barSize->unsigned64BitValue()) {
				IOLog("PearVirtIO: capability extends beyond its validated BAR\n");
				return false;
			}

			const uint8_t bit = (uint8_t)(1U << (capability.type - 1));
			fCapabilityMask |= bit;
			if (capability.type == 1) {
				fCommonBar = capability.bar;
				fCommonOffset = capability.offset;
				fCommonLength = capability.length;
			} else if (capability.type == 4) {
				fDeviceBar = capability.bar;
				fDeviceOffset = capability.offset;
				fDeviceLength = capability.length;
			}
			if ((fMappedBarMask & (1U << capability.bar)) == 0) {
				const uint8_t index = (uint8_t)memoryIndex->unsigned32BitValue();
				if (index >= provider->getDeviceMemoryCount()) {
					IOLog("PearVirtIO: BAR mapping index is invalid\n");
					return false;
				}
				fBarMappings[capability.bar] =
				    provider->mapDeviceMemoryWithIndex(index, kIOMapDefaultCache);
				if (!fBarMappings[capability.bar] ||
				    fBarMappings[capability.bar]->getVirtualAddress() == 0) {
					IOLog("PearVirtIO: could not map a validated capability BAR\n");
					return false;
				}
				fMappedBarMask |= (uint8_t)(1U << capability.bar);
			}
			++capabilityCount;
			IOLog("PearVirtIO: capability type %u BAR%u offset 0x%x length 0x%x\n",
			    capability.type, capability.bar,
			    capability.offset, capability.length);
		}
		capabilityPointer = next;
	}

	if (capabilityPointer != 0 || (fCapabilityMask & 0x0F) != 0x0F ||
	    fNotifyCapabilityCount == 0) {
		IOLog("PearVirtIO: required modern PCI capabilities are incomplete\n");
		return false;
	}
	/*
	 * Virtio PCI common configuration is byte-addressed, little-endian MMIO.
	 * The guest is x86-64 here, but keep accesses volatile and ordered so the
	 * compiler cannot fold device-owned fields into ordinary memory.
	 */
	if (fCommonBar >= 6 || fDeviceBar >= 6 || fCommonLength < 0x38 ||
	    fDeviceLength < 6 || !fBarMappings[fCommonBar] ||
	    !fBarMappings[fDeviceBar]) {
		IOLog("PearVirtIO: common or network config window is too small\n");
		return false;
	}
	volatile uint8_t *common =
	    (volatile uint8_t *)fBarMappings[fCommonBar]->getVirtualAddress() +
	    fCommonOffset;
	volatile uint8_t *network =
	    (volatile uint8_t *)fBarMappings[fDeviceBar]->getVirtualAddress() +
	    fDeviceOffset;
	uint8_t macAddress[6] = {};
	volatile uint8_t *deviceStatus = common + 0x14;
	*deviceStatus = 0;
	__asm__ volatile("" ::: "memory");
	*deviceStatus = 1; // ACKNOWLEDGE
	*deviceStatus = 3; // ACKNOWLEDGE | DRIVER
	*(volatile uint32_t *)(common + 0x00) = 0;
	__asm__ volatile("" ::: "memory");
	const uint32_t deviceFeaturesLow =
	    *(volatile uint32_t *)(common + 0x04);
	*(volatile uint32_t *)(common + 0x00) = 1;
	__asm__ volatile("" ::: "memory");
	const uint32_t deviceFeaturesHigh =
	    *(volatile uint32_t *)(common + 0x04);
	const uint32_t selectedLow = deviceFeaturesLow & (1U << 5); // MAC
	const uint32_t selectedHigh = 1U; // VIRTIO_F_VERSION_1
	if ((deviceFeaturesHigh & selectedHigh) == 0) {
		*deviceStatus = 0;
		IOLog("PearVirtIO: device does not offer VIRTIO_F_VERSION_1\n");
		return false;
	}
	*(volatile uint32_t *)(common + 0x08) = 0;
	*(volatile uint32_t *)(common + 0x0C) = selectedLow;
	*(volatile uint32_t *)(common + 0x08) = 1;
	*(volatile uint32_t *)(common + 0x0C) = selectedHigh;
	__asm__ volatile("" ::: "memory");
	*deviceStatus = 11; // ACKNOWLEDGE | DRIVER | FEATURES_OK
	__asm__ volatile("" ::: "memory");
	if ((*deviceStatus & 8) == 0) {
		*deviceStatus = 0;
		IOLog("PearVirtIO: device rejected negotiated features\n");
		return false;
	}
	const bool hasMac = (selectedLow & (1U << 5)) != 0;
	if (!hasMac) {
		*deviceStatus = 0;
		IOLog("PearVirtIO: network device has no negotiated MAC address\n");
		return false;
	}
	IOLog("PearVirtIO: negotiated VERSION_1%s, status=0x%x\n",
	    hasMac ? " and MAC" : "", *deviceStatus);
	if (hasMac) {
		bool stable = false;
		for (unsigned int attempt = 0; attempt < 3 && !stable; ++attempt) {
			const uint8_t before = common[0x15];
			for (unsigned int index = 0; index < sizeof(macAddress); ++index) {
				macAddress[index] = network[index];
			}
			__asm__ volatile("" ::: "memory");
			stable = before == common[0x15];
		}
		if (!stable) {
			*deviceStatus = 0;
			IOLog("PearVirtIO: network config changed while reading MAC\n");
			return false;
		}
		IOLog("PearVirtIO: MAC %02x:%02x:%02x:%02x:%02x:%02x\n",
		    macAddress[0], macAddress[1], macAddress[2],
		    macAddress[3], macAddress[4], macAddress[5]);
	}
	if (fCommonLength < 0x40 || *(volatile uint16_t *)(common + 0x12) < 2) {
		IOLog("PearVirtIO: common config does not expose two network queues\n");
		return false;
	}
	if (!allocateQueue(0, 8) || !allocateQueue(1, 8)) {
		IOLog("PearVirtIO: split queue DMA allocation failed\n");
		return false;
	}
	if (!configureQueue(common, 0) || !configureQueue(common, 1)) {
		IOLog("PearVirtIO: split queue configuration failed\n");
		return false;
	}
	if (provider->callPlatformFunction("PearPCIUpdateCommand", false,
	    (void *)(uintptr_t)0, (void *)(uintptr_t)0, NULL, NULL) !=
	    kIOReturnSuccess) {
		IOLog("PearVirtIO: PCI command register is not provider-owned\n");
		return false;
	}
	if (provider->callPlatformFunction("PearPCIUpdateCommand", false,
	    (void *)(uintptr_t)8, (void *)(uintptr_t)0, NULL, NULL) !=
	    kIOReturnBadArgument) {
		IOLog("PearVirtIO: PCI provider accepted an unsupported command bit\n");
		return false;
	}
	IOLog("PearVirtIO: PCI command updates are provider-validated\n");
	uint32_t commandAndStatus = 0;
	if (!read_config_dword(provider, 0x04, &commandAndStatus) ||
	    ((commandAndStatus & 0x0004) != 0)) {
		IOLog("PearVirtIO: bus mastering was enabled before queue activation\n");
		return false;
	}
	if (provider->callPlatformFunction("PearPCIUpdateCommand", false,
	    (void *)(uintptr_t)4, (void *)(uintptr_t)0, NULL, NULL) !=
	    kIOReturnSuccess) {
		IOLog("PearVirtIO: could not enable bus mastering after queue setup\n");
		return false;
	}
	if (!read_config_dword(provider, 0x04, &commandAndStatus) ||
	    (commandAndStatus & 4U) == 0) {
		IOLog("PearVirtIO: PCI owner did not enable bus mastering\n");
		return false;
	}
	IOLog("PearVirtIO: PCI bus mastering enabled after queue setup\n");
	*deviceStatus = 15; // ACKNOWLEDGE | DRIVER | FEATURES_OK | DRIVER_OK
	__asm__ volatile("" ::: "memory");
	IOLog("PearVirtIO: DRIVER_OK with both DMA-backed split queues active\n");
	notifyQueue(0);
	if (!sendDhcpDiscover(macAddress) || !receiveDhcpOffer()) {
		IOLog("PearVirtIO: Ethernet DHCP smoke test failed\n");
		(void)provider->callPlatformFunction("PearPCIUpdateCommand", false,
		    (void *)(uintptr_t)0, (void *)(uintptr_t)4, NULL, NULL);
		*deviceStatus = 0;
		return false;
	}
	IOLog("PearVirtIO: mapped %u BAR windows for modern network transport\n",
	    (unsigned)__builtin_popcount((unsigned)fMappedBarMask));
	registerService();
	return true;
}

void
PearVirtIONet::stop(IOService *provider)
{
	if (provider) {
		(void)provider->callPlatformFunction("PearPCIUpdateCommand", false,
		    (void *)(uintptr_t)0, (void *)(uintptr_t)4, NULL, NULL);
	}
	if (fCommonBar < 6 && fBarMappings[fCommonBar]) {
		volatile uint8_t *common =
		    (volatile uint8_t *)fBarMappings[fCommonBar]->getVirtualAddress() +
		    fCommonOffset;
		common[0x14] = 0;
	}
	super::stop(provider);
}

void
PearVirtIONet::free(void)
{
	for (unsigned int index = 0; index < 2; ++index) {
		VirtioDmaPage *ring = &fQueues[index].ring;
		if (ring->command) {
			(void)ring->command->clearMemoryDescriptor(true);
			ring->command->release();
			ring->command = NULL;
		}
		if (ring->memory) {
			ring->memory->release();
			ring->memory = NULL;
		}
	}
	for (unsigned int index = 0; index < 8; ++index) {
		if (fRxPages[index].command) {
			(void)fRxPages[index].command->clearMemoryDescriptor(true);
			fRxPages[index].command->release();
			fRxPages[index].command = NULL;
		}
		if (fRxPages[index].memory) {
			fRxPages[index].memory->release();
			fRxPages[index].memory = NULL;
		}
	}
	if (fTxPage.command) {
		(void)fTxPage.command->clearMemoryDescriptor(true);
		fTxPage.command->release();
		fTxPage.command = NULL;
	}
	if (fTxPage.memory) {
		fTxPage.memory->release();
		fTxPage.memory = NULL;
	}
	for (unsigned int index = 0; index < 6; ++index) {
		if (fBarMappings[index]) {
			fBarMappings[index]->release();
			fBarMappings[index] = NULL;
		}
	}
	super::free();
}

static kern_return_t
pear_virtio_start(kmod_info_t *info, void *data)
{
	printf("PearVirtIO: transport kext loaded (id %u)\n", info->id);
	return KERN_SUCCESS;
}

static kern_return_t
pear_virtio_stop(kmod_info_t *info, void *data)
{
	printf("PearVirtIO: transport kext unloaded (id %u)\n", info->id);
	return KERN_SUCCESS;
}

KMOD_EXPLICIT_DECL(pear_virtio, "0.1.0", pear_virtio_start, pear_virtio_stop);
