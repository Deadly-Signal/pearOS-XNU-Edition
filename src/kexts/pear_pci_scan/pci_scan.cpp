/* SPDX-License-Identifier: MIT
 *
 * Early PCI root enumerator for q35 bring-up. It owns configuration access
 * during discovery, sizes firmware-assigned BARs with decode temporarily
 * disabled, restores device state, and publishes validated IOKit device nubs.
 * New hotplug endpoints may use reserved bridge windows after discovery.
 */
// Host integration tests provide the IOKit boundary and memory-backed ECAM.
#ifndef PEAR_PCI_HOST_TEST
#include <mach/kmod.h>
#include <libkern/libkern.h>
#include <IOKit/IODeviceMemory.h>
#include <IOKit/IOPlatformExpert.h>
#include <IOKit/IOLocks.h>
#include <IOKit/IORegistryEntry.h>
#include <IOKit/IOService.h>
#include <IOKit/IOLib.h>
#include <libkern/c++/OSArray.h>
#include <libkern/c++/OSData.h>
#include <libkern/c++/OSNumber.h>
#include <stdint.h>
#endif

#include "ich9_rcba_policy.h"
#include "../../../xnu/iokit/Kernel/PearPciIrqReservation.h"

#ifndef PEAR_PCI_HOST_TEST
extern "C" boolean_t PE_parse_boot_argn(const char *, void *, int);
#endif

#define super IOService

class PearPCIScan : public IOService {
	OSDeclareDefaultStructors(PearPCIScan);

public:
	virtual bool start(IOService *provider) override;
};

class PearPCIDevice : public IOService {
	OSDeclareDefaultStructors(PearPCIDevice);

	uint16_t fSegment;
	uint8_t fBus;
	uint8_t fDevice;
	uint8_t fFunction;
	uint16_t fRequesterAncestors[256];
	uint16_t fSource;
	uint8_t fSourceType;
	bool fRequesterValid;
	uint8_t fMsiCap;
	uint8_t fMsixCap;
	uint8_t fTableIndex;
	uint16_t fVectorCount;
	uint32_t fTableOffset;
	uint32_t fVector;
	uint64_t fSequence;
	IOMemoryMap *fTableMap;
	IOMemoryMap *fIntxMap;
	IOService *fFilterOwner;
	bool fSourceQuiesceAttested;
	IOReturn setINTxFilter(IOService *owner, const void *request, bool enable);
	IOReturn setMSIX(bool enable);
	IOReturn setINTx(bool enable, uintptr_t index, uintptr_t offset);

public:
	virtual bool start(IOService *provider) override;
	virtual IOReturn callPlatformFunction(const char *functionName,
	    bool waitForFunction, void *param1, void *param2,
	    void *param3, void *param4) override;
	void setLocation(uint16_t segment, uint8_t bus, uint8_t device, uint8_t function);
	bool quiesce();
	void setRequester(bool valid, uint16_t source, uint8_t sourceType,
	    const uint16_t *ancestors)
	{
		fRequesterValid = valid;
		fSource = source;
		fSourceType = sourceType;
		memcpy(fRequesterAncestors, ancestors, sizeof(fRequesterAncestors));
	}
	void setMSIResource(uint8_t cap) { fMsiCap = cap; }
	void setMSIXResource(uint8_t cap, uint8_t index, uint32_t offset, uint16_t count)
	{
		fMsixCap = cap;
		fTableIndex = index;
		fTableOffset = offset;
		fVectorCount = count;
	}
};

OSDefineMetaClassAndStructors(PearPCIScan, IOService);
OSDefineMetaClassAndStructors(PearPCIDevice, IOService);

// ECAM is needed by providers after enumeration, not just during scan.
struct EcamWindow {
	uint16_t segment;
	uint8_t startBus;
	uint8_t endBus;
	uint64_t physical;
	uint64_t length;
	IODeviceMemory *descriptor;
	IOMemoryMap *mapping;
};
static EcamWindow gEcamWindows[256];
static unsigned gEcamCount;

static volatile uint8_t *
pci_ecam_address(uint16_t segment, uint8_t bus, uint8_t device,
    uint8_t function, uint8_t offset)
{
	for (unsigned i = 0; i < gEcamCount; ++i) {
		const EcamWindow &w = gEcamWindows[i];
		if (w.segment == segment && bus >= w.startBus && bus <= w.endBus) {
			return (volatile uint8_t *)w.mapping->getVirtualAddress() +
			    ((uint64_t)(bus - w.startBus) << 20) +
			    ((uint64_t)device << 15) + ((uint64_t)function << 12) +
			    (offset & 0xFC);
		}
	}
	return NULL;
}
static IOLock *gPciConfigLock;

struct PciRootResource {
	uint16_t segment;
	uint8_t kind;
	uint8_t generalFlags;
	uint8_t typeFlags;
	uint8_t rootStartBus;
	uint8_t rootEndBus;
	uint8_t version;
	uint64_t granularity;
	uint64_t minimum;
	uint64_t maximum;
	uint64_t translation;
	uint64_t length;
};

struct PciBarInfo {
	uint64_t base;
	uint64_t size;
	uint64_t hostAddress;
	uint32_t flags;
	uint8_t kind; /* 0 = memory, 1 = I/O */
	uint8_t memoryIndex;
	bool valid;
};

struct PciClaimedRange {
	uint64_t base;
	uint64_t end;
	uint8_t kind;
};

/*
 * MSI-X is the preferred interrupt mechanism for modern VirtIO PCI. Keep the
 * validated table location with the nub so a future interrupt provider can
 * map the vector table without trusting child-driver guesses. INTx pin/line
 * are also exported as routing inputs; they are not themselves an IRQ route.
 */
struct PciInterruptInfo {
	uint8_t line;
	uint8_t pin;
	uint8_t msiOffset;
	uint8_t msixOffset;
	uint16_t msixVectorCount;
	uint8_t msixTableBar;
	uint8_t msixPbaBar;
	uint32_t msixTableOffset;
	uint32_t msixPbaOffset;
	uint64_t msixTableHostAddress;
	uint64_t msixPbaHostAddress;
	uint16_t requesterAncestors[256];
	uint16_t source;
	uint8_t sourceType;
	bool exactRequester;
	bool requesterValid;
};

static PciRootResource gRootResources[64];
static uint32_t gRootResourceCount;
struct IntxRoute {
	uint16_t segment;
	uint8_t bus, device, function, pin, flags;
	uint32_t gsi;
	char link[64] = {};
	uint32_t sourceIndex = 0;
};
static IntxRoute gIntxRoutes[256];
static unsigned gIntxCount;
static bool gIntxProvenanceValid;
static bool gCompleteIrqPreflight;

struct PciRouteAssignment {
	uint32_t gsi;
	uint32_t flags;
};

// Caller must serialize this operation before any nub is published. Validate
// the entire snapshot and replacement before changing even one route; route
// identities and provenance remain untouched. This only updates scanner
// metadata and does not program hardware or reserve interrupts.
static bool
pci_update_intx_routes(const PciRouteAssignment *before,
    const PciRouteAssignment *after, unsigned count, bool apply = true)
{
	if (!before || !after || !gIntxProvenanceValid || !count || count != gIntxCount ||
	    count > sizeof(gIntxRoutes) / sizeof(gIntxRoutes[0])) return false;
	for (unsigned i = 0; i < count; ++i) {
		if (before[i].gsi != gIntxRoutes[i].gsi ||
		    before[i].flags != gIntxRoutes[i].flags || after[i].flags > 7 ||
		    !(after[i].flags & 1) ||
		    (!gIntxRoutes[i].link[0] && (after[i].gsi != before[i].gsi ||
		    after[i].flags != before[i].flags)))
			return false;
		for (unsigned j = 0; j < i; ++j) {
			if (after[i].gsi == after[j].gsi &&
			    (after[i].flags != after[j].flags || !(after[i].flags & 4)))
				return false;
			const auto &a = gIntxRoutes[i], &b = gIntxRoutes[j];
			if (a.link[0] && !strcmp(a.link, b.link) &&
			    a.sourceIndex == b.sourceIndex &&
			    (after[i].gsi != after[j].gsi || after[i].flags != after[j].flags))
				return false;
		}
	}
	if (!apply) return true;
	for (unsigned i = 0; i < count; ++i) {
		gIntxRoutes[i].gsi = after[i].gsi;
		gIntxRoutes[i].flags = (uint8_t)after[i].flags;
	}
	return true;
}

struct BridgeParent {
	uint8_t bus, device, function;
	bool valid;
};

// Prefer an explicit function-specific route to a wildcard. If firmware
// has no routing table for this bus, apply conventional PCI pin swizzling
// at each upstream bridge. Never guess a GSI from the PCI line register.
static const IntxRoute *
pci_intx_route(uint16_t segment, uint8_t bus, uint8_t device, uint8_t function,
    uint8_t pin, const BridgeParent *parents)
{
	if (pin < 1 || pin > 4) return NULL;
	for (unsigned depth = 0; depth < 256; ++depth) {
		const IntxRoute *wildcard = NULL;
		bool table = false;
		for (unsigned i = 0; i < gIntxCount; ++i) {
			const auto &r = gIntxRoutes[i];
			if (r.segment != segment || r.bus != bus) continue;
			table = true;
			if (r.device != device || r.pin != pin) continue;
			if (r.function == function) return r.flags <= 7 ? &r : NULL;
			if (r.function == 0xff) wildcard = &r;
		}
		if (wildcard) return wildcard->flags <= 7 ? wildcard : NULL;
		if (table || !parents[bus].valid) return NULL;
		pin = ((pin - 1 + device) & 3) + 1;
		const auto &parent = parents[bus];
		if (parent.bus >= bus) return NULL;
		bus = parent.bus;
		device = parent.device;
		function = parent.function;
	}
	return NULL;
}
static PciClaimedRange gClaimedRanges[256];
static uint32_t gClaimedRangeCount;

bool
PearPCIScan::start(IOService *provider)
{
	return super::start(provider);
}

bool
PearPCIDevice::start(IOService *provider)
{
	if (!super::start(provider)) {
		return false;
	}
	return true;
}

static inline void
pci_write_address(uint32_t address)
{
	__asm__ volatile("outl %0, %w1" : : "a"(address), "d"(0xCF8));
}

static inline uint32_t
pci_read_data()
{
	uint32_t value;
	__asm__ volatile("inl %w1, %0" : "=a"(value) : "d"(0xCFC));
	return value;
}

static void
pci_write_data(uint32_t value)
{
	__asm__ volatile("outl %0, %w1" : : "a"(value), "d"(0xCFC));
}

static void
pci_write_unlocked(uint16_t segment, uint8_t bus, uint8_t device, uint8_t function, uint8_t offset,
    uint32_t value)
{
	if (auto *ecam = pci_ecam_address(segment, bus, device, function, offset)) {
		*(volatile uint32_t *)ecam = value;
		return;
	}
	if (segment != 0) return;
	const uint32_t address = 0x80000000U |
	    ((uint32_t)bus << 16) |
	    ((uint32_t)device << 11) |
	    ((uint32_t)function << 8) |
	    ((uint32_t)offset & 0xFC);
	pci_write_address(address);
	pci_write_data(value);
}

static void
pci_write_command_unlocked(uint16_t segment, uint8_t bus, uint8_t device, uint8_t function,
    uint16_t command)
{
	if (auto *ecam = pci_ecam_address(segment, bus, device, function, 4)) {
		*(volatile uint16_t *)ecam = command;
		return;
	}
	if (segment != 0) return;
	const uint32_t address = 0x80000000U |
	    ((uint32_t)bus << 16) |
	    ((uint32_t)device << 11) |
	    ((uint32_t)function << 8) | 4;
	pci_write_address(address);
	__asm__ volatile("outw %0, %w1" : : "a"(command), "d"(0xCFC));
}

static uint16_t
read_le16(const uint8_t *bytes)
{
	return (uint16_t)bytes[0] | ((uint16_t)bytes[1] << 8);
}

static uint64_t
read_le64(const uint8_t *bytes)
{
	uint64_t value = 0;
	for (unsigned int i = 0; i < 8; ++i) {
		value |= (uint64_t)bytes[i] << (i * 8);
	}
	return value;
}

/*
 * Load the prevalidated UEFI root-bridge Configuration() resource windows
 * handed off by pearBoot. These are the firmware's active _CRS-equivalent
 * ranges; preserve bus address and translation independently.
 */
static bool
pci_load_root_resources(IORegistryEntry *chosen)
{
	OSData *data = OSDynamicCast(OSData,
	    chosen->getProperty("pearOS,pci-root-resources"));
	if (!data || data->getLength() == 0 ||
		    (data->getLength() % sizeof(PciRootResource)) != 0 ||
		    data->getLength() / sizeof(PciRootResource) > 64) {
		printf("pearos-pci: no valid PCI root resource handoff\n");
		return false;
	}

	const uint8_t *bytes = (const uint8_t *)data->getBytesNoCopy();
	const uint32_t count = (uint32_t)(data->getLength() / sizeof(PciRootResource));
	for (uint32_t index = 0; index < count; ++index) {
		const uint8_t *record = bytes + index * sizeof(PciRootResource);
		PciRootResource resource = {};
		resource.segment = read_le16(record);
		resource.kind = record[2];
		resource.generalFlags = record[3];
		resource.typeFlags = record[4];
		resource.rootStartBus = record[5];
		resource.rootEndBus = record[6];
		resource.version = record[7];
		resource.granularity = read_le64(record + 8);
		resource.minimum = read_le64(record + 16);
		resource.maximum = read_le64(record + 24);
		resource.translation = read_le64(record + 32);
		resource.length = read_le64(record + 40);

		if (resource.version != 1 || resource.kind > 2 ||
		    resource.rootStartBus > resource.rootEndBus ||
		    (resource.kind == 2 && (resource.minimum != resource.rootStartBus ||
		        resource.maximum != resource.rootEndBus || resource.translation != 0)) ||
		    resource.minimum > resource.maximum || resource.length == 0 ||
		    resource.minimum > UINT64_MAX - (resource.length - 1) ||
		    resource.minimum + resource.length - 1 != resource.maximum ||
		    resource.minimum > UINT64_MAX - resource.translation ||
		    resource.maximum > UINT64_MAX - resource.translation) {
			printf("pearos-pci: rejected invalid root resource record %u\n",
			    (unsigned)index);
			return false;
		}
		gRootResources[index] = resource;
		printf("pearos-pci: root window kind=%u bus=0x%016llx-0x%016llx host=0x%016llx length=0x%016llx\n",
		    (unsigned)resource.kind,
		    (unsigned long long)resource.minimum,
		    (unsigned long long)resource.maximum,
		    (unsigned long long)(resource.minimum + resource.translation),
		    (unsigned long long)resource.length);
	}
	// Validate associations and physical aliasing before allowing BAR claims.
	for (uint32_t i = 0; i < count; ++i) {
		const auto &a = gRootResources[i];
		bool rootFound = false;
		for (uint32_t j = 0; j < count; ++j) {
			const auto &b = gRootResources[j];
			if (b.kind == 2 && a.segment == b.segment &&
			    a.rootStartBus == b.rootStartBus && a.rootEndBus == b.rootEndBus) {
				rootFound = true;
			}
			if (j >= i || a.kind != b.kind) continue;
			if (a.kind == 2) {
				if (a.segment == b.segment && a.minimum <= b.maximum &&
				    b.minimum <= a.maximum) return false;
			} else if (a.minimum + a.translation <= b.maximum + b.translation &&
			    b.minimum + b.translation <= a.maximum + a.translation) {
				return false;
			}
		}
		if (!rootFound) return false;
	}
	gRootResourceCount = count;
	printf("pearos-pci: validated %u PCI root resource windows\n",
	    (unsigned)gRootResourceCount);
	return true;
}

static uint32_t
pci_read_unlocked(uint16_t segment, uint8_t bus, uint8_t device, uint8_t function, uint8_t offset)
{
	if (auto *ecam = pci_ecam_address(segment, bus, device, function, offset)) {
		return *(volatile uint32_t *)ecam;
	}
	if (segment != 0) return UINT32_MAX;
	const uint32_t address = 0x80000000U |
	    ((uint32_t)bus << 16) |
	    ((uint32_t)device << 11) |
	    ((uint32_t)function << 8) |
	    ((uint32_t)offset & 0xFC);
	pci_write_address(address);
	return pci_read_data();
}

static uint32_t
pci_read(uint16_t segment, uint8_t bus, uint8_t device, uint8_t function, uint8_t offset)
{
	IOLockLock(gPciConfigLock);
	const uint32_t value = pci_read_unlocked(segment, bus, device, function, offset);
	IOLockUnlock(gPciConfigLock);
	return value;
}

void
PearPCIDevice::setLocation(uint16_t segment, uint8_t bus, uint8_t device, uint8_t function)
{
	fSegment = segment;
	fBus = bus;
	fDevice = device;
	fFunction = function;
	fRequesterValid = false;
	fSource = 0xffff;
	fSourceType = 0;
	fMsiCap = 0;
	fMsixCap = 0;
	fTableMap = NULL;
	fIntxMap = NULL;
	fFilterOwner = NULL;
	fSourceQuiesceAttested = false;
}

// The provider owns entry zero for one serialized completion stream per
// function. Never unmask inherited firmware entries or write the PBA.
IOReturn
PearPCIDevice::setMSIX(bool enable)
{
	if (!fMsixCap || fIntxMap || fFilterOwner) {
		return kIOReturnUnsupported;
	}
	IOService *platform = getPlatform();
	constexpr uint32_t enabled = 1U << 31, masked = 1U << 30;
	IOLockLock(gPciConfigLock);
	const uint32_t cap = pci_read_unlocked(fSegment, fBus, fDevice, fFunction, fMsixCap);
	if (enable == (fTableMap != NULL) || (enable && (cap & enabled))) {
		IOLockUnlock(gPciConfigLock);
		return kIOReturnBusy;
	}
	struct {
		uint32_t segment, requester;
		uint16_t source;
		uint8_t sourceType, reserved;
		uint32_t address, data;
		const uint16_t *ancestors;
	} message = {
	    fSegment,
	    fRequesterValid ? ((uint32_t)fBus << 8) | ((uint32_t)fDevice << 3) | fFunction : UINT32_MAX,
	    fSource, fSourceType, 0, 0, 0, fRequesterAncestors};
	if (enable) {
		fTableMap = mapDeviceMemoryWithIndex(fTableIndex, kIOMapInhibitCache);
		IOReturn routeResult = kIOReturnNoResources;
		if (fTableMap && fTableMap->getVirtualAddress()) {
			routeResult = platform->callPlatformFunction("PearAllocateMSIMessageV2", false,
			    this, &fVector, &message, &fSequence);
		}
		if (routeResult != kIOReturnSuccess) {
			if (fTableMap) {
				fTableMap->release();
				fTableMap = NULL;
			}
			IOLockUnlock(gPciConfigLock);
			return routeResult;
		}
	}
	auto *table = (volatile uint32_t *)(fTableMap->getVirtualAddress() + fTableOffset);
	pci_write_unlocked(fSegment, fBus, fDevice, fFunction, fMsixCap, cap | enabled | masked);
	for (unsigned i = 0; i < fVectorCount; ++i) {
		table[4 * i + 3] = 1;
	}
	if (enable) {
		table[0] = message.address;
		table[1] = 0;
		table[2] = message.data;
		table[3] = 0;
	}
	(void)table[3]; // Drain posted writes before clearing the function mask.
	pci_write_unlocked(fSegment, fBus, fDevice, fFunction, fMsixCap,
	    enable ? (cap | enabled) & ~masked : (cap | masked) & ~enabled);
	const uint32_t control = pci_read_unlocked(fSegment, fBus, fDevice, fFunction, fMsixCap);
	bool ok = (control & (enabled | masked)) == (enable ? enabled : masked);
	if (!enable || !ok) {
		table[3] = 1;
		(void)table[3];
		platform->callPlatformFunction("PearReleaseMSI", false, this, &fVector,
		    fSourceQuiesceAttested ? PEAR_PCI_QUIESCE_PROOF : NULL, NULL);
		fTableMap->release();
		fTableMap = NULL;
	} else {
		printf("pearos-pci: MSI-X %02x:%02x.%x entry=0 vector=0x%x%s\n",
		    fBus, fDevice, fFunction, fVector, (message.address & 0x10) ? " remapped" : "");
	}
	IOLockUnlock(gPciConfigLock);
	return ok ? kIOReturnSuccess : kIOReturnIOError;
}

IOReturn
PearPCIDevice::setINTx(bool enable, uintptr_t index, uintptr_t offset)
{
	IOService *platform = getPlatform();
	IOLockLock(gPciConfigLock);
	if (enable == (fIntxMap != NULL) || fTableMap || fFilterOwner) {
		IOLockUnlock(gPciConfigLock);
		return kIOReturnBusy;
	}
	const uint16_t command = (uint16_t)pci_read_unlocked(fSegment, fBus, fDevice, fFunction, 4);
	// Keep device INTx masked until its read-to-clear ISR is registered.
	pci_write_command_unlocked(fSegment, fBus, fDevice, fFunction, command | (1U << 10));
	IOReturn result = kIOReturnSuccess;
	if (enable) {
		auto *gsi = OSDynamicCast(OSNumber, getProperty("pci-intx-gsi"));
		auto *flags = OSDynamicCast(OSNumber, getProperty("pci-intx-flags"));
		if (!gsi || !flags || index >= getDeviceMemoryCount() ||
		    (fMsixCap && (pci_read_unlocked(fSegment, fBus, fDevice, fFunction, fMsixCap) & (1U << 31)))) {
			result = kIOReturnUnsupported;
		} else {
			fIntxMap = mapDeviceMemoryWithIndex((unsigned)index, kIOMapInhibitCache);
			if (!fIntxMap || !fIntxMap->getVirtualAddress() || offset >= fIntxMap->getLength()) {
				result = kIOReturnBadArgument;
			} else {
				struct {
					uint32_t gsi, flags;
					volatile uint8_t *isr;
				} request = {gsi->unsigned32BitValue(), flags->unsigned32BitValue(),
				    (volatile uint8_t *)(fIntxMap->getVirtualAddress() + offset)};
				(void)*request.isr; // drain stale pending status
				result = platform->callPlatformFunction("PearAllocateINTx", false, this,
				    &fVector, &request, &fSequence);
				if (result == kIOReturnSuccess) {
					pci_write_command_unlocked(fSegment, fBus, fDevice, fFunction, command & ~(1U << 10));
					printf("pearos-pci: INTx enabled %02x:%02x.%x GSI=%u vector=0x%x\n",
					    fBus, fDevice, fFunction, request.gsi, fVector);
				}
			}
		}
		if (result != kIOReturnSuccess && fIntxMap) {
			fIntxMap->release();
			fIntxMap = NULL;
		}
	} else {
		const uint16_t actual = (uint16_t)pci_read_unlocked(fSegment, fBus, fDevice, fFunction, 4);
		const uint8_t pin = (uint8_t)(pci_read_unlocked(fSegment, fBus, fDevice, fFunction, 0x3c) >> 8);
		const bool masked = !pin || (pin <= 4 && (actual & (1U << 10)));
		if (!masked) {
			result = kIOReturnIOError;
		} else {
			result = platform->callPlatformFunction("PearReleaseINTx", false, this, &fVector,
			    fSourceQuiesceAttested ? PEAR_PCI_QUIESCE_PROOF : NULL, NULL);
			if (result == kIOReturnSuccess) {
				fIntxMap->release();
				fIntxMap = NULL;
			}
		}
	}
	IOLockUnlock(gPciConfigLock);
	return result;
}

// Generic PCI INTx registration for device drivers with a non-sleeping,
// device-specific claim/acknowledge function. The caller retains its MMIO
// mappings and serializes waiting with teardown. The provider owns command
// register updates and synchronizes unregister with in-flight filters.
struct PearIntxFilter {
	bool (*filter)(void *);
	void *context;
};

IOReturn
PearPCIDevice::setINTxFilter(IOService *owner, const void *arg, bool enable)
{
	if (!owner) return kIOReturnBadArgument;
	IOService *platform = getPlatform();
	IOLockLock(gPciConfigLock);
	if (fTableMap || fIntxMap || (enable ? fFilterOwner != NULL : fFilterOwner != owner)) {
		IOLockUnlock(gPciConfigLock);
		return kIOReturnBusy;
	}
	const uint16_t command = (uint16_t)pci_read_unlocked(fSegment, fBus, fDevice, fFunction, 4);
	pci_write_command_unlocked(fSegment, fBus, fDevice, fFunction, command | (1U << 10));
	IOReturn result = kIOReturnSuccess;
	if (enable) {
		auto *filter = static_cast<const PearIntxFilter *>(arg);
		auto *gsi = OSDynamicCast(OSNumber, getProperty("pci-intx-gsi"));
		auto *flags = OSDynamicCast(OSNumber, getProperty("pci-intx-flags"));
		auto *msi = OSDynamicCast(OSNumber, getProperty("pci-msi-capability-offset"));
		if (!filter || !filter->filter || !gsi || !flags ||
		    (fMsixCap && (pci_read_unlocked(fSegment, fBus, fDevice, fFunction, fMsixCap) & (1U << 31))) ||
		    (msi && (pci_read_unlocked(fSegment, fBus, fDevice, fFunction, msi->unsigned8BitValue()) & (1U << 16)))) {
			result = kIOReturnUnsupported;
		} else {
			struct {
				uint32_t gsi, flags;
				bool (*filter)(void *);
				void *context;
			} request = {gsi->unsigned32BitValue(), flags->unsigned32BitValue(),
			    filter->filter, filter->context};
			// Keep the driver's code and state resident until unregister.
			owner->retain();
			result = platform->callPlatformFunction("PearAllocateFilterINTx", false, this,
			    &fVector, &request, &fSequence);
			if (result == kIOReturnSuccess) {
				fFilterOwner = owner;
				pci_write_command_unlocked(fSegment, fBus, fDevice, fFunction, command & ~(1U << 10));
				printf("pearos-pci: generic INTx enabled %02x:%02x.%x GSI=%u vector=0x%x\n",
				    fBus, fDevice, fFunction, request.gsi, fVector);
			} else owner->release();
		}
	} else {
		const uint16_t actual = (uint16_t)pci_read_unlocked(fSegment, fBus, fDevice, fFunction, 4);
		const uint8_t pin = (uint8_t)(pci_read_unlocked(fSegment, fBus, fDevice, fFunction, 0x3c) >> 8);
		const bool masked = !pin || (pin <= 4 && (actual & (1U << 10)));
		if (!masked) {
			result = kIOReturnIOError;
		} else {
			result = platform->callPlatformFunction("PearReleaseINTx", false, this, &fVector,
			    fSourceQuiesceAttested ? PEAR_PCI_QUIESCE_PROOF : NULL, NULL);
			if (result == kIOReturnSuccess) fFilterOwner = NULL;
		}
	}
	IOLockUnlock(gPciConfigLock);
	if (!enable && result == kIOReturnSuccess) owner->release();
	return result;
}

IOReturn
PearPCIDevice::callPlatformFunction(const char *functionName,
    bool waitForFunction, void *param1, void *param2,
    void *param3, void *param4)
{
	(void)waitForFunction;
	(void)param3;
	(void)param4;
#ifndef PEAR_PCI_HOST_TEST
	// A retained, terminated nub must never access a reused BDF.
	if (isInactive()) return kIOReturnNotOpen;
#endif
	if (functionName && !strcmp(functionName, "PearPCIRegisterINTxFilter")) {
		return setINTxFilter(static_cast<IOService *>(param1), param2, true);
	}
	if (functionName && !strcmp(functionName, "PearPCIUnregisterINTxFilter")) {
		return setINTxFilter(static_cast<IOService *>(param1), NULL, false);
	}
	if (functionName && !strcmp(functionName, "PearPCIWaitINTxFilter")) {
		if (!param1 || fFilterOwner != param1) return kIOReturnNotOpen;
		IOService *platform = getPlatform();
		return platform->callPlatformFunction("PearWaitINTx", false, this, &fVector, NULL, &fSequence);
	}
	if (functionName && !strcmp(functionName, "PearPCISetINTx")) {
		return setINTx(param1 != NULL, (uintptr_t)param2, (uintptr_t)param3);
	}
	if (functionName && !strcmp(functionName, "PearPCIWaitINTx")) {
		IOService *platform = getPlatform();
		return fIntxMap ? platform->callPlatformFunction("PearWaitINTx", false,
		    this, &fVector, NULL, &fSequence) : kIOReturnNotOpen;
	}
	if (functionName && !strcmp(functionName, "PearPCISetMSIX")) {
		return setMSIX(param1 != NULL);
	}
	if (functionName && !strcmp(functionName, "PearPCIWaitMSIX")) {
		// The queue owner serializes wait and teardown. Never sleep holding
		// the global configuration lock.
		IOService *platform = getPlatform();
		return fTableMap ? platform->callPlatformFunction("PearWaitMSI", false,
		    this, &fVector, NULL, &fSequence) : kIOReturnNotOpen;
	}
	if (functionName &&
	    strcmp(functionName, "PearPCIReadConfigDword") == 0) {
		const uintptr_t offset = (uintptr_t)param1;
		uint32_t *value = (uint32_t *)param2;
		if (!value || offset > 0xFC || (offset & 3) != 0) {
			return kIOReturnBadArgument;
		}
		*value = pci_read(fSegment, fBus, fDevice, fFunction, (uint8_t)offset);
		return kIOReturnSuccess;
	}
	if (functionName &&
	    strcmp(functionName, "PearPCIUpdateCommand") == 0) {
		const uintptr_t setBits = (uintptr_t)param1;
		const uintptr_t clearBits = (uintptr_t)param2;
		const uint16_t writableBits = 0x0007; /* I/O, memory, bus master */
		if (((setBits | clearBits) & ~writableBits) != 0 ||
		    (setBits & clearBits) != 0) {
			return kIOReturnBadArgument;
		}

		/*
		 * Keep the read/modify/write under the config lock and write only
		 * the command halfword; writing the full status dword could clear
		 * write-one-to-clear PCI status bits.
		 */
		IOLockLock(gPciConfigLock);
		const uint16_t command =
		    (uint16_t)pci_read_unlocked(fSegment, fBus, fDevice, fFunction, 0x04);
		const uint16_t updated =
		    (command | (uint16_t)setBits) & ~(uint16_t)clearBits;
		pci_write_command_unlocked(fSegment, fBus, fDevice, fFunction, updated);
		IOLockUnlock(gPciConfigLock);
		return kIOReturnSuccess;
	}
	if (functionName &&
	    strcmp(functionName, "PearHIDSubmitEvent") == 0) {
		IOService *platform = getPlatform();
		return platform ? platform->callPlatformFunction(functionName, false,
		    param1, param2, param3, param4) : kIOReturnNotOpen;
	}
	return super::callPlatformFunction(functionName, waitForFunction,
	    param1, param2, param3, param4);
}

static bool
pci_function_present(uint32_t id)
{
	const uint16_t vendor = (uint16_t)id;
	return vendor != 0 && vendor != 0xFFFF;
}

static bool
pci_root_window_contains(uint16_t segment, uint8_t bus, uint8_t kind, uint64_t busAddress)
{
	for (uint32_t index = 0; index < gRootResourceCount; ++index) {
		const PciRootResource *resource = &gRootResources[index];
		if (resource->kind == kind && resource->segment == segment &&
		    bus >= resource->rootStartBus && bus <= resource->rootEndBus &&
		    busAddress >= resource->minimum &&
		    busAddress <= resource->maximum) {
			return true;
		}
	}
	return false;
}

static bool
pci_bar_contains_msix_region(const PciBarInfo *bars, uint32_t barCount,
    uint8_t bar, uint32_t offset, uint64_t length, uint64_t *hostAddress)
{
	if (bar >= barCount || !bars[bar].valid || bars[bar].kind != 0 ||
	    length == 0 || offset > bars[bar].size ||
	    length > bars[bar].size - offset ||
	    bars[bar].hostAddress > UINT64_MAX - offset) {
		return false;
	}
	*hostAddress = bars[bar].hostAddress + offset;
	return true;
}

static uint8_t
pci_express_type(uint16_t segment, uint8_t bus, uint8_t device, uint8_t function,
    bool *valid = nullptr)
{
	if (valid) *valid = true;
	if (!(pci_read(segment, bus, device, function, 4) & (1U << 20))) return 0xff;
	uint8_t ptr = pci_read(segment, bus, device, function, 0x34);
	bool seen[64] = {};
	uint8_t type = 0xff;
	while (ptr) {
		// Malformed, cyclic or duplicate PCIe capabilities must not look
		// like a conventional function with no capability list.
		if (ptr < 0x40 || (ptr & 3) || seen[ptr >> 2]) {
			if (valid) *valid = false;
			return 0xff;
		}
		seen[ptr >> 2] = true;
		uint32_t cap = pci_read(segment, bus, device, function, ptr);
		if ((cap & 0xff) == 0x10) {
			if (type != 0xff || !(cap & (0xfU << 16))) {
				if (valid) *valid = false;
				return 0xff;
			}
			type = (cap >> 20) & 0xf;
		}
		ptr = (cap >> 8) & 0xff;
	}
	return type;
}

// A PCIe endpoint behind only PCIe root/downstream/upstream ports has its
// own requester ID. A conventional endpoint directly below a PCIe-to-PCI
// bridge is aliased by that bridge: VT-d can verify only its bus, so accept
// exactly the endpoint's own bus and nothing wider. Any other topology fails
// closed rather than weakening source validation.
static void
pci_requester_path(PciInterruptInfo &info, uint16_t segment, uint8_t bus,
    uint8_t device, uint8_t function, const BridgeParent *parents, uint8_t firstBus = 0)
{
	memset(info.requesterAncestors, 0xff, sizeof(info.requesterAncestors));
	info.source = 0xffff;
	info.sourceType = 0;
	info.exactRequester = false;
	info.requesterValid = false;
	const uint16_t endpoint = (uint16_t)((uint16_t)bus << 8) |
	    (uint16_t)((uint16_t)device << 3) | function;
	if (bus == firstBus) {
		info.source = endpoint;
		info.sourceType = 1;
		info.exactRequester = true;
		info.requesterValid = true;
		return;
	}
	bool endpointValid = false;
	const uint8_t endpointType = pci_express_type(segment, bus, device, function,
	    &endpointValid);
	if (!endpointValid) return;
	bool alias = false;
	uint8_t cursor = bus;
	while (cursor != firstBus) {
		const auto &parent = parents[cursor];
		if (!parent.valid || parent.bus >= cursor || parent.bus < firstBus) return;
		bool parentValid = false;
		const auto type = pci_express_type(segment, parent.bus, parent.device,
		    parent.function, &parentValid);
		if (!parentValid) return;
		if (type == 7 && endpointType == 0xff && cursor == bus) {
			alias = true;
		} else if (parent.bus == firstBus ? type != 4 : (type != 5 && type != 6)) {
			return;
		}
		info.requesterAncestors[parent.bus] =
		    (uint16_t)((uint16_t)parent.bus << 8) |
		    (uint16_t)((uint16_t)parent.device << 3) | parent.function;
		cursor = parent.bus;
	}
	info.requesterValid = true;
	if (alias) {
		// The bridge may alias any function on its secondary bus to that
		// bus number. Keep the range exactly one bus wide.
		info.sourceType = 2;
		info.source = (uint16_t)((uint16_t)bus << 8) | bus;
	} else if (endpointType == 0 || endpointType == 1) {
		info.source = endpoint;
		info.sourceType = 1;
		info.exactRequester = true;
	} else {
		// A conventional endpoint below PCIe ports, or a malformed
		// endpoint type, has no provable requester identity.
		info.requesterValid = false;
		info.source = 0xffff;
		info.sourceType = 0;
	}
}

static PciInterruptInfo
pci_read_interrupt_info(uint16_t segment, uint8_t bus, uint8_t device, uint8_t function,
    uint8_t headerType, const PciBarInfo *bars)
{
	PciInterruptInfo info = {};
	info.line = 0xFF;
	info.msixTableBar = 0xFF;
	info.msixPbaBar = 0xFF;
	const uint32_t barCount = headerType == 0 ? 6 : headerType == 1 ? 2 : 0;

	IOLockLock(gPciConfigLock);
	const uint32_t interrupt = pci_read_unlocked(segment, bus, device, function, 0x3C);
	info.line = (uint8_t)interrupt;
	info.pin = (uint8_t)(interrupt >> 8);
	const uint32_t status = pci_read_unlocked(segment, bus, device, function, 0x04) >> 16;
	if ((status & 0x10U) == 0 || (headerType != 0 && headerType != 1)) {
		IOLockUnlock(gPciConfigLock);
		return info;
	}

	uint32_t pointer = pci_read_unlocked(segment, bus, device, function, 0x34) & 0xFFU;
	bool visited[64] = {};
	/* Each aligned capability header can be visited at most once. */
	while (pointer != 0) {
		if (pointer < 0x40 || pointer > 0xFC || (pointer & 3U) != 0 ||
		    visited[pointer >> 2]) {
			printf("pearos-pci: malformed capability list at %02x:%02x.%x offset 0x%x\n",
			    (unsigned)bus, (unsigned)device, (unsigned)function,
			    (unsigned)pointer);
			break;
		}
		visited[pointer >> 2] = true;
		const uint32_t header =
		    pci_read_unlocked(segment, bus, device, function, (uint8_t)pointer);
		const uint8_t capabilityId = (uint8_t)header;
		const uint8_t next = (uint8_t)(header >> 8);
		if (capabilityId == 0x05) { /* PCI Message Signalled Interrupts */
			const uint16_t control = (uint16_t)(header >> 16);
			/* 64-bit address and optional mask/pending registers. */
			const uint32_t bytes = 10 + ((control & 0x80) ? 4 : 0) +
			    ((control & 0x100) ? 10 : 0);
			if (info.msiOffset || pointer + bytes > 256) {
				break;
			}
			info.msiOffset = (uint8_t)pointer;
		} else if (capabilityId == 0x11) { /* MSI-X */
			if (info.msixOffset || pointer > 0xF4) {
				break;
			}
			const uint16_t control = (uint16_t)(header >> 16);
			const uint32_t table = pci_read_unlocked(segment, bus, device, function,
			    (uint8_t)(pointer + 4));
			const uint32_t pba = pci_read_unlocked(segment, bus, device, function,
			    (uint8_t)(pointer + 8));
			info.msixOffset = (uint8_t)pointer;
			info.msixVectorCount = (uint16_t)((control & 0x07FFU) + 1U);
			info.msixTableBar = (uint8_t)(table & 7U);
			info.msixTableOffset = table & ~7U;
			info.msixPbaBar = (uint8_t)(pba & 7U);
			info.msixPbaOffset = pba & ~7U;
		}
		pointer = next;
	}
	IOLockUnlock(gPciConfigLock);
	if (pointer != 0) {
		/* A broken chain cannot establish unique MSI/MSI-X capabilities. */
		info.msiOffset = info.msixOffset = 0;
		info.msixVectorCount = 0;
		return info;
	}

	if (info.msixOffset != 0) {
		const uint64_t tableBytes = (uint64_t)info.msixVectorCount * 16U;
		const uint64_t pbaBytes =
		    ((uint64_t)info.msixVectorCount + 63U) / 64U * 8U;
		const bool tableValid = pci_bar_contains_msix_region(bars, barCount,
		    info.msixTableBar, info.msixTableOffset, tableBytes,
		    &info.msixTableHostAddress);
		const bool pbaValid = pci_bar_contains_msix_region(bars, barCount,
		    info.msixPbaBar, info.msixPbaOffset, pbaBytes,
		    &info.msixPbaHostAddress);
		/* A vector write must never alias the pending-bit array. */
		const bool overlap = info.msixTableBar == info.msixPbaBar &&
		    info.msixTableOffset < info.msixPbaOffset + pbaBytes &&
		    info.msixPbaOffset < info.msixTableOffset + tableBytes;
		if (tableValid && pbaValid && !overlap) {
			printf("pearos-pci: MSI-X resources validated %02x:%02x.%x vectors=%u table=BAR%u+0x%x pba=BAR%u+0x%x\n",
			    (unsigned)bus, (unsigned)device, (unsigned)function,
			    (unsigned)info.msixVectorCount,
			    (unsigned)info.msixTableBar,
			    (unsigned)info.msixTableOffset,
			    (unsigned)info.msixPbaBar,
			    (unsigned)info.msixPbaOffset);
		} else {
			info.msixOffset = 0;
			info.msixVectorCount = 0;
			printf("pearos-pci: rejected invalid MSI-X regions at %02x:%02x.%x\n",
			    (unsigned)bus, (unsigned)device, (unsigned)function);
		}
	}
	return info;
}

static void
pci_log_bar_window(uint16_t segment, uint8_t bus, uint32_t index, uint8_t kind, uint64_t base)
{
	if (gRootResourceCount == 0) {
		return;
	}
	if (pci_root_window_contains(segment, bus, kind, base)) {
		printf("pearos-pci: BAR%u base is inside its declared root window\n",
		    (unsigned)index);
	} else {
		printf("pearos-pci: BAR%u falls outside declared root windows\n",
		    (unsigned)index);
	}
}

static bool
pci_claim_bar_range(uint16_t segment, uint8_t bus, uint8_t kind, uint64_t base, uint64_t size,
    uint64_t *hostAddressOut)
{
	if (size == 0 || base > UINT64_MAX - (size - 1)) {
		return false;
	}
	const uint64_t end = base + size - 1;
	bool covered = false;
	uint64_t hostAddress = 0;
	for (uint32_t index = 0; index < gRootResourceCount; ++index) {
		const PciRootResource *window = &gRootResources[index];
		if (window->kind == kind && window->segment == segment &&
		    bus >= window->rootStartBus && bus <= window->rootEndBus &&
		    base >= window->minimum && end <= window->maximum) {
			hostAddress = base + window->translation;
			if (hostAddress <= UINT64_MAX - (size - 1)) {
				covered = true;
				break;
			}
		}
	}
	if (!covered || gClaimedRangeCount == 256) {
		return false;
	}
	// Compare translated host ranges, not PCI addresses belonging to
	// potentially different host bridges or segments.
	const uint64_t hostEnd = hostAddress + size - 1;
	for (uint32_t index = 0; index < gClaimedRangeCount; ++index) {
		const PciClaimedRange *claim = &gClaimedRanges[index];
		if (claim->kind == kind && hostAddress <= claim->end && claim->base <= hostEnd) {
			return false;
		}
	}
	gClaimedRanges[gClaimedRangeCount++] = {hostAddress, hostEnd, kind};
	*hostAddressOut = hostAddress;
	return true;
}

/*
 * The enumerator is the sole PCI config-space owner before publishing any
 * device nub. Probe only nonzero, firmware-assigned BARs; disable decode during
 * the probe and never return firmware-enabled bus mastering to a child device.
 */
static void
pci_size_assigned_bars(uint16_t segment, uint8_t bus, uint8_t device, uint8_t function,
    uint32_t headerReg, PciBarInfo *bars)
{
	if (gRootResourceCount == 0) {
		return;
	}
	IOLockLock(gPciConfigLock);
	const uint8_t headerType = (uint8_t)(headerReg >> 16) & 0x7F;
	const uint32_t barCount = headerType == 0 ? 6 : headerType == 1 ? 2 : 0;
	const uint16_t command =
	    (uint16_t)pci_read_unlocked(segment, bus, device, function, 0x04);
	// Keep decode and DMA off for the entire sizing pass.
	pci_write_command_unlocked(segment, bus, device, function, command & ~7U);

	for (uint32_t index = 0; index < barCount; ++index) {
		PciBarInfo *bar = &bars[index];
		const uint8_t offset = (uint8_t)(0x10 + index * 4);
		const uint32_t low = pci_read_unlocked(segment, bus, device, function, offset);
		if (low == 0 || low == 0xFFFFFFFFU) {
			continue;
		}

		const bool isIo = (low & 1) != 0;
		const uint32_t memoryType = (low >> 1) & 3;
		if (!isIo && memoryType == 3) {
			continue;
		}
		const bool is64 = !isIo && memoryType == 2 && index + 1 < barCount;
		const uint32_t high = is64
		    ? pci_read_unlocked(segment, bus, device, function, (uint8_t)(offset + 4))
		    : 0;

		pci_write_unlocked(segment, bus, device, function, offset, 0xFFFFFFFFU);
		if (is64) {
			pci_write_unlocked(segment, bus, device, function,
			    (uint8_t)(offset + 4), 0xFFFFFFFFU);
		}
		const uint32_t maskLow = pci_read_unlocked(segment, bus, device, function, offset);
		const uint32_t maskHigh = is64
		    ? pci_read_unlocked(segment, bus, device, function, (uint8_t)(offset + 4))
		    : 0;
		if (is64) {
			pci_write_unlocked(segment, bus, device, function,
			    (uint8_t)(offset + 4), high);
		}
		pci_write_unlocked(segment, bus, device, function, offset, low);

		uint64_t base;
		uint64_t mask;
		if (isIo) {
			base = low & ~3U;
			mask = maskLow & ~3U;
		} else if (is64) {
			base = ((uint64_t)high << 32) | (low & ~0xFULL);
			mask = ((uint64_t)maskHigh << 32) | (maskLow & ~0xFULL);
		} else if (memoryType == 1) {
			base = low & 0x000FFFF0U;
			mask = maskLow & 0x000FFFF0U;
		} else {
			base = low & ~0xFULL;
			mask = maskLow & ~0xFULL;
		}
		if (mask == 0 || base == 0) {
			continue;
		}
		const uint64_t size = is64
		    ? (~mask) + 1
		    : (uint32_t)(~(uint32_t)mask + 1U);
		if (size == 0 || (size & (size - 1)) != 0 ||
		    (base & (size - 1)) != 0) {
			printf("pearos-pci: %02x:%02x.%x BAR%u has invalid assigned size/base\n",
			    (unsigned)bus, (unsigned)device, (unsigned)function,
			    (unsigned)index);
			continue;
		}

		uint64_t hostAddress = base;
		const uint8_t kind = isIo ? 1 : 0;
		if (!pci_claim_bar_range(segment, bus, kind, base, size, &hostAddress)) {
			printf("pearos-pci: %02x:%02x.%x BAR%u range is outside root windows or conflicts\n",
			    (unsigned)bus, (unsigned)device, (unsigned)function,
			    (unsigned)index);
			continue;
		}
		bar->base = base;
		bar->size = size;
		bar->hostAddress = hostAddress;
		bar->flags = low & 0xFU;
		bar->kind = kind;
		bar->valid = true;
		if (!isIo) {
			uint8_t memoryIndex = 0;
			for (uint32_t prior = 0; prior < index; ++prior) {
				if (bars[prior].valid && bars[prior].kind == 0) {
					++memoryIndex;
				}
			}
			bar->memoryIndex = memoryIndex;
		}
		printf("pearos-pci: %02x:%02x.%x BAR%u %s size 0x%016llx bus 0x%016llx host 0x%016llx\n",
		    (unsigned)bus, (unsigned)device, (unsigned)function,
		    (unsigned)index, isIo ? "I/O" : "MMIO",
		    (unsigned long long)size,
		    (unsigned long long)base,
		    (unsigned long long)hostAddress);
		if (is64) {
			++index;
		}
	}
	// Bridges may forward I/O and memory without any local BARs. Restore
	// firmware decode even if no probe ran, leaving DMA disabled for the child.
	pci_write_command_unlocked(segment, bus, device, function, command & ~4U);
	IOLockUnlock(gPciConfigLock);
}

static bool
pci_disable_bus_master(uint16_t segment, uint8_t bus, uint8_t device, uint8_t function)
{
	IOLockLock(gPciConfigLock);
	const uint16_t command =
	    (uint16_t)pci_read_unlocked(segment, bus, device, function, 0x04);
	// Inherited DMA and INTx must be quiescent until a driver owns them.
	pci_write_command_unlocked(segment, bus, device, function, (command & ~4U) | (1U << 10));
	if ((command & 4U) != 0) {
		printf("pearos-pci: disabled inherited bus mastering for %02x:%02x.%x\n",
		    (unsigned)bus, (unsigned)device, (unsigned)function);
	}
	// Read back the command register: older functions need not implement
	// INTx Disable. Only a function with an interrupt pin requires it.
	const uint16_t actual = (uint16_t)pci_read_unlocked(segment, bus, device, function, 4);
	const uint8_t pin = (uint8_t)(pci_read_unlocked(segment, bus, device, function, 0x3c) >> 8);
	IOLockUnlock(gPciConfigLock);
	return !(actual & 4U) && (!pin || (pin <= 4 && (actual & (1U << 10))));
}

/*
 * Map every validated MCFG aperture, keeping the descriptors alive for the
 * entire lifetime of the PCI providers. MCFG base is relative to bus zero,
 * so a nonzero start bus changes both the physical base and the map length.
 */
// An optional parallel identity table preserves the absolute AML name
// and _CRS descriptor index. Missing provenance supports older loaders,
// but must never authorize reprogramming. Malformed provenance fails closed.
static bool
pci_decode_intx_source(IntxRoute &route, const uint8_t *bytes)
{
	unsigned len = 0;
	while (len < 64 && bytes[len]) ++len;
	if (len == 64) return false;
	for (unsigned i = len; i < 64; ++i) if (bytes[i]) return false;
	uint32_t index = (uint32_t)bytes[64] | ((uint32_t)bytes[65] << 8) |
	    ((uint32_t)bytes[66] << 16) | ((uint32_t)bytes[67] << 24);
	if (!len) return index == 0;
	if (bytes[0] != '\\' || len < 5 || len % 5 != 0) return false;
	for (unsigned i = 1; i < len; ++i) {
		const uint8_t c = bytes[i];
		if (i % 5 == 0) { if (c != '.') return false; }
		else if (!(c >= 'A' && c <= 'Z') && c != '_' &&
		    !(i % 5 != 1 && c >= '0' && c <= '9')) return false;
	}
	memcpy(route.link, bytes, 64);
	route.sourceIndex = index;
	return true;
}

static void
pci_load_intx_routes(IORegistryEntry *chosen)
{
	gIntxCount = 0;
	gIntxProvenanceValid = false;
	OSData *data = OSDynamicCast(OSData, chosen->getProperty("pearOS,pci-intx-routes"));
	if (!data || !data->getLength() || data->getLength() % 12 ||
	    data->getLength() / 12 > sizeof(gIntxRoutes) / sizeof(gIntxRoutes[0])) return;
	const uint8_t *bytes = (const uint8_t *)data->getBytesNoCopy();
	auto *sourceObject = chosen->getProperty("pearOS,pci-intx-source");
	auto *sources = OSDynamicCast(OSData, sourceObject);
	if (sourceObject && (!sources || sources->getLength() != (data->getLength() / 12) * 68))
		return;
	const auto *sourceBytes = sources ? (const uint8_t *)sources->getBytesNoCopy() : nullptr;
	unsigned count = 0, linked = 0;
	for (unsigned offset = 0; offset < data->getLength(); offset += 12) {
		const uint8_t *b = bytes + offset;
		IntxRoute r = {read_le16(b), b[2], b[3], b[4], b[5], b[6],
		    (uint32_t)b[8] | ((uint32_t)b[9] << 8) | ((uint32_t)b[10] << 16) | ((uint32_t)b[11] << 24)};
		if (sourceBytes && !pci_decode_intx_source(r, sourceBytes + count * 68)) return;
		if (r.link[0]) ++linked;
		if (r.device > 31 || (r.function > 7 && r.function != 0xff) ||
		    r.pin < 1 || r.pin > 4 || r.flags > 7 || b[7]) return;
		bool root = false;
		for (unsigned i = 0; i < gRootResourceCount; ++i) {
			const auto &w = gRootResources[i];
			if (w.kind == 2 && w.segment == r.segment &&
			    r.bus >= w.rootStartBus && r.bus <= w.rootEndBus) root = true;
		}
		if (!root) return;
		for (unsigned i = 0; i < count; ++i) {
			const auto &previous = gIntxRoutes[i];
			if (previous.segment == r.segment && previous.bus == r.bus &&
			    previous.device == r.device && previous.function == r.function &&
			    previous.pin == r.pin) return;
			// A single link resource cannot simultaneously describe two
			// electrical assignments, even when used by separate roots.
			if (r.link[0] && !strcmp(r.link, previous.link) &&
			    r.sourceIndex == previous.sourceIndex &&
			    (r.gsi != previous.gsi || r.flags != previous.flags)) return;
		}
		gIntxRoutes[count++] = r;
	}
	gIntxCount = count;
	gIntxProvenanceValid = sourceBytes != nullptr;
	printf("pearos-pci: validated %u AML INTx routes (metadata only)\n", count);
	printf("pearos-pci: validated %u linked INTx source identities\n", linked);
}

// The boot preflight lends the AML fixture access to PIRQ E/F only.
static bool
pci_ich9_pirq(uint8_t reg, bool write, uint8_t *value)
{
	if (!value || (reg != 0x68 && reg != 0x69)) return false;
	IOLockLock(gPciConfigLock);
	auto *ecam = pci_ecam_address(0, 0, 31, 0, reg);
	const bool owned = ecam && pci_read_unlocked(0, 0, 31, 0, 0) == 0x29188086 &&
	    pci_read_unlocked(0, 0, 0, 0, 0) == 0x29c08086;
	if (owned) {
		// Exact byte access: adjacent PIRQ routes are independent.
		auto *byte = ecam + (reg & 3);
		if (write) *byte = *value;
		else *value = *byte;
	}
	IOLockUnlock(gPciConfigLock);
	return owned;
}

// The platform lends this callback only during a synchronous pre-publication
// transaction. It independently verifies the chipset and enabled RCBA on
// every access; the platform remains responsible for the route hold and
// complete source quiescence before granting write authority.
static bool
pci_q35_rcba(uint64_t address, bool write, uint16_t *value)
{
	if (!value || !gPciConfigLock) return false;
	IOLockLock(gPciConfigLock);
	const uint32_t host = pci_read_unlocked(0, 0, 0, 0, 0);
	const uint32_t lpc = pci_read_unlocked(0, 0, 31, 0, 0);
	const uint32_t rcba = pci_read_unlocked(0, 0, 31, 0, 0xf0);
	uint64_t base = 0;
	bool ok = PearIch9RcbaPolicy::validBase(host, lpc, rcba, &base) &&
	    address >= base && address - base <= UINT32_MAX &&
	    PearIch9RcbaPolicy::registerOffset((uint32_t)(address - base));
	IODeviceMemory *descriptor = ok ? IODeviceMemory::withRange(base, 0x4000) : nullptr;
	IOMemoryMap *mapping = descriptor ? descriptor->map(kIOMapInhibitCache) : nullptr;
	if (!mapping || mapping->getLength() < 0x4000 || !mapping->getVirtualAddress()) ok = false;
	if (ok) {
		// Refuse a mapping if configuration changed while it was established.
		ok = pci_read_unlocked(0, 0, 0, 0, 0) == host &&
		    pci_read_unlocked(0, 0, 31, 0, 0) == lpc &&
		    pci_read_unlocked(0, 0, 31, 0, 0xf0) == rcba;
	}
	if (ok) {
		const auto offset = (uint32_t)(address - base);
		auto *reg = reinterpret_cast<volatile uint16_t *>(mapping->getVirtualAddress() + offset);
		const uint16_t old = *reg;
		if (!write) *value = old;
		else if (!PearIch9RcbaPolicy::writeAllowed(offset, old, *value, true)) ok = false;
		else {
			*reg = *value;
			ok = *reg == *value;
		}
	}
	if (mapping) mapping->release();
	if (descriptor) descriptor->release();
	IOLockUnlock(gPciConfigLock);
	return ok;
}

// This test-only SSDT names exactly two writable APIC links. Never infer
// writable routing from an arbitrary firmware path or enable it implicitly.
static bool
pci_update_q35_fixture(IOService *platform)
{
	if (!platform || !gCompleteIrqPreflight || !gIntxProvenanceValid || !gIntxCount)
		return false;
	// The scanner calls into the AML interpreter synchronously. Keep the
	// complete route snapshots off the small kernel thread stack.
	struct Workspace {
		PearPciLinkChange changes[2];
		PearPciIrqRequest routes[256];
		PciRouteAssignment before[256], after[256];
	};
	struct OwnedWorkspace {
		Workspace *p;
		~OwnedWorkspace() { if (p) IOFree(p, sizeof(*p)); }
	} workspace = {static_cast<Workspace *>(IOMallocZero(sizeof(Workspace)))};
	if (!workspace.p) return false;
	const char *names[2] = {"\\_SB_.AL29", "\\_SB_.AL28"};
	auto *changes = workspace.p->changes;
	auto *routes = workspace.p->routes;
	auto *before = workspace.p->before;
	auto *after = workspace.p->after;
	bool found[2] = {};
	for (unsigned i = 0; i < gIntxCount; ++i) {
		const auto &route = gIntxRoutes[i];
		before[i] = after[i] = {route.gsi, route.flags};
		routes[i] = {route.gsi, route.flags};
		for (unsigned j = 0; j < 2; ++j) {
			if (strcmp(route.link, names[j])) continue;
			if (route.sourceIndex != 0 || route.gsi != 16 || route.flags > 7 ||
			    !(route.flags & 1)) return false;
			if (!found[j]) {
				memcpy(changes[j].source, route.link, sizeof(route.link));
				changes[j].before = routes[i];
				changes[j].after = {17 + j, route.flags};
				found[j] = true;
			} else if (changes[j].before.flags != route.flags) return false;
			after[i] = {17 + j, route.flags};
		}
	}
	if (!found[0] || !found[1] || !pci_update_intx_routes(before, after, gIntxCount, false))
		return false;
	PearPciLinkUpdate request = {routes, gIntxCount, changes, 2, true, pci_q35_rcba};
	if (platform->callPlatformFunction("PearUpdatePCILinks", false, &request,
	    nullptr, nullptr, nullptr) != kIOReturnSuccess) return false;
	for (unsigned i = 0; i < gIntxCount; ++i)
		if (routes[i].gsi != after[i].gsi || routes[i].flags != after[i].flags)
			return false;
	// No nubs or other scanner readers exist yet. The dry run above makes
	// this non-failing unless the platform violated its synchronous contract.
	return pci_update_intx_routes(before, after, gIntxCount);
}

// Publish only routes accepted by the shared kernel IRQ allocator. Keep
// rejected entries in the table: a denied exact match must never swizzle
// into a different route. The synchronous batch completes before matching.
static void
pci_reserve_intx_routes(bool quiescent)
{
	if (!gIntxCount) return;
	struct Request { uint32_t gsi, flags; } batch[256];
	for (unsigned i = 0; i < gIntxCount; ++i)
		batch[i] = {gIntxRoutes[i].gsi, gIntxRoutes[i].flags};
	IOService *platform = IOService::getPlatform();
	bool ok = quiescent && platform && platform->callPlatformFunction("PearReservePCIRoutes", false,
	    batch, (void *)(uintptr_t)gIntxCount, (void *)(uintptr_t)gCompleteIrqPreflight,
	    (void *)pci_ich9_pirq) == kIOReturnSuccess;
	unsigned accepted = 0;
	for (unsigned i = 0; i < gIntxCount; ++i) {
		auto &r = gIntxRoutes[i];
		if (ok && batch[i].gsi == r.gsi && batch[i].flags == r.flags) ++accepted;
		else r.flags = 0xff;
	}
	printf("pearos-pci: kernel reserved %u/%u AML INTx routes\n", accepted, gIntxCount);
}

static void
pci_map_ecam()
{
	IORegistryEntry *chosen = IORegistryEntry::fromPath("IODeviceTree:/chosen");
	if (!chosen) {
		printf("pearos-pci: device tree /chosen is not available; using mechanism 1\n");
		return;
	}
	(void)pci_load_root_resources(chosen);
	pci_load_intx_routes(chosen);
	OSData *data = OSDynamicCast(OSData, chosen->getProperty("pearOS,pci-mcfg"));
	if (!data || data->getLength() == 0 || data->getLength() % 16 != 0 ||
	    data->getLength() / 16 > sizeof(gEcamWindows) / sizeof(gEcamWindows[0])) {
		chosen->release();
		printf("pearos-pci: no valid MCFG handoff; using mechanism 1\n");
		return;
	}

	const uint8_t *records = (const uint8_t *)data->getBytesNoCopy();
	for (unsigned offset = 0; offset < data->getLength(); offset += 16) {
		const uint64_t base = read_le64(records + offset);
		const uint16_t segment = read_le16(records + offset + 8);
		const uint8_t startBus = records[offset + 10], endBus = records[offset + 11];
		const uint64_t startOffset = (uint64_t)startBus << 20;
		const uint64_t endOffset = ((uint64_t)endBus + 1) << 20;
		if (!base || (base & 0xFFFFF) || startBus > endBus ||
		    base > UINT64_MAX - endOffset) continue;
		const uint64_t physical = base + startOffset;
		const uint64_t length = endOffset - startOffset;
		bool conflict = false;
		for (unsigned i = 0; i < gEcamCount; ++i) {
			const auto &w = gEcamWindows[i];
			if ((w.segment == segment && startBus <= w.endBus && w.startBus <= endBus) ||
			    (physical < w.physical + w.length && w.physical < physical + length)) {
				conflict = true;
				break;
			}
		}
		if (conflict) continue;
		IODeviceMemory *descriptor = IODeviceMemory::withRange(physical, length);
		if (!descriptor) continue;
		IOMemoryMap *mapping = descriptor->map(kIOMapInhibitCache);
		if (!mapping || !mapping->getVirtualAddress()) {
			if (mapping) mapping->release();
			descriptor->release();
			continue;
		}
		gEcamWindows[gEcamCount++] = {segment, startBus, endBus, physical, length,
		    descriptor, mapping};
		printf("pearos-pci: ECAM mapped at physical 0x%016llx buses %u-%u segment %u\n",
		    (unsigned long long)physical, (unsigned)startBus, (unsigned)endBus,
		    (unsigned)segment);
	}
	chosen->release();
}

static void
pci_log_assigned_resources(uint16_t segment, uint8_t bus, uint8_t device, uint8_t function,
    uint32_t headerReg, uint8_t classCode, uint8_t subclass)
{
	const uint8_t headerType = (uint8_t)(headerReg >> 16) & 0x7F;
	const uint32_t barCount = headerType == 0 ? 6 : headerType == 1 ? 2 : 0;

	for (uint32_t index = 0; index < barCount; ++index) {
		const uint8_t offset = (uint8_t)(0x10 + index * 4);
		const uint32_t low = pci_read(segment, bus, device, function, offset);
		if (low == 0 || low == 0xFFFFFFFFU) {
			continue;
		}
		if (low & 1) {
			const uint32_t base = low & ~3U;
			printf("pearos-pci: BAR%u I/O base 0x%08x\n",
			    (unsigned)index, (unsigned)base);
			pci_log_bar_window(segment, bus, index, 1, base);
			continue;
		}

		const uint32_t type = (low >> 1) & 3;
		uint64_t base = low & ~0xFULL;
		if (type == 2 && index + 1 < barCount) {
			const uint32_t high = pci_read(segment, bus, device, function,
			    (uint8_t)(offset + 4));
			base |= (uint64_t)high << 32;
			printf("pearos-pci: BAR%u 64-bit MMIO base 0x%016llx%s\n",
			    (unsigned)index, (unsigned long long)base,
			    (low & 8) ? " prefetchable" : "");
			pci_log_bar_window(segment, bus, index, 0, base);
			++index;
		} else {
			printf("pearos-pci: BAR%u 32-bit MMIO base 0x%08x%s\n",
			    (unsigned)index, (unsigned)(uint32_t)base,
			    (low & 8) ? " prefetchable" : "");
			pci_log_bar_window(segment, bus, index, 0, base);
		}
	}

	if (classCode == 0x06 && subclass == 0x04) {
		const uint32_t buses = pci_read(segment, bus, device, function, 0x18);
		const uint8_t secondary = (uint8_t)(buses >> 8);
		const uint8_t subordinate = (uint8_t)(buses >> 16);
		printf("pearos-pci: bridge buses primary=%u secondary=%u subordinate=%u\n",
		    (unsigned)(uint8_t)buses, (unsigned)secondary,
		    (unsigned)subordinate);
	}
}

static bool
pci_publish_device(uint16_t segment, uint8_t bus, uint8_t device, uint8_t function,
    uint32_t id, uint32_t classReg, uint32_t headerReg,
    const PciBarInfo *bars, const PciInterruptInfo *interruptInfo, const IntxRoute *route,
    PearPCIDevice **live = NULL)
{
	IOService *parent = IOService::getServiceRoot();
	if (!parent) {
		printf("pearos-pci: service root unavailable; cannot publish PCI nubs\n");
		return false;
	}

	OSObject *object = OSMetaClass::allocClassWithName("PearPCIDevice");
	PearPCIDevice *nub = OSDynamicCast(PearPCIDevice, object);
	if (!nub) {
		if (object) {
			object->release();
		}
		printf("pearos-pci: failed to allocate PCI device nub\n");
		return false;
	}
	if (!nub->init()) {
		nub->release();
		return false;
	}
	nub->setLocation(segment, bus, device, function);
	nub->setRequester(interruptInfo->requesterValid, interruptInfo->source,
	    interruptInfo->sourceType, interruptInfo->requesterAncestors);

	const uint16_t vendor = (uint16_t)id;
	const uint16_t product = (uint16_t)(id >> 16);
	const uint8_t classCode = (uint8_t)(classReg >> 24);
	const uint8_t subclass = (uint8_t)(classReg >> 16);
	const uint8_t programmingInterface = (uint8_t)(classReg >> 8);
	const uint8_t revision = (uint8_t)classReg;
	const uint8_t headerType = (uint8_t)(headerReg >> 16) & 0x7F;
	const uint32_t barCount = headerType == 0 ? 6 : headerType == 1 ? 2 : 0;
	const uint64_t location = ((uint64_t)segment << 24) | ((uint64_t)bus << 16) |
	    ((uint64_t)device << 8) | function;

	bool propertiesSet =
	    nub->setProperty("vendor-id", vendor, 16) &&
	    nub->setProperty("device-id", product, 16) &&
	    nub->setProperty("class-code", classCode, 8) &&
	    nub->setProperty("subclass", subclass, 8) &&
	    nub->setProperty("programming-interface", programmingInterface, 8) &&
	    nub->setProperty("revision-id", revision, 8) &&
	    nub->setProperty("header-type", headerType, 8) &&
	    nub->setProperty("pci-location", location, 64) &&
	    nub->setProperty("pci-segment", segment, 16) &&
	    nub->setProperty("pci-bus", bus, 8) &&
	    nub->setProperty("pci-device", device, 8) &&
	    nub->setProperty("pci-function", function, 8) &&
	    nub->setProperty("pci-interrupt-line", interruptInfo->line, 8) &&
	    nub->setProperty("pci-interrupt-pin", interruptInfo->pin, 8);
	if (route) {
		propertiesSet = propertiesSet &&
		    nub->setProperty("pci-intx-gsi", route->gsi, 32) &&
		    nub->setProperty("pci-intx-flags", route->flags, 8);
		if (route->link[0])
			propertiesSet = propertiesSet &&
			    nub->setProperty("pci-intx-link", route->link) &&
			    nub->setProperty("pci-intx-source-index", route->sourceIndex, 32);
		printf("pearos-pci: INTx route %02x:%02x.%x pin=%u GSI=%u flags=%u\n",
		    (unsigned)bus, (unsigned)device, (unsigned)function,
		    (unsigned)interruptInfo->pin, (unsigned)route->gsi, (unsigned)route->flags);
	}
	if (interruptInfo->msiOffset != 0) {
		nub->setMSIResource(interruptInfo->msiOffset);
		propertiesSet = propertiesSet &&
		    nub->setProperty("pci-msi-capability-offset",
		        interruptInfo->msiOffset, 8);
	}
	if (interruptInfo->msixOffset != 0) {
		nub->setMSIXResource(interruptInfo->msixOffset,
		    bars[interruptInfo->msixTableBar].memoryIndex,
		    interruptInfo->msixTableOffset, interruptInfo->msixVectorCount);
		propertiesSet = propertiesSet &&
		    nub->setProperty("pci-msix-capability-offset",
		        interruptInfo->msixOffset, 8) &&
		    nub->setProperty("pci-msix-vector-count",
		        interruptInfo->msixVectorCount, 16) &&
		    nub->setProperty("pci-msix-table-bar",
		        interruptInfo->msixTableBar, 8) &&
		    nub->setProperty("pci-msix-table-offset",
		        interruptInfo->msixTableOffset, 32) &&
		    nub->setProperty("pci-msix-pba-bar",
		        interruptInfo->msixPbaBar, 8) &&
		    nub->setProperty("pci-msix-pba-offset",
		        interruptInfo->msixPbaOffset, 32) &&
		    nub->setProperty("pci-msix-table-host-address",
		        interruptInfo->msixTableHostAddress, 64) &&
		    nub->setProperty("pci-msix-pba-host-address",
		        interruptInfo->msixPbaHostAddress, 64);
	}
	static const char *barBaseKeys[6] = {
		"bar0-base", "bar1-base", "bar2-base",
		"bar3-base", "bar4-base", "bar5-base"
	};
	static const char *barSizeKeys[6] = {
		"bar0-size", "bar1-size", "bar2-size",
		"bar3-size", "bar4-size", "bar5-size"
	};
	static const char *barKindKeys[6] = {
		"bar0-kind", "bar1-kind", "bar2-kind",
		"bar3-kind", "bar4-kind", "bar5-kind"
	};
	static const char *barHostBaseKeys[6] = {
		"bar0-host-base", "bar1-host-base", "bar2-host-base",
		"bar3-host-base", "bar4-host-base", "bar5-host-base"
	};
	static const char *barMemoryIndexKeys[6] = {
		"bar0-memory-index", "bar1-memory-index", "bar2-memory-index",
		"bar3-memory-index", "bar4-memory-index", "bar5-memory-index"
	};
	bool barsSet = propertiesSet;
	uint32_t memoryCount = 0;
	for (uint32_t index = 0; index < barCount; ++index) {
		if (!bars[index].valid) {
			continue;
		}
		barsSet = barsSet &&
		    nub->setProperty(barBaseKeys[index], bars[index].base, 64) &&
		    nub->setProperty(barSizeKeys[index], bars[index].size, 64) &&
		    nub->setProperty(barKindKeys[index], bars[index].kind, 8);
		if (bars[index].kind == 0) {
			barsSet = barsSet &&
			    nub->setProperty(barHostBaseKeys[index],
			        bars[index].hostAddress, 64) &&
			    nub->setProperty(barMemoryIndexKeys[index],
			        bars[index].memoryIndex, 8);
			++memoryCount;
		}
		if ((bars[index].flags & 8) != 0) {
			barsSet = barsSet &&
			    nub->setProperty("prefetchable-bar-mask",
			        1U << index, 32);
		}
	}

	OSArray *deviceMemory = memoryCount ? OSArray::withCapacity(memoryCount) : NULL;
	if (memoryCount != 0 && !deviceMemory) {
		barsSet = false;
	}
	for (uint32_t index = 0; barsSet && index < barCount; ++index) {
		if (!bars[index].valid || bars[index].kind != 0) {
			continue;
		}
		IODeviceMemory *memory =
		    IODeviceMemory::withRange(bars[index].hostAddress, bars[index].size);
		if (!memory) {
			barsSet = false;
			break;
		}
		const bool added = deviceMemory->setObject(memory);
		memory->release();
		barsSet = added;
	}
	if (deviceMemory) {
		if (barsSet) {
			nub->setDeviceMemory(deviceMemory);
		}
		deviceMemory->release();
	}
	if (barsSet && nub->getDeviceMemoryCount() != memoryCount) {
		barsSet = false;
	}
	uint32_t configId = 0;
	if (barsSet &&
	    (nub->callPlatformFunction("PearPCIReadConfigDword", false,
	        (void *)(uintptr_t)0, &configId, NULL, NULL) != kIOReturnSuccess ||
	    configId != id)) {
		barsSet = false;
	}
	if (!barsSet || !nub->attach(parent) || !nub->start(parent)) {
		nub->release();
		printf("pearos-pci: could not attach PCI nub %02x:%02x.%x\n",
		    (unsigned)bus, (unsigned)device, (unsigned)function);
		return false;
	}
#ifndef PEAR_PCI_HOST_TEST
	if (live) {
		// Finish matching before another SCI can request removal.
		nub->registerService(kIOServiceSynchronous);
		nub->retain();
		*live = nub;
	} else
#endif
	nub->registerService();
	printf("pearos-pci: nub config read verified for %02x:%02x.%x\n",
	    (unsigned)bus, (unsigned)device, (unsigned)function);
	printf("pearos-pci: nub %02x:%02x.%x exposes %u MMIO resources\n",
	    (unsigned)bus, (unsigned)device, (unsigned)function,
	    (unsigned)nub->getDeviceMemoryCount());
	printf("pearos-pci: published IOService nub %02x:%02x.%x %04x:%04x\n",
	    (unsigned)bus, (unsigned)device, (unsigned)function,
	    (unsigned)vendor, (unsigned)product);
	nub->release();
	return true;
}

#ifndef PEAR_PCI_HOST_TEST
#include "testdev.h"
#include "hotplug_bars.h"
#include "hotplug.h"
#endif

/*
 * The booter extension kmod entry is guaranteed to run; relying on the
 * catalogue to match an IOKit personality here proved unreliable on this
 * bare-kernel startup path. The scanner is the temporary exclusive owner of
 * config space during enumeration and BAR sizing; it publishes device nubs
 * only after each function has been restored.
 */
static bool
pci_scan_root(uint16_t segment, uint8_t firstBus, uint8_t lastBus, bool prepareOnly = false)
{
	bool quiescent = true;
	uint32_t functions = 0;
	uint32_t bridges = 0;
	uint32_t busesVisited = 0;
	uint8_t busQueue[256];
	bool visited[256] = {};
	BridgeParent parents[256] = {};
#ifndef PEAR_PCI_HOST_TEST
	auto *root = prepareOnly ? nullptr : pci_hotplug_root(segment, firstBus, lastBus);
#endif
	uint32_t queueHead = 0;
	uint32_t queueTail = 0;

	visited[firstBus] = true;
	busQueue[queueTail++] = firstBus;
	printf("pearos-pci: PCI scan begin; root enumerator owns config access segment %u buses %u-%u\n",
	    (unsigned)segment, (unsigned)firstBus, (unsigned)lastBus);

	while (queueHead < queueTail) {
		const uint8_t b = busQueue[queueHead++];
		++busesVisited;
		for (uint32_t device = 0; device < 32; ++device) {
			const uint8_t d = (uint8_t)device;
			const uint32_t id0 = pci_read(segment, b, d, 0, 0);
			if (!pci_function_present(id0)) {
				continue;
			}
			const uint32_t header0 = pci_read(segment, b, d, 0, 0x0C);
			const uint32_t lastFunction = (header0 & 0x00800000U) ? 7 : 0;
			for (uint32_t function = 0; function <= lastFunction; ++function) {
				const uint8_t f = (uint8_t)function;
				const uint32_t id = function == 0 ? id0 : pci_read(segment, b, d, f, 0);
				if (!pci_function_present(id)) {
					continue;
				}
#ifndef PEAR_PCI_HOST_TEST
				if (root) {
					root->bootSlots[b] |= 1U << d;
					root->bootFunctions[b][d] |= 1U << f;
				}
#endif
				const uint32_t classReg = pci_read(segment, b, d, f, 0x08);
				const uint32_t headerReg = pci_read(segment, b, d, f, 0x0C);
				const uint8_t classCode = (uint8_t)(classReg >> 24);
				const uint8_t subclass = (uint8_t)(classReg >> 16);
				++functions;
				if (classCode == 0x06 && subclass == 0x04) {
					++bridges;
					const uint32_t buses = pci_read(segment, b, d, f, 0x18);
					const uint8_t secondary = (uint8_t)(buses >> 8);
					const uint8_t subordinate = (uint8_t)(buses >> 16);
					if ((uint8_t)buses == b && secondary > b && subordinate >= secondary &&
					    subordinate <= lastBus && !visited[secondary]) {
						visited[secondary] = true;
						parents[secondary] = {b, d, f, true};
						busQueue[queueTail++] = secondary;
					} else if (secondary && subordinate >= secondary) {
						// Do not claim a complete preflight when a configured
						// bridge cannot be traversed unambiguously.
						quiescent = false;
					}
				}
				if (prepareOnly) {
					if (!pci_disable_bus_master(segment, b, d, f)) quiescent = false;
					continue;
				}
				printf("pearos-pci: %02x:%02x.%x %04x:%04x class %02x:%02x\n",
				    (unsigned)b, (unsigned)d, (unsigned)f,
				    (unsigned)(uint16_t)id, (unsigned)(uint16_t)(id >> 16),
				    (unsigned)classCode, (unsigned)subclass);
				pci_disable_bus_master(segment, b, d, f);
				PciBarInfo bars[6] = {};
				pci_size_assigned_bars(segment, b, d, f, headerReg, bars);
				PciInterruptInfo interruptInfo =
				    pci_read_interrupt_info(segment, b, d, f,
				        (uint8_t)(headerReg >> 16) & 0x7F, bars);
				pci_requester_path(interruptInfo, segment, b, d, f, parents, firstBus);
				printf("pearos-pci: interrupt metadata %02x:%02x.%x line=%u pin=%u MSI=%u MSI-X=%u/%u\n",
				    (unsigned)b, (unsigned)d, (unsigned)f,
				    (unsigned)interruptInfo.line,
				    (unsigned)interruptInfo.pin,
				    (unsigned)interruptInfo.msiOffset,
				    (unsigned)interruptInfo.msixOffset,
				    (unsigned)interruptInfo.msixVectorCount);
				(void)pci_publish_device(segment, b, d, f, id, classReg,
				    headerReg, bars, &interruptInfo,
				    pci_intx_route(segment, b, d, f, interruptInfo.pin, parents));
				pci_log_assigned_resources(segment, b, d, f, headerReg,
				    classCode, subclass);
			}
		}
	}
#ifndef PEAR_PCI_HOST_TEST
	if (root) memcpy(root->parents, parents, sizeof(parents));
#endif
	if (prepareOnly)
		printf("pearos-pci: pre-publication IRQ source preflight %s segment %u (%u functions)\n",
		    quiescent ? "passed" : "refused", (unsigned)segment, (unsigned)functions);
	else printf("pearos-pci: PCI scan complete: %u functions, %u bridges, %u buses\n",
	    (unsigned)functions, (unsigned)bridges, (unsigned)busesVisited);
	return quiescent;
}

// Enumerate the same validated roots in both phases. No nub is published
// during preflight, so no driver can enable INTx between masking and the
// kernel reservation call.
static bool
pci_scan_roots(bool prepareOnly)
{
	bool scanned = false, quiescent = true;
	if (prepareOnly) gCompleteIrqPreflight = true;
	for (uint32_t i = 0; i < gRootResourceCount; ++i) {
		const auto &root = gRootResources[i];
		if (root.kind != 2) continue;
		if (root.segment != 0 && !pci_ecam_address(root.segment, root.rootStartBus, 0, 0, 0)) {
			printf("pearos-pci: no ECAM for segment %u root bus %u\n",
			    (unsigned)root.segment, (unsigned)root.rootStartBus);
			// Do not authorize a route for an inaccessible root. The
			// kernel rejects any other entry sharing that denied GSI.
			// Existing assignments on accessible roots can still be
			// reserved; a future global link update must require all roots.
			if (prepareOnly) {
				gCompleteIrqPreflight = false;
				for (unsigned j = 0; j < gIntxCount; ++j) {
					auto &r = gIntxRoutes[j];
					if (r.segment == root.segment && r.bus >= root.rootStartBus &&
					    r.bus <= root.rootEndBus) r.flags = 0xff;
				}
			}
			continue;
		}
		if (!pci_scan_root(root.segment, root.rootStartBus, root.rootEndBus, prepareOnly))
			quiescent = false;
		scanned = true;
	}
	if (prepareOnly) gCompleteIrqPreflight &= scanned && quiescent;
	if (!scanned && gRootResourceCount == 0) {
		// Read-only root discovery may still publish config-only devices,
		// but cannot authorize a complete firmware link transaction.
		if (!prepareOnly) pci_scan_root(0, 0, 255);
		return false;
	}
	return scanned && quiescent;
}

#ifndef PEAR_PCI_HOST_TEST
// The PCI kmod can load before PearPlatformExpert::start() has discovered
// IOAPICs or enabled VT-d. Keep device nubs unpublished until the platform's
// readiness gate opens, so INTx reservations and AML callbacks cannot be lost.
static void
pci_scan_worker(void *context, wait_result_t)
{
	IOService *platform = nullptr;
	for (;;) {
		platform = IOService::getPlatform();
		IOReturn result = platform ? platform->callPlatformFunction(
		    "PearPlatformReady", false, nullptr, nullptr, nullptr, nullptr) :
		    kIOReturnNotReady;
		if (result == kIOReturnSuccess) break;
		if (result != kIOReturnNotReady) {
			printf("pearos-pci: platform readiness check failed (0x%x)\n",
			    (unsigned)result);
			thread_terminate(current_thread());
			return;
		}
		IOSleep(10);
	}

	unsigned q35Fixture = (unsigned)(uintptr_t)context;
	if (gIntxCount) {
		bool quiescent = pci_scan_roots(true);
		if (q35Fixture) {
			if (!quiescent || !pci_update_q35_fixture(platform)) {
				printf("pearos-pci: Q35 link transaction failed; PCI sources remain masked\n");
				thread_terminate(current_thread());
				return;
			}
		} else {
			pci_reserve_intx_routes(quiescent);
		}
	} else if (q35Fixture) {
		printf("pearos-pci: Q35 link fixture requires AML INTx routes\n");
		thread_terminate(current_thread());
		return;
	}

	(void)pci_scan_roots(false);
	if (gHotplugRoots) {
		IOReturn result = platform->callPlatformFunction("PearRegisterPCIHotplug", false,
		    (void *)pci_hotplug_event, (void *)pci_aml_config_read, nullptr, nullptr);
		if (result != kIOReturnSuccess) {
			printf("pearos-pci: hotplug registration failed (0x%x)\n",
			    (unsigned)result);
		}
	}
	thread_terminate(current_thread());
}
#endif

static kern_return_t
pear_pci_scan_start(kmod_info_t *ki, void *data)
{
	printf("pearos-pci: PCI scan kext loaded (id %u)\n", ki->id);
	gPciConfigLock = IOLockAlloc();
	if (!gPciConfigLock) {
		printf("pearos-pci: cannot allocate PCI configuration lock\n");
		return KERN_RESOURCE_SHORTAGE;
	}
	pci_map_ecam();
	unsigned q35Fixture = 0;
#ifndef PEAR_PCI_HOST_TEST
	PE_parse_boot_argn("pear_q35_apic_link_test", &q35Fixture, sizeof(q35Fixture));
	thread_t worker;
	if (kernel_thread_start(pci_scan_worker, (void *)(uintptr_t)q35Fixture,
	    &worker) != KERN_SUCCESS) {
		printf("pearos-pci: could not start the deferred PCI scanner\n");
		return KERN_RESOURCE_SHORTAGE;
	}
	thread_deallocate(worker);
#else
	// The host fixture has no asynchronous platform service; preserve its
	// synchronous fake-IOKit path while exercising the same scan phases.
	if (gIntxCount) {
		bool quiescent = pci_scan_roots(true);
		if (q35Fixture) {
			if (!quiescent || !pci_update_q35_fixture(IOService::getPlatform())) {
				printf("pearos-pci: Q35 link transaction failed; PCI sources remain masked\n");
				return KERN_FAILURE;
			}
		} else {
			pci_reserve_intx_routes(quiescent);
		}
	} else if (q35Fixture) {
		return KERN_FAILURE;
	}
	(void)pci_scan_roots(false);
#endif
	return KERN_SUCCESS;
}

static kern_return_t
pear_pci_scan_stop(kmod_info_t *ki, void *data)
{
	// Published nubs can continue to issue config accesses; unloading this
	// boot-time provider is unsupported until explicit detach is implemented.
	printf("pearos-pci: PCI provider remains active (id %u)\n", ki->id);
	return KERN_FAILURE;
}

KMOD_EXPLICIT_DECL(pear_pci_scan, "0.1.0",
    pear_pci_scan_start, pear_pci_scan_stop);
