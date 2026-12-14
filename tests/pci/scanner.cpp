// SPDX-License-Identifier: MIT
// Model only the IOKit boundary. The actual kmod handles firmware decoding,
// bridge traversal, BAR sizing, swizzling, publication and provider calls.
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <map>
#include <memory>
#include <string>
#include <vector>

#define PEAR_PCI_HOST_TEST
#define OSDeclareDefaultStructors(...)
#define OSDefineMetaClassAndStructors(...)
#define OSDynamicCast(T, obj) dynamic_cast<T *>(obj)
#define KMOD_EXPLICIT_DECL(...)
using IOReturn = int;
using kern_return_t = int;
enum { kIOReturnSuccess, kIOReturnUnsupported, kIOReturnBusy, kIOReturnBadArgument,
    kIOReturnNoResources, kIOReturnIOError, kIOReturnNotOpen, kIOMapInhibitCache };
enum { KERN_SUCCESS, KERN_FAILURE, KERN_RESOURCE_SHORTAGE };
struct kmod_info_t { unsigned id; };
using IOLock = bool;
static IOLock *IOLockAlloc() { static bool held; return &held; }
static void IOLockLock(bool *held) { assert(!*held); *held = true; }
static void IOLockUnlock(bool *held) { assert(*held); *held = false; }

struct OSObject {
	virtual ~OSObject() = default;
	void retain() {}
	void release() {}
};
// Boot-lifetime objects are reclaimed together at test exit.
template<class T> T *make() {
	static std::vector<std::unique_ptr<T>> objects;
	objects.emplace_back(std::make_unique<T>());
	return objects.back().get();
}
struct OSMetaClass { static OSObject *allocClassWithName(const char *); };
struct OSNumber : OSObject {
	uint64_t value;
	uint32_t unsigned32BitValue() { return value; }
	uint8_t unsigned8BitValue() { return value; }
};
struct OSData : OSObject {
	std::vector<char> bytes;
	unsigned getLength() { return bytes.size(); }
	const void *getBytesNoCopy() { return bytes.data(); }
};
struct IORegistryEntry : OSObject {
	std::map<std::string, OSObject *> properties;
	static IORegistryEntry *fromPath(const char *path) {
		assert(!strcmp(path, "IODeviceTree:/chosen"));
		static IORegistryEntry chosen;
		return &chosen;
	}
	OSObject *getProperty(const char *key) { return properties[key]; }
	bool setProperty(const char *key, uint64_t value, unsigned width) {
		assert(width == 64 || value < (1ULL << width));
		auto *number = make<OSNumber>();
		number->value = value;
		properties[key] = number;
		return true;
	}
	uint64_t number(const char *key) {
		return dynamic_cast<OSNumber &>(*properties.at(key)).value;
	}
};
struct IOMemoryMap : OSObject {
	uint32_t words[0x200000 / 4];
	uintptr_t getVirtualAddress() { return reinterpret_cast<uintptr_t>(words); }
	unsigned getLength() { return sizeof(words); }
};
static IOMemoryMap ecam[2];
struct IODeviceMemory : OSObject {
	uint64_t base, size;
	static IODeviceMemory *withRange(uint64_t base, uint64_t size) {
		auto *memory = make<IODeviceMemory>();
		memory->base = base;
		memory->size = size;
		return memory;
	}
	IOMemoryMap *map(int flags) {
		assert(flags == kIOMapInhibitCache && size == 0x200000);
		// MCFG bases correspond to bus zero, not the first mapped bus.
		assert(base == 0xe4000000 || base == 0xf4000000);
		return &ecam[base == 0xf4000000];
	}
};
struct OSArray : OSObject {
	std::vector<IODeviceMemory *> entries;
	static OSArray *withCapacity(unsigned) { return make<OSArray>(); }
	bool setObject(IODeviceMemory *m) { entries.push_back(m); return true; }
};
struct IOService : IORegistryEntry {
	static inline std::vector<IOService *> published;
	OSArray *memory = nullptr;
	static IOService *getServiceRoot() { static IOService root; return &root; }
	IOService *getPlatform() { return getServiceRoot(); }
	virtual IOReturn callPlatformFunction(const char *, bool, void *, void *, void *, void *) {
		return kIOReturnUnsupported;
	}
	IOMemoryMap *mapDeviceMemoryWithIndex(unsigned, int) { return nullptr; }
	void setDeviceMemory(OSArray *array) { memory = array; }
	unsigned getDeviceMemoryCount() { return memory ? memory->entries.size() : 0; }
	bool init() { return true; }
	bool attach(IOService *) { return true; }
	virtual bool start(IOService *) { return true; }
	void registerService() { published.push_back(this); }
};

#include "../../src/kexts/pear_pci_scan/pci_scan.cpp"

OSObject *OSMetaClass::allocClassWithName(const char *name) {
	assert(!strcmp(name, "PearPCIDevice"));
	return make<PearPCIDevice>();
}

int main(int argc, char **argv) {
	assert(argc == 2);
	std::ifstream input(argv[1], std::ios::binary);
	auto load = [&](const char *key, unsigned size) {
		auto *data = make<OSData>();
		data->bytes.resize(size);
		input.read(data->bytes.data(), size);
		assert(input);
		IORegistryEntry::fromPath("IODeviceTree:/chosen")->properties[key] = data;
	};
	load("pearOS,pci-mcfg", 32);
	load("pearOS,pci-root-resources", 288);
	load("pearOS,pci-intx-routes", 36);
	assert(input.peek() == EOF);

	constexpr unsigned endpoint = (0x100000 + (3 << 15)) / 4;
	for (unsigned i = 0; i < 2; ++i) {
		auto *bridge = ecam[i].words + (1 << 15) / 4;
		bridge[0] = 0x10001234;
		bridge[1] = 7; // Forward I/O and MMIO even without bridge-local BARs.
		bridge[2] = 0x06040000;
		bridge[3] = 1 << 16;
		bridge[6] = 0x414140;
		auto *device = ecam[i].words + endpoint;
		device[0] = 0x20001234 + (i << 16);
		device[1] = 0x80000006;
		// RAM reads all ones during sizing: a minimal 16-byte MMIO BAR.
		device[4] = 0x80001000;
		device[0x3c / 4] = 1 << 8;
	}
	kmod_info_t module{1};
	assert(pear_pci_scan_start(&module, nullptr) == KERN_SUCCESS);
	assert(IOService::published.size() == 4);
	assert(gEcamCount == 2 && gClaimedRangeCount == 2);
	for (unsigned i = 0; i < 2; ++i) {
		auto *nub = IOService::published[2 * i + 1];
		const uint64_t segment = i ? 0x1234 : 0;
		const uint64_t host = 0x80001000ULL + (uint64_t(i) << 32);
		assert(nub->number("pci-segment") == segment);
		assert(nub->number("pci-location") == ((segment << 24) | 0x410300));
		assert(nub->number("device-id") == 0x2000 + i);
		assert(nub->number("pci-intx-gsi") == 20 + i);
		assert(nub->number("bar0-host-base") == host);
		assert(nub->memory->entries.at(0)->base == host);
		assert(ecam[i].words[endpoint + 4] == 0x80001000);
		// Preserve status and decode; mask INTx and clear inherited DMA.
		assert(ecam[i].words[endpoint + 1] == 0x80000402);
		assert(ecam[i].words[(1 << 15) / 4 + 1] == 0x403);
	}
	auto *nub = IOService::published.back();
	assert(nub->callPlatformFunction("PearPCIUpdateCommand", false,
	    (void *)4, nullptr, nullptr, nullptr) == kIOReturnSuccess);
	assert(ecam[0].words[endpoint + 1] == 0x80000402);
	assert(ecam[1].words[endpoint + 1] == 0x80000406);
	assert(pci_read(0x1334, 65, 3, 0, 0) == UINT32_MAX);
	pci_write_unlocked(0x1334, 65, 3, 0, 4, 0);
	assert(ecam[1].words[endpoint + 1] == 0x80000406);
	// Exercise the remapping requester path against the production config
	// reader. The same two-bus fixture now represents root bus 0 and bus 1.
	gEcamWindows[0].startBus = 0;
	gEcamWindows[0].endBus = 1;
	auto *bridge = ecam[0].words + (1 << 15) / 4;
	auto *device = ecam[0].words + endpoint;
	bridge[1] |= 1U << 20;
	bridge[0x34 / 4] = 0x40;
	bridge[0x40 / 4] = 0x00410010; // PCIe root port, version 1
	device[1] |= 1U << 20;
	device[0x34 / 4] = 0x40;
	device[0x40 / 4] = 0x00010010; // PCIe endpoint
	BridgeParent parents[256] = {};
	parents[1] = {0, 1, 0, true};
	PciInterruptInfo route = {};
	pci_requester_path(route, 0, 1, 3, 0, parents);
	assert(route.exactRequester && route.rootBridge == 8);
	bridge[0x40 / 4] = 0x00710010; // PCIe-to-PCI bridge aliases requester IDs
	pci_requester_path(route, 0, 1, 3, 0, parents);
	assert(!route.exactRequester);
	bridge[0x40 / 4] = 0x00414010; // Cyclic capabilities must fail closed.
	pci_requester_path(route, 0, 1, 3, 0, parents);
	assert(!route.exactRequester);
	assert(pear_pci_scan_stop(&module, nullptr) == KERN_FAILURE);
}
