/* SPDX-License-Identifier: MIT */
#pragma once

// Inclusive PCI bus addresses. Intersect the forwarding windows all the
// way to the root; never widen a bridge under already running drivers.
struct PciHotplugWindow {
	uint64_t first, last;

	void intersect(uint64_t base, uint64_t limit)
	{
		if (first < base) first = base;
		if (last > limit) last = limit;
	}
};

static bool
pci_hotplug_windows(uint16_t segment, uint8_t bus, const BridgeParent *parents,
    PciHotplugWindow &io, PciHotplugWindow &mem, PciHotplugWindow &pref)
{
	if (!parents || !parents[bus].valid) return false;
	const uint8_t endpointBus = bus;
	while (parents[bus].valid) {
		const auto &p = parents[bus];
		if (p.bus >= bus || p.device > 31 || p.function > 7) return false;
		auto read = [&](uint8_t offset) {
			return pci_read_unlocked(segment, p.bus, p.device, p.function, offset);
		};
		const uint32_t buses = read(0x18);
		if (((read(0x0c) >> 16) & 0x7f) != 1 || (uint8_t)buses != p.bus ||
		    (uint8_t)(buses >> 8) != bus || (uint8_t)(buses >> 16) < endpointBus)
			return false;

		const uint32_t command = read(4);
		const uint32_t ports = read(0x1c);
		if ((command & 1) && ((ports & 0xf0f) == 0 || (ports & 0xf0f) == 0x101)) {
			const uint32_t upper = (ports & 1) ? read(0x30) : 0;
			io.intersect((upper << 16) | ((ports & 0xf0) << 8),
			    (upper & 0xffff0000U) | (ports & 0xf000) | 0xfff);
		} else io.last = 0;

		const uint32_t m = read(0x20);
		if ((command & 2) && !(m & 0x000f000f))
			mem.intersect((m & 0xfff0) << 16, m | 0xfffff);
		else mem.last = 0;

		const uint32_t pm = read(0x24);
		const uint32_t type = pm & 0x000f000f;
		if ((command & 2) && (type == 0 || type == 0x00010001)) {
			const uint64_t base = type ? read(0x28) : 0;
			const uint64_t limit = type ? read(0x2c) : 0;
			pref.intersect((base << 32) | ((pm & 0xfff0) << 16),
			    (limit << 32) | pm | 0xfffff);
		} else pref.last = 0;
		bus = p.bus;
	}
	for (unsigned i = 0; i < gRootResourceCount; ++i) {
		const auto &w = gRootResources[i];
		if (w.segment == segment && w.rootStartBus == bus && endpointBus <= w.rootEndBus)
			return true;
	}
	return false;
}

static bool
pci_hotplug_place(uint16_t segment, uint8_t bus, PciBarInfo &bar, PciHotplugWindow window)
{
	const uint64_t mask = bar.size - 1;
	if (bar.kind) window.intersect(1, 0xffff); // x86 port space
	else if ((bar.flags & 6) != 4)
		window.intersect(1, (bar.flags & 2) ? 0xfffff : 0xffffffffU);
	if (bar.base) window.intersect(bar.base, bar.base + mask);
	for (unsigned i = 0; i < gRootResourceCount; ++i) {
		const auto &root = gRootResources[i];
		if (root.segment != segment || root.kind != bar.kind ||
		    bus < root.rootStartBus || bus > root.rootEndBus) continue;
		auto range = window;
		range.intersect(root.minimum, root.maximum);
		while (range.first <= range.last && mask <= range.last - range.first) {
			const uint64_t base = (range.first + mask) & ~mask;
			if (mask > range.last - base || base + mask > UINT64_MAX - root.translation)
				break;
			// Skip entire occupied host ranges, even for tiny BARs on
			// bridges covering several GiB of PCI address space.
			const uint64_t host = base + root.translation;
			uint64_t end = 0;
			for (unsigned j = 0; j < gClaimedRangeCount; ++j) {
				const auto &c = gClaimedRanges[j];
				if (c.kind == bar.kind && c.base <= host + mask && c.end >= host &&
				    c.end > end) end = c.end;
			}
			if (!end) {
				if (!pci_claim_bar_range(segment, bus, bar.kind, base, bar.size,
				    &bar.hostAddress)) return false;
				bar.base = base;
				bar.valid = true;
				return true;
			}
			if (end == UINT64_MAX) break;
			range.first = end + 1 - root.translation;
		}
	}
	return false;
}

static bool
pci_hotplug_bars(uint16_t segment, uint8_t bus, uint8_t device, uint8_t function,
    const BridgeParent *parents, PciBarInfo *bars)
{
	IOLockLock(gPciConfigLock);
	const unsigned checkpoint = gClaimedRangeCount;
	auto read = [&](uint8_t offset) {
		return pci_read_unlocked(segment, bus, device, function, offset);
	};
	auto write = [&](unsigned index, uint32_t value) {
		pci_write_unlocked(segment, bus, device, function, 0x10 + index * 4, value);
	};
	const uint16_t quiet = (read(4) & ~7U) | (1U << 10);
	uint32_t saved[6] = {};
	bool programmed = false;
	auto configure = [&]() -> bool {
		if ((read(0x0c) & 0x7f0000) != 0) return false;
		pci_write_command_unlocked(segment, bus, device, function, quiet);
		if (read(4) & 7) return false;
		PciHotplugWindow io = {1, 0xffff}, mem = {1, 0xffffffffU}, pref = {1, UINT64_MAX};
		if (!pci_hotplug_windows(segment, bus, parents, io, mem, pref)) return false;

		uint16_t decode = 0;
		uint8_t memoryIndex = 0;
		for (unsigned i = 0; i < 6; ++i) saved[i] = read(0x10 + i * 4);
		for (unsigned i = 0; i < 6; ++i) {
			const uint32_t low = saved[i];
			const bool port = low & 1;
			const bool wide = !port && (low & 6) == 4;
			if ((port ? (low & 2) : (low & 6) == 6) || (wide && i == 5)) return false;
			const uint32_t flags = port ? 3 : 15;
			// Zero can mean either absent or unassigned 32-bit MMIO.
			write(i, 0xffffffffU);
			if (wide) write(i + 1, 0xffffffffU);
			const uint32_t probe = read(0x10 + i * 4);
			uint64_t mask = probe & ~flags;
			uint64_t base = low & ~flags;
			if (wide) {
				mask |= (uint64_t)read(0x14 + i * 4) << 32;
				base |= (uint64_t)saved[i + 1] << 32;
				write(i + 1, saved[i + 1]);
			}
			write(i, low);
			if ((probe ^ low) & flags) return false;
			if (!mask && !low && !probe) continue;
			uint64_t width = wide ? UINT64_MAX : 0xffffffffU;
			if (port && mask <= 0xffff) width = 0xffff;
			if (!port && (low & 6) == 2) width = 0xfffff;
			const uint64_t size = (~mask & width) + 1;
			if (!mask || !size || (size & (size - 1)) || (base & (size - 1))) return false;
			auto &bar = bars[i];
			bar.base = base;
			bar.size = size;
			bar.flags = low & flags;
			bar.kind = port;
			if (!port) bar.memoryIndex = memoryIndex++;
			decode |= port ? 1 : 2;
			if (wide) ++i;
		}

		// Reserve fixed addresses first, then pack largest alignment first.
		// Prefetchable memory may safely fall back to ordinary MMIO.
		for (;;) {
			PciBarInfo *next = NULL;
			for (unsigned i = 0; i < 6; ++i) {
				auto &b = bars[i];
				if (!b.size || b.valid) continue;
				if (!next || (b.base && !next->base) ||
				    (!b.base && !next->base && b.size > next->size)) next = &b;
			}
			if (!next) break;
			if ((next->flags & 8) && pci_hotplug_place(segment, bus, *next, pref)) continue;
			if (!pci_hotplug_place(segment, bus, *next, next->kind ? io : mem)) return false;
		}
		programmed = true;
		for (unsigned i = 0; i < 6; ++i) {
			const auto &bar = bars[i];
			if (!bar.valid) continue;
			const bool wide = !bar.kind && (bar.flags & 6) == 4;
			const uint32_t low = (uint32_t)bar.base | bar.flags;
			if (wide) write(i + 1, bar.base >> 32);
			write(i, low);
			if (read(0x10 + i * 4) != low ||
			    (wide && read(0x14 + i * 4) != bar.base >> 32)) return false;
		}
		pci_write_command_unlocked(segment, bus, device, function, quiet | decode);
		return (read(4) & 7) == decode;
	};
	for (unsigned i = 0; i < 6; ++i) bars[i] = {};
	const bool ok = configure();
	if (!ok) {
		// Never reactivate an unvalidated mapping or inherited DMA.
		if (programmed) {
			pci_write_command_unlocked(segment, bus, device, function, quiet);
			for (unsigned i = 6; i; --i) write(i - 1, saved[i - 1]);
		}
		gClaimedRangeCount = checkpoint;
		for (unsigned i = 0; i < 6; ++i) bars[i] = {};
	}
	IOLockUnlock(gPciConfigLock);
	return ok;
}

static void
pci_hotplug_release(const PciBarInfo *bars)
{
	IOLockLock(gPciConfigLock);
	for (unsigned i = 0; i < 6; ++i) {
		const auto &bar = bars[i];
		if (!bar.valid) continue;
		for (unsigned j = 0; j < gClaimedRangeCount; ++j) {
			auto &claim = gClaimedRanges[j];
			if (claim.kind == bar.kind && claim.base == bar.hostAddress &&
			    claim.end == bar.hostAddress + bar.size - 1) {
				claim = gClaimedRanges[--gClaimedRangeCount];
				break;
			}
		}
	}
	IOLockUnlock(gPciConfigLock);
}
