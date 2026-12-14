/* SPDX-License-Identifier: MIT */
#pragma once

#ifndef PEAR_PCI_HOST_TEST
class PearPCITest : public IOService {
	OSDeclareDefaultStructors(PearPCITest);

	IOMemoryMap *fBar;
	bool fRestoreDecode;

public:
	bool start(IOService *provider) override;
	void stop(IOService *provider) override;
	IOReturn callPlatformFunction(const char *name, bool wait, void *a, void *b, void *c, void *d) override;
};

OSDefineMetaClassAndStructors(PearPCITest, IOService);

// QEMU hw/misc/pci-testdev.c exposes PCITestDevHdr through byte accesses.
static uint32_t
testdev_read32(volatile uint8_t *reg)
{
	uint32_t value = 0;
	for (unsigned i = 0; i < 4; ++i) {
		value |= (uint32_t)reg[i] << (8 * i);
	}
	return value;
}

static bool
testdev_verify(IOMemoryMap *bar)
{
	if (!bar || !bar->getVirtualAddress() || bar->getLength() < 4096) {
		return false;
	}
	auto *regs = (volatile uint8_t *)bar->getVirtualAddress();
	// Selecting mmio-no-eventfd resets count and routes writes to QEMU.
	regs[0] = 0;
	const uint32_t offset = testdev_read32(regs + 4);
	if (regs[0] != 0 || regs[1] != 1 || offset != 2048 ||
	    testdev_read32(regs + 12) != 0) {
		return false;
	}
	regs[offset] = regs[8];
	return testdev_read32(regs + 12) == 1;
}

static bool
testdev_command(IOService *provider, uintptr_t set, uintptr_t clear)
{
	return provider->callPlatformFunction("PearPCIUpdateCommand", false,
	    (void *)set, (void *)clear, NULL, NULL) == kIOReturnSuccess;
}

static bool
testdev_read_command(IOService *provider, uint32_t *command)
{
	return provider->callPlatformFunction("PearPCIReadConfigDword", false,
	    (void *)4, command, NULL, NULL) == kIOReturnSuccess;
}

bool
PearPCITest::start(IOService *provider)
{
	auto *index = OSDynamicCast(OSNumber, provider->getProperty("bar0-memory-index"));
	uint32_t command;
	if (!index || !super::start(provider) || !testdev_read_command(provider, &command)) {
		return false;
	}
	const uintptr_t memory = 2, master = 4;
	fRestoreDecode = !(command & memory);
	if (!testdev_command(provider, memory, master)) {
		return false;
	}
	fBar = provider->mapDeviceMemoryWithIndex(index->unsigned32BitValue(), kIOMapInhibitCache);
	// Exercise command readback only after identifying the protocol. No DMA
	// is submitted, and clearing master must run even if readback failed.
	const bool enabled = testdev_verify(fBar) &&
	    testdev_command(provider, master, 0) &&
	    testdev_read_command(provider, &command) && (command & master);
	if (!testdev_command(provider, 0, master) || !enabled ||
	    !testdev_read_command(provider, &command) || (command & master)) {
		if (fBar) {
			fBar->release();
			fBar = NULL;
		}
		testdev_command(provider, 0, master | (fRestoreDecode ? memory : 0));
		return false;
	}
	printf("PearPCITest: attached\n");
	return true;
}

void
PearPCITest::stop(IOService *provider)
{
	fBar->release();
	fBar = NULL;
	if (fRestoreDecode) {
		testdev_command(provider, 0, 2);
	}
	printf("PearPCITest: stopped\n");
	super::stop(provider);
}

IOReturn
PearPCITest::callPlatformFunction(const char *name, bool wait, void *a, void *b, void *c, void *d)
{
	if (name && !strcmp(name, "PearPCIQuiesce")) {
		// The protocol has no asynchronous commands. Confirm that the
		// hardware is still accessible before giving up the mapping.
		return testdev_verify(fBar) && testdev_command(getProvider(), 0, 4)
		    ? kIOReturnSuccess : kIOReturnError;
	}
	return super::callPlatformFunction(name, wait, a, b, c, d);
}
#endif
