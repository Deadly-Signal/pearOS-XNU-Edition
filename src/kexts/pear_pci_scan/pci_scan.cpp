/* SPDX-License-Identifier: MIT
 *
 * Read-only PCI configuration-space inventory for the initial q35 bring-up.
 * This deliberately does not size BARs or change command bits: later resource
 * management must coordinate ownership before touching device configuration.
 */
#include <mach/kmod.h>
#include <libkern/libkern.h>
#include <IOKit/IOService.h>
#include <stdint.h>

#define super IOService

class PearPCIScan : public IOService {
	OSDeclareDefaultStructors(PearPCIScan);

public:
	virtual bool start(IOService *provider) override;
};

OSDefineMetaClassAndStructors(PearPCIScan, IOService);

bool
PearPCIScan::start(IOService *provider)
{
	return super::start(provider);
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

static uint32_t
pci_read(uint8_t bus, uint8_t device, uint8_t function, uint8_t offset)
{
	const uint32_t address = 0x80000000U |
	    ((uint32_t)bus << 16) |
	    ((uint32_t)device << 11) |
	    ((uint32_t)function << 8) |
	    ((uint32_t)offset & 0xFC);
	pci_write_address(address);
	return pci_read_data();
}

static bool
pci_function_present(uint32_t id)
{
	const uint16_t vendor = (uint16_t)id;
	return vendor != 0 && vendor != 0xFFFF;
}

static uint32_t
pci_scan_inventory()
{
	uint32_t functions = 0;
	uint32_t bridges = 0;
	printf("pearos-pci: PCI mechanism-1 scan begin (read-only)\n");

	/*
	 * Scan all buses rather than depending on firmware's bus-number
	 * programming. This is bounded (256 * 32 * up to 8 functions) and avoids
	 * probing absent functions unless function zero advertises multifunction.
	 */
	for (uint32_t bus = 0; bus < 256; ++bus) {
		for (uint32_t device = 0; device < 32; ++device) {
			const uint32_t id0 = pci_read((uint8_t)bus, (uint8_t)device, 0, 0);
			if (!pci_function_present(id0)) {
				continue;
			}
			const uint32_t header = pci_read((uint8_t)bus, (uint8_t)device, 0, 0x0C);
			const uint32_t lastFunction = (header & 0x00800000U) ? 7 : 0;

			for (uint32_t function = 0; function <= lastFunction; ++function) {
				const uint32_t id = function == 0
				    ? id0
				    : pci_read((uint8_t)bus, (uint8_t)device,
				          (uint8_t)function, 0);
				if (!pci_function_present(id)) {
					continue;
				}
				const uint32_t classReg = pci_read((uint8_t)bus, (uint8_t)device,
				    (uint8_t)function, 0x08);
				const uint8_t classCode = (uint8_t)(classReg >> 24);
				const uint8_t subclass = (uint8_t)(classReg >> 16);
				const uint16_t vendor = (uint16_t)id;
				const uint16_t product = (uint16_t)(id >> 16);

				++functions;
				if (classCode == 0x06 && subclass == 0x04) {
					++bridges;
				}

				/* Keep the serial log useful while exposing every discovered ID. */
				printf("pearos-pci: %02x:%02x.%x %04x:%04x class %02x:%02x\n",
				    (unsigned)bus, (unsigned)device, (unsigned)function,
				    (unsigned)vendor, (unsigned)product,
				    (unsigned)classCode, (unsigned)subclass);
			}
		}
	}

	printf("pearos-pci: PCI scan complete: %u functions, %u bridges\n",
	    (unsigned)functions, (unsigned)bridges);
	return functions;
}

static kern_return_t
pear_pci_scan_start(kmod_info_t *ki, void *data)
{
	printf("pearos-pci: PCI scan kext loaded (id %u)\n", ki->id);
	pci_scan_inventory();
	return KERN_SUCCESS;
}

static kern_return_t
pear_pci_scan_stop(kmod_info_t *ki, void *data)
{
	printf("pearos-pci: PCI scan kext unloaded (id %u)\n", ki->id);
	return KERN_SUCCESS;
}

KMOD_EXPLICIT_DECL(pear_pci_scan, "0.1.0",
    pear_pci_scan_start, pear_pci_scan_stop);
