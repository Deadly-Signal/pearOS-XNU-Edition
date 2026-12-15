/* SPDX-License-Identifier: MIT */
#pragma once

// The SCI worker serializes slot transitions after boot discovery. Keep
// boot-owned devices separate: a duplicate Notify must not resize a live BAR.
struct HotSlot {
	HotSlot *next;
	PearPCIDevice *nub;
	PciBarInfo bars[6];
	uint32_t id;
	uint8_t bus, device;
};
struct HotRoot {
	HotRoot *next;
	HotSlot *slots;
	BridgeParent parents[256];
	uint32_t bootSlots[256];
	uint8_t bootFunctions[256][32];
	uint16_t segment;
	uint8_t first, last;
};
static HotRoot *gHotplugRoots;

static HotRoot *
pci_hotplug_root(uint16_t segment, uint8_t first, uint8_t last)
{
	auto *root = (HotRoot *)IOMallocZero(sizeof(HotRoot));
	if (!root) return NULL;
	root->segment = segment;
	root->first = first;
	root->last = last;
	root->next = gHotplugRoots;
	gHotplugRoots = root;
	return root;
}

bool
PearPCIDevice::quiesce()
{
	// Drivers must explicitly stop producers and drain outstanding work.
	// Never force an uncooperative driver off a bus-mastering endpoint.
	OSIterator *clients = getClientIterator();
	if (!clients) return false;
	bool ok = true;
	while (auto *object = clients->getNextObject()) {
		auto *client = OSDynamicCast(IOService, object);
		if (!client || client->callPlatformFunction("PearPCIQuiesce", false,
		    NULL, NULL, NULL, NULL) != kIOReturnSuccess) {
			ok = false;
			break;
		}
	}
	ok = ok && clients->isValid();
	clients->release();
	if (!ok) return false;
	// Stop every interrupt source and verify the configuration state before
	// attesting quiescence. The kernel recycles retired VT-d IRTE indices
	// only on this proof; an ordinary driver teardown keeps them dead.
	IOLockLock(gPciConfigLock);
	const uint16_t command =
	    (uint16_t)pci_read_unlocked(fSegment, fBus, fDevice, fFunction, 0x04);
	pci_write_command_unlocked(fSegment, fBus, fDevice, fFunction,
	    (command & ~4U) | (1U << 10));
	const uint16_t actual =
	    (uint16_t)pci_read_unlocked(fSegment, fBus, fDevice, fFunction, 0x04);
	const uint8_t pin =
	    (uint8_t)(pci_read_unlocked(fSegment, fBus, fDevice, fFunction, 0x3c) >> 8);
	ok = !(actual & 4U) && (!pin || (pin <= 4 && (actual & (1U << 10))));
	if (ok && fMsiCap) {
		const uint32_t msi =
		    pci_read_unlocked(fSegment, fBus, fDevice, fFunction, fMsiCap);
		if ((msi & 0xff) != 0x05) ok = false;
		else {
			pci_write_unlocked(fSegment, fBus, fDevice, fFunction, fMsiCap,
			    msi & ~(1U << 16));
			ok = (pci_read_unlocked(fSegment, fBus, fDevice, fFunction, fMsiCap) &
			    (1U << 16)) == 0;
		}
	}
	if (ok && fMsixCap) {
		const uint32_t msix =
		    pci_read_unlocked(fSegment, fBus, fDevice, fFunction, fMsixCap);
		if ((msix & 0xff) != 0x11) ok = false;
		else {
			pci_write_unlocked(fSegment, fBus, fDevice, fFunction, fMsixCap,
			    (msix & ~(1U << 31)) | (1U << 30));
			ok = (pci_read_unlocked(fSegment, fBus, fDevice, fFunction, fMsixCap) &
			    ((1U << 31) | (1U << 30))) == (1U << 30);
		}
	}
	IOLockUnlock(gPciConfigLock);
	if (!ok) return false;
	fSourceQuiesceAttested = true;
	if (fTableMap && setMSIX(false) != kIOReturnSuccess) ok = false;
	else if (fIntxMap && setINTx(false, 0, 0) != kIOReturnSuccess) ok = false;
	else if (fFilterOwner && setINTxFilter(fFilterOwner, NULL, false) != kIOReturnSuccess) ok = false;
	fSourceQuiesceAttested = false;
	return ok && terminate(kIOServiceSynchronous);
}

// Disable decode only after stop() has finished releasing mappings. Keep
// claims reserved until config space confirms the physical disappearance.
static bool
pci_hotplug_quiet(uint16_t segment, uint8_t bus, uint8_t dev)
{
	IOLockLock(gPciConfigLock);
	const uint16_t command = pci_read_unlocked(segment, bus, dev, 0, 4);
	pci_write_command_unlocked(segment, bus, dev, 0, (command & ~7U) | 0x400);
	const uint16_t check = pci_read_unlocked(segment, bus, dev, 0, 4);
	const uint8_t pin = pci_read_unlocked(segment, bus, dev, 0, 0x3c) >> 8;
	IOLockUnlock(gPciConfigLock);
	return !(check & 7) && (!pin || (check & 0x400));
}

// The AML worker may read only enumerated functions and their standard
// configuration header. It must not probe absent functions, access vendor
// capability registers, or mutate the PCI provider's resources.
static bool
pci_aml_config_read(uint16_t segment, uint8_t bus, uint8_t dev, uint8_t fn,
    uint8_t reg, uint32_t *value)
{
	if (!value || dev >= 32 || fn >= 8 || reg >= 0x40 || (reg & 3)) return false;
	HotRoot *root = gHotplugRoots;
	while (root && (root->segment != segment || bus < root->first || bus > root->last))
		root = root->next;
	if (!root) return false;
	bool owned = (root->bootFunctions[bus][dev] & (1U << fn)) != 0;
	if (!owned && fn == 0) {
		for (HotSlot *slot = root->slots; slot; slot = slot->next) {
			if (slot->bus == bus && slot->device == dev && slot->nub) {
				owned = true;
				break;
			}
		}
	}
	if (!owned) return false;
	IOLockLock(gPciConfigLock);
	const uint32_t id = pci_read_unlocked(segment, bus, dev, fn, 0);
	if (pci_function_present(id)) *value = reg ? pci_read_unlocked(segment, bus, dev, fn, reg) : id;
	IOLockUnlock(gPciConfigLock);
	return pci_function_present(id);
}

// ABI shared with src/kernel/aml: 0x0c/0x18 resolve the AML bridge chain,
// 1 is Device Check, 3 prepares _EJ0, and 4 confirms the slot is empty.
static uint32_t
pci_hotplug_event(unsigned op, uint16_t segment, uint8_t bus, uint8_t dev, uint8_t fn)
{
	HotRoot *root = gHotplugRoots;
	while (root && (root->segment != segment || bus < root->first || bus > root->last))
		root = root->next;
	if (!root || dev >= 32 || fn >= 8) return UINT32_MAX;
	if (op == 0x0c || op == 0x18) {
		for (const auto &parent : root->parents) {
			if (parent.valid && parent.bus == bus && parent.device == dev && parent.function == fn)
				return pci_read(segment, bus, dev, fn, op);
		}
		return UINT32_MAX;
	}
	// Only single-function endpoints on an enumerated bridge are removable.
	if (fn || !root->parents[bus].valid || (root->bootSlots[bus] & (1U << dev))) return 1;
	HotSlot **link = &root->slots;
	while (*link && ((*link)->bus != bus || (*link)->device != dev)) link = &(*link)->next;
	HotSlot *slot = *link;
	const uint32_t id = pci_read(segment, bus, dev, fn, 0);
	if (op == 4) {
		if (!slot || slot->nub || pci_function_present(id)) return 1;
		pci_hotplug_release(slot->bars);
		*link = slot->next;
		IOFree(slot, sizeof(*slot));
		printf("pearos-pci: removed %02x:%02x.0, BAR claims released\n", bus, dev);
		return 0;
	}
	if (!pci_function_present(id)) return 1;
	if (op == 3) {
		if (!slot || slot->id != id) return 1;
		if (slot->nub) {
			if (!slot->nub->quiesce()) return 1;
			slot->nub->release();
			slot->nub = NULL;
		}
		if (!pci_hotplug_quiet(segment, bus, dev)) return 1;
		printf("pearos-pci: quiesced %02x:%02x.0 DMA and interrupts disabled\n", bus, dev);
		return 0;
	}
	if (op != 1) return 1;
	if (slot) return slot->id == id && slot->nub ? 0 : 1;
	const uint32_t header = pci_read(segment, bus, dev, fn, 0x0c);
	if ((header >> 16) & 0xff) return 1;
	slot = (HotSlot *)IOMallocZero(sizeof(HotSlot));
	if (!slot) return 1;
	slot->bus = bus;
	slot->device = dev;
	slot->id = id;
	if (!pci_hotplug_bars(segment, bus, dev, fn, root->parents, slot->bars)) {
		printf("pearos-pci: no BAR placement for %02x:%02x.0\n", bus, dev);
		IOFree(slot, sizeof(*slot));
		return 1;
	}
	auto irq = pci_read_interrupt_info(segment, bus, dev, fn, 0, slot->bars);
	pci_requester_path(irq, segment, bus, dev, fn, root->parents, root->first);
	const auto *route = pci_intx_route(segment, bus, dev, fn, irq.pin, root->parents);
	if (!pci_publish_device(segment, bus, dev, fn, id, pci_read(segment, bus, dev, fn, 8),
	    header, slot->bars, &irq, route, &slot->nub)) {
		if (pci_hotplug_quiet(segment, bus, dev)) pci_hotplug_release(slot->bars);
		IOFree(slot, sizeof(*slot));
		return 1;
	}
	*link = slot;
	printf("pearos-pci: inserted %02x:%02x.0 BAR0=0x%llx\n", bus, dev,
	    (unsigned long long)slot->bars[0].base);
	return 0;
}
