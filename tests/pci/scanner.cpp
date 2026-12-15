// SPDX-License-Identifier: MIT
// Model only the IOKit boundary. The actual kmod handles firmware decoding,
// bridge traversal, BAR sizing, swizzling, publication and provider calls.
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <map>
#include <memory>
#include <string>
#include <vector>

#include "../../xnu/iokit/Kernel/PearPciIrqReservation.h"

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
static void *IOMallocZero(size_t size) { return calloc(1, size); }
static void IOFree(void *memory, size_t) { free(memory); }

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
struct OSString : OSObject { std::string value; };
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
	bool setProperty(const char *key, const char *value) {
		auto *s = make<OSString>();
		s->value = value;
		properties[key] = s;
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
static IOMemoryMap rcbaMap;
struct IODeviceMemory : OSObject {
	uint64_t base, size;
	static IODeviceMemory *withRange(uint64_t base, uint64_t size) {
		auto *memory = make<IODeviceMemory>();
		memory->base = base;
		memory->size = size;
		return memory;
	}
	IOMemoryMap *map(int flags) {
		assert(flags == kIOMapInhibitCache);
		if (base == 0xfed1c000 && size == 0x4000) return &rcbaMap;
		assert(size == 0x200000);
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
static IOReturn q35MockResult = kIOReturnSuccess;
static unsigned q35MockCalls;
static bool q35MockCorrupt;
struct IOService : IORegistryEntry {
	static inline std::vector<IOService *> published;
	OSArray *memory = nullptr;
	static IOService *getServiceRoot() { static IOService root; return &root; }
	static IOService *getPlatform() { return getServiceRoot(); }
	virtual IOReturn callPlatformFunction(const char *name, bool, void *arg, void *countArg, void *, void *) {
		if (!strcmp(name, "PearUpdatePCILinks")) {
			auto *request = static_cast<PearPciLinkUpdate *>(arg);
			assert(request && request->completePreflight && request->changeCount == 2 &&
			    request->rcba && !countArg);
			++q35MockCalls;
			if (q35MockResult != kIOReturnSuccess) return q35MockResult;
			for (unsigned i = 0; i < request->count; ++i) {
				if (request->routes[i].gsi == 16)
					request->routes[i].gsi = 17 + i;
			}
			if (q35MockCorrupt) request->routes[1].gsi = 19;
			return kIOReturnSuccess;
		}
		if (!strcmp(name, "PearReservePCIRoutes")) {
			// Both segments must be quiescent before the kernel is asked
			// to reserve routes; no endpoint may have matched a driver.
			assert(published.empty());
			for (auto &map : ecam) {
				assert((map.words[(1 << 15)/4 + 1] & 0x404) == 0x400);
				assert((map.words[(0x100000 + (3 << 15))/4 + 1] & 0x404) == 0x400);
			}
			auto *batch = static_cast<PearPciIrqRequest *>(arg);
			unsigned count = (uintptr_t)countArg;
			assert(count <= 256);
			bool permitted[256] = {};
			for (unsigned i = 0; i < count; ++i) permitted[i] = batch[i].gsi >= 16 && batch[i].gsi < 24;
			pear_pci_irq_validate_batch(batch, permitted, count);
			return kIOReturnSuccess;
		}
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
	PearPciIrqRequest requests[] = {{20,7},{21,7},{20,7},{22,3},{22,3},
	    {20,5},{21,7},{23,7},{23,7},{24,0},{25,3}};
	bool permitted[] = {true,true,true,true,true,true,true,true,false,true,true};
	pear_pci_irq_validate_batch(requests, permitted, sizeof(requests)/sizeof(requests[0]));
	for (unsigned i : {0U,2U,3U,4U,5U,7U,8U,9U})
		assert(requests[i].flags == UINT32_MAX);
	assert(requests[1].flags == 7 && requests[6].flags == 7 && requests[10].flags == 3);
	// A single AML link can feed multiple PCI functions. Stage every
	// matching route and validate unchanged routes before publication.
	PearPciIrqRequest firmware[] = {{16,7},{16,7},{16,7},{20,7}};
	uint8_t identities[4][68] = {};
	memcpy(identities[0], "\\_SB_.AL29", 10);
	memcpy(identities[1], "\\_SB_.AL29", 10);
	memcpy(identities[2], "\\_SB_.AL28", 10);
	PearPciLinkChange changes[2] = {};
	memcpy(changes[0].source, identities[0], 68);
	memcpy(changes[1].source, identities[2], 68);
	changes[0].before = changes[1].before = {16,7};
	changes[0].after = {17,7};
	changes[1].after = {18,7};
	PearPciIrqRequest staged[4] = {};
	auto stage = [&] {
		return pear_pci_irq_stage_links(firmware, &identities[0][0], 4, changes, 2, staged);
	};
	assert(stage() && staged[0].gsi == 17 && staged[1].gsi == 17 &&
	    staged[2].gsi == 18 && staged[3].gsi == 20 && firmware[0].gsi == 16);
	firmware[1].gsi = 19; // stale second user of the same link
	assert(!stage() && firmware[0].gsi == 16 && firmware[1].gsi == 19);
	firmware[1].gsi = 16;
	changes[1].after = {20,3}; // conflicts with an unchanged direct route
	assert(!stage() && firmware[2].gsi == 16);
	changes[1].after = {18,7};
	memcpy(changes[1].source, changes[0].source, 68);
	assert(!stage()); // duplicate ownership
	memcpy(changes[1].source, identities[2], 68);
	identities[2][64] = 1; // source resource index does not match
	assert(!stage());
	identities[2][64] = 0;
	assert(stage());
	// The same staged batch must be the one held until readback decides
	// whether to publish it. Failed acquisition must not create a hold.
	PearPciIrqHold linkHold;
	auto allEligible = [](uint32_t gsi) { return gsi >= 16 && gsi <= 23; };
	firmware[1].gsi = 19;
	assert(!linkHold.beginLinks(firmware, &identities[0][0], 4, changes, 2,
	    staged, allEligible) && !linkHold.active());
	firmware[1].gsi = 16;
	auto deny18 = [](uint32_t gsi) { return gsi != 18; };
	assert(!linkHold.beginLinks(firmware, &identities[0][0], 4, changes, 2,
	    staged, deny18) && !linkHold.active());
	assert(linkHold.beginLinks(firmware, &identities[0][0], 4, changes, 2,
	    staged, allEligible));
	assert(linkHold.held() && linkHold.blocks(16) && linkHold.blocks(17) &&
	    linkHold.blocks(18) && linkHold.blocks(20));
	unsigned committed = 0;
	assert(linkHold.finish(PearIrqOutcome::RolledBack,
	    [&](const PearPciIrqRequest *batch, unsigned n) {
		    assert(n == 4 && batch[0].gsi == 16 && batch[2].gsi == 16);
	    }));
	assert(committed == 0 && !linkHold.active() && !linkHold.held());
	assert(linkHold.beginLinks(firmware, &identities[0][0], 4, changes, 2,
	    staged, allEligible));
	assert(linkHold.finish(PearIrqOutcome::Committed,
	    [&](const PearPciIrqRequest *batch, unsigned n) {
		    assert(n == 4 && batch[0].gsi == 17 && batch[1].gsi == 17 &&
		        batch[2].gsi == 18 && batch[3].gsi == 20);
		    ++committed;
	    }));
	assert(committed == 1 && firmware[0].gsi == 16);
	// An uncertain hardware restore must retain the entire union and must
	// never call the publication callback or allow a subsequent batch.
	PearPciIrqHold quarantined;
	assert(quarantined.beginLinks(firmware, &identities[0][0], 4, changes, 2,
	    staged, allEligible));
	assert(quarantined.finish(PearIrqOutcome::Quarantine,
	    [&](const PearPciIrqRequest *, unsigned) { ++committed; }));
	assert(committed == 1 && quarantined.active() && !quarantined.held() && quarantined.blocks(16) &&
	    quarantined.blocks(17) && quarantined.blocks(18) && quarantined.blocks(20));
	assert(!quarantined.beginLinks(firmware, &identities[0][0], 4, changes, 2,
	    staged, allEligible));
	assert(!quarantined.finish(PearIrqOutcome::Committed,
	    [&](const PearPciIrqRequest *, unsigned) { ++committed; }));
	assert(committed == 1);
	PearPciIrqHold hold;
	PearPciIrqRequest oldRoutes[] = {{20,7},{22,3}}, newRoutes[] = {{20,3},{23,7}};
	auto eligible = [](uint32_t gsi) { return gsi >= 16 && gsi < 24; };
	unsigned publishedCount = 0;
	auto publishOld = [&](const PearPciIrqRequest *routes, unsigned n) {
		assert(n == 2 && routes[0].gsi == 20 && routes[0].flags == 7 && routes[1].gsi == 22);
		++publishedCount;
	};
	assert(hold.begin(oldRoutes,2,newRoutes,2,eligible));
	assert(hold.blocks(20) && hold.blocks(22) && hold.blocks(23) && !hold.blocks(21));
	assert(!hold.begin(oldRoutes,2,newRoutes,2,eligible));
	assert(hold.finish(PearIrqOutcome::RolledBack,publishOld));
	assert(publishedCount == 1 && !hold.blocks(22));
	assert(!hold.begin(oldRoutes,2,requests,11,eligible)); // invalid group
	assert(!hold.blocks(20));
	assert(hold.begin(oldRoutes,2,newRoutes,2,eligible));
	assert(hold.finish(PearIrqOutcome::Committed,[&](const PearPciIrqRequest *routes,unsigned n) {
		assert(n == 2 && routes[0].flags == 3 && routes[1].gsi == 23);
		++publishedCount;
	}));
	assert(publishedCount == 2 && !hold.blocks(23));
	assert(hold.begin(oldRoutes,2,newRoutes,2,eligible));
	assert(hold.finish(PearIrqOutcome::Quarantine,publishOld));
	assert(publishedCount == 2 && hold.blocks(20) && hold.blocks(22) && hold.blocks(23));
	assert(!hold.begin(oldRoutes,2,newRoutes,2,eligible));
	assert(!hold.finish(PearIrqOutcome::Committed,publishOld));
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
	load("pearOS,pci-intx-source", 204);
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
		assert(nub->number("pci-intx-source-index") == i);
		assert(dynamic_cast<OSString *>(nub->getProperty("pci-intx-link"))->value ==
		    std::string("\\_SB_.LNK") + char('0'+i));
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
	// The live callback accepts only the identified enabled RCBA and
	// preserves all selector bits not owned by the APIC fixture.
	auto *lpc = ecam[0].words + (31 << 15) / 4;
	const uint32_t savedHost = ecam[0].words[0], savedLpc = lpc[0], savedRcba = lpc[0xf0 / 4];
	ecam[0].words[0] = 0x29c08086;
	lpc[0] = 0x29188086;
	lpc[0xf0 / 4] = 0xfed1c001;
	auto *selector = reinterpret_cast<uint16_t *>(
	    reinterpret_cast<uint8_t *>(rcbaMap.words) + 0x3144);
	*selector = 0x3210;
	uint16_t rcbaValue = 0;
	assert(pci_q35_rcba(0xfed1f144, false, &rcbaValue) && rcbaValue == 0x3210);
	rcbaValue = 0x3211;
	assert(pci_q35_rcba(0xfed1f144, true, &rcbaValue) && *selector == 0x3211);
	rcbaValue = 0x3221;
	assert(!pci_q35_rcba(0xfed1f144, true, &rcbaValue) && *selector == 0x3211);
	assert(!pci_q35_rcba(0xfed1f145, false, &rcbaValue));
	lpc[0xf0 / 4] = 0xfed1c000;
	assert(!pci_q35_rcba(0xfed1f144, false, &rcbaValue));
	ecam[0].words[0] = savedHost;
	lpc[0] = savedLpc;
	lpc[0xf0 / 4] = savedRcba;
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
	assert(route.exactRequester && route.requesterValid && route.sourceType == 1 &&
	    route.source == 0x118 && route.requesterAncestors[0] == 8 &&
	    route.requesterAncestors[1] == UINT16_MAX);

	// Add bus 2 behind a second bridge and retain both ancestor identities.
	const auto savedWindow = gEcamWindows[1];
	gEcamWindows[1].segment = 0;
	gEcamWindows[1].startBus = gEcamWindows[1].endBus = 2;
	auto *nestedEndpoint = ecam[1].words + (3 << 15) / 4;
	nestedEndpoint[1] |= 1U << 20;
	nestedEndpoint[0x34 / 4] = 0x40;
	nestedEndpoint[0x40 / 4] = 0x00010010;
	device[0x40 / 4] = 0x00610010; // PCIe downstream port
	parents[2] = {1, 3, 0, true};
	pci_requester_path(route, 0, 2, 3, 0, parents);
	assert(route.exactRequester && route.requesterValid && route.sourceType == 1 &&
	    route.source == 0x218 && route.requesterAncestors[0] == 8 &&
	    route.requesterAncestors[1] == 0x118 && route.requesterAncestors[2] == UINT16_MAX);
	gEcamWindows[1] = savedWindow;
	device[0x40 / 4] = 0x00010010;
	bridge[0x40 / 4] = 0x00710010; // PCIe-to-PCI bridge aliases requester IDs
	pci_requester_path(route, 0, 1, 3, 0, parents);
	// A PCIe endpoint cannot sit below a PCIe-to-PCI bridge; fail closed.
	assert(!route.exactRequester && !route.requesterValid && route.sourceType == 0);
	device[1] &= ~(1U << 20); // Conventional endpoint on the bridged bus
	device[0x34 / 4] = 0;
	pci_requester_path(route, 0, 1, 3, 0, parents);
	assert(!route.exactRequester && route.requesterValid && route.sourceType == 2 &&
	    route.source == 0x0101 && route.requesterAncestors[0] == 8);
	device[1] |= 1U << 20;
	device[0x34 / 4] = 0x20; // Malformed endpoint capability list must fail closed.
	pci_requester_path(route, 0, 1, 3, 0, parents);
	assert(!route.requesterValid && route.sourceType == 0);
	device[1] &= ~(1U << 20);
	device[0x34 / 4] = 0;
	bridge[0x40 / 4] = 0x00414010; // Cyclic capabilities must fail closed.
	pci_requester_path(route, 0, 1, 3, 0, parents);
	assert(!route.requesterValid && route.sourceType == 0);
	uint8_t invalidSource[68] = {};
	IntxRoute decoded = {};
	assert(pci_decode_intx_source(decoded, invalidSource));
	invalidSource[64] = 1;
	assert(!pci_decode_intx_source(decoded, invalidSource));
	invalidSource[64] = 0;
	memcpy(invalidSource, "\\LNK0", 5);
	assert(pci_decode_intx_source(decoded, invalidSource));
	invalidSource[1] = '0';
	assert(!pci_decode_intx_source(decoded, invalidSource));
	invalidSource[1] = 'L';
	invalidSource[63] = 1;
	assert(!pci_decode_intx_source(decoded, invalidSource));
	auto *chosen = IORegistryEntry::fromPath("IODeviceTree:/chosen");
	auto *sources = dynamic_cast<OSData *>(chosen->getProperty("pearOS,pci-intx-source"));
	assert(gIntxProvenanceValid);
	auto savedSources = sources->bytes;
	// The same resource cannot have different GSIs across segments.
	memcpy(sources->bytes.data()+68, sources->bytes.data(), 68);
	pci_load_intx_routes(chosen);
	assert(!gIntxCount && !gIntxProvenanceValid);
	sources->bytes = savedSources;
	sources->bytes.pop_back();
	pci_load_intx_routes(chosen);
	assert(!gIntxCount && !gIntxProvenanceValid);
	sources->bytes = savedSources;
	chosen->properties.erase("pearOS,pci-intx-source");
	pci_load_intx_routes(chosen);
	assert(gIntxCount == 3 && !gIntxProvenanceValid);
	chosen->properties["pearOS,pci-intx-source"] = sources;
	pci_load_intx_routes(chosen);
	assert(gIntxCount == 3 && gIntxProvenanceValid);
	// The scanner batch update is all-or-nothing and preserves route identity.
	IntxRoute savedRoutes[3];
	memcpy(savedRoutes, gIntxRoutes, sizeof(savedRoutes));
	PciRouteAssignment before[3], after[3];
	for (unsigned i = 0; i < 3; ++i)
		before[i] = after[i] = {gIntxRoutes[i].gsi, gIntxRoutes[i].flags};
	after[0].gsi = 30;
	after[2].flags = 8;
	assert(!pci_update_intx_routes(before, after, 3));
	assert(!memcmp(savedRoutes, gIntxRoutes, sizeof(savedRoutes)));
	after[2] = before[2];
	assert(!pci_update_intx_routes(before, after, 2));
	assert(!pci_update_intx_routes(nullptr, after, 3));
	auto stale = before[1];
	before[1].gsi++;
	assert(!pci_update_intx_routes(before, after, 3));
	before[1] = stale;
	after[1] = {after[0].gsi, (uint32_t)(after[0].flags ^ 1)};
	assert(!pci_update_intx_routes(before, after, 3));
	assert(!memcmp(savedRoutes, gIntxRoutes, sizeof(savedRoutes)));
	after[1] = before[1];
	gIntxProvenanceValid = false;
	assert(!pci_update_intx_routes(before, after, 3));
	gIntxProvenanceValid = true;
	// Preflight validates the whole batch without publishing any metadata.
	assert(pci_update_intx_routes(before, after, 3, false));
	assert(!memcmp(savedRoutes, gIntxRoutes, sizeof(savedRoutes)));
	after[0].flags = 0;
	assert(!pci_update_intx_routes(before, after, 3, false));
	assert(!pci_update_intx_routes(before, after, 3));
	after[0].flags = before[0].flags;
	const char savedLink = gIntxRoutes[0].link[0];
	gIntxRoutes[0].link[0] = 0;
	assert(!pci_update_intx_routes(before, after, 3));
	gIntxRoutes[0].link[0] = savedLink;
	assert(pci_update_intx_routes(before, after, 3));
	assert(gIntxRoutes[0].gsi == 30 && gIntxRoutes[0].flags == before[0].flags);
	assert(!strcmp(gIntxRoutes[0].link, savedRoutes[0].link) &&
	    gIntxRoutes[0].sourceIndex == savedRoutes[0].sourceIndex);
	assert(!pci_update_intx_routes(before, after, 3)); // stale snapshot
	memcpy(gIntxRoutes, savedRoutes, sizeof(savedRoutes));
	// Two routes sharing one link resource cannot be split.
	memcpy(gIntxRoutes[1].link, gIntxRoutes[0].link, sizeof(gIntxRoutes[0].link));
	gIntxRoutes[1].sourceIndex = gIntxRoutes[0].sourceIndex;
	gIntxRoutes[1].gsi = gIntxRoutes[0].gsi;
	gIntxRoutes[1].flags = gIntxRoutes[0].flags;
	before[1] = {gIntxRoutes[1].gsi, gIntxRoutes[1].flags};
	after[1] = before[1];
	assert(!pci_update_intx_routes(before, after, 3));
	after[1] = after[0];
	assert(pci_update_intx_routes(before, after, 3));
	memcpy(gIntxRoutes, savedRoutes, sizeof(savedRoutes));
	// The opt-in scanner adapter publishes only the exact full batch returned
	// by the platform; failure leaves the firmware metadata unchanged.
	gIntxCount = 2;
	gCompleteIrqPreflight = true;
	gIntxRoutes[0] = {0,0,29,0xff,1,5,16};
	gIntxRoutes[1] = {0,0,28,0xff,1,5,16};
	memcpy(gIntxRoutes[0].link, "\\_SB_.AL29", 11);
	memcpy(gIntxRoutes[1].link, "\\_SB_.AL28", 11);
	q35MockResult = kIOReturnUnsupported;
	assert(!pci_update_q35_fixture(IOService::getPlatform()));
	assert(gIntxRoutes[0].gsi == 16 && gIntxRoutes[1].gsi == 16);
	q35MockResult = kIOReturnSuccess;
	q35MockCorrupt = true;
	assert(!pci_update_q35_fixture(IOService::getPlatform()));
	assert(gIntxRoutes[0].gsi == 16 && gIntxRoutes[1].gsi == 16);
	q35MockCorrupt = false;
	assert(pci_update_q35_fixture(IOService::getPlatform()));
	assert(q35MockCalls == 3 && gIntxRoutes[0].gsi == 17 && gIntxRoutes[1].gsi == 18);
	memcpy(gIntxRoutes, savedRoutes, sizeof(savedRoutes));
	gIntxCount = 3;
	gIntxRoutes[0] = {0,0,1,0xff,1,7,20};
	gIntxRoutes[1] = {0,1,3,0,1,0xff,21};
	gIntxRoutes[2] = {0,1,3,0xff,1,7,22};
	assert(!pci_intx_route(0,1,3,0,1,parents));
	assert(pci_intx_route(0,1,3,1,1,parents)->gsi == 22);
	gIntxRoutes[2].flags = 0xff;
	assert(!pci_intx_route(0,1,3,1,1,parents));
	assert(pear_pci_scan_stop(&module, nullptr) == KERN_FAILURE);
}
