/* SPDX-License-Identifier: MIT
 *
 * Modern VirtIO PCI capability discovery and MMIO mapping.
 *
 * This transport layer negotiates modern features and verifies XNU DMA mapping.
 * It does not allocate/activate virtqueues or enable PCI bus mastering yet.
 */
#include <mach/kmod.h>
#include <libkern/libkern.h>
#include <IOKit/IODMACommand.h>
#include <IOKit/IOBufferMemoryDescriptor.h>
#include <IOKit/IODeviceMemory.h>
#include <IOKit/IOService.h>
#include <IOKit/IOMemoryDescriptor.h>
#include <libkern/c++/OSNumber.h>
#include <kern/task.h>
#include <stdint.h>

#define super IOService

struct VirtIOPciCapability {
	uint8_t type;
	uint8_t bar;
	uint32_t offset;
	uint32_t length;
	uint32_t notifyMultiplier;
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
	IOBufferMemoryDescriptor *fDmaBuffer;
	IODMACommand *fDmaCommand;
	uint64_t fDmaAddress;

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
	fDmaBuffer = NULL;
	fDmaCommand = NULL;
	fDmaAddress = 0;
	return true;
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
	IOLog("PearVirtIO: negotiated VERSION_1%s, status=0x%x\n",
	    hasMac ? " and MAC" : "", *deviceStatus);
	if (hasMac) {
		uint8_t mac[6] = {};
		bool stable = false;
		for (unsigned int attempt = 0; attempt < 3 && !stable; ++attempt) {
			const uint8_t before = common[0x15];
			for (unsigned int index = 0; index < sizeof(mac); ++index) {
				mac[index] = network[index];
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
		    mac[0], mac[1], mac[2], mac[3], mac[4], mac[5]);
	}
	/*
	 * Verify that XNU can provide a device-visible DMA segment before any
	 * queue is exposed. Keep this single aligned page mapped as a foundation;
	 * the adapter deliberately leaves PCI bus mastering disabled until queue
	 * memory and descriptor ownership are fully initialized.
	 */
	constexpr UInt32 kDmaProbeSize = 4096;
	fDmaBuffer = IOBufferMemoryDescriptor::inTaskWithOptions(kernel_task,
	    kIODirectionInOut, kDmaProbeSize, kDmaProbeSize);
	fDmaCommand = IODMACommand::withSpecification(
	    kIODMACommandOutputHost64, 64, kDmaProbeSize,
	    IODMACommand::kMapped, kDmaProbeSize, kDmaProbeSize);
	if (!fDmaBuffer || !fDmaCommand ||
	    fDmaCommand->setMemoryDescriptor(fDmaBuffer, true) != kIOReturnSuccess) {
		IOLog("PearVirtIO: XNU DMA mapping is unavailable\n");
		return false;
	}
	IODMACommand::Segment64 dmaSegment = {};
	UInt32 dmaSegmentCount = 1;
	UInt64 dmaOffset = 0;
	if (fDmaCommand->gen64IOVMSegments(&dmaOffset, &dmaSegment,
	    &dmaSegmentCount) != kIOReturnSuccess ||
	    dmaSegmentCount != 1 || dmaSegment.fLength != kDmaProbeSize) {
		IOLog("PearVirtIO: DMA probe did not produce one complete segment\n");
		return false;
	}
	fDmaAddress = dmaSegment.fIOVMAddr;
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
		IOLog("PearVirtIO: bus mastering was enabled before queue setup\n");
		return false;
	}
	IOLog("PearVirtIO: XNU DMA mapped one aligned page at IOVA 0x%llx; bus mastering remains off\n",
	    (unsigned long long)fDmaAddress);
	IOLog("PearVirtIO: mapped %u BAR windows for modern network transport\n",
	    (unsigned)__builtin_popcount((unsigned)fMappedBarMask));
	registerService();
	return true;
}

void
PearVirtIONet::stop(IOService *provider)
{
	super::stop(provider);
}

void
PearVirtIONet::free(void)
{
	if (fDmaCommand) {
		(void)fDmaCommand->clearMemoryDescriptor(true);
		fDmaCommand->release();
		fDmaCommand = NULL;
	}
	if (fDmaBuffer) {
		fDmaBuffer->release();
		fDmaBuffer = NULL;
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
