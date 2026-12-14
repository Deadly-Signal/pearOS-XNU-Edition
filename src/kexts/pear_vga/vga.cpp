/* SPDX-License-Identifier: MIT
 *
 * QEMU standard VGA (1234:1111) linear-framebuffer driver.
 *
 * The kernel's native video console owns the firmware GOP framebuffer.
 * Normal matching must leave the firmware mode and its pixels untouched.
 * The old Bochs DispiInterface paint test is retained only for an explicit
 * diagnostic boot (pear_vga_test=1, with the GOP text console disabled).
 *
 * A future IOFramebuffer adapter will provide a full display contract.
 */
#include <libkern/libkern.h>
#include <IOKit/IODeviceMemory.h>
#include <IOKit/IOLib.h>
#include <IOKit/IOService.h>
#include <stdint.h>
#include <string.h>

#define super IOService

extern "C" {
bool pear_video_console_uses_gop(void);
boolean_t PE_parse_boot_argn(const char *name, void *value, int size);
}

/* Bochs DispiInterface register indices. */
enum : uint16_t {
	kDispiId = 0x0,
	kDispiXres = 0x1,
	kDispiYres = 0x2,
	kDispiBpp = 0x3,
	kDispiEnable = 0x4,
	kDispiBank = 0x5,
	kDispiVirtualWidth = 0x6,
	kDispiVirtualHeight = 0x7,
	kDispiXOffset = 0x8,
	kDispiYOffset = 0x9,
	kDispiVbeVersion = 0xB,
};

/* DISPI enable bits. */
enum : uint16_t {
	kDispiEnabled = 1,
	kDispiLinear = 0x40,
	kDispiNoClear = 0x80,
};

static constexpr uint32_t kWidth = 1280;
static constexpr uint32_t kHeight = 800;

/* x86 Bochs VBE index/data ports (QEMU standard VGA, ISA-era interface). */
static constexpr uint16_t kDispiIndexPort = 0x1CE;
static constexpr uint16_t kDispiDataPort = 0x1D0;

static const char *const kBarMemoryIndexKeys[6] = {
	"bar0-memory-index", "bar1-memory-index", "bar2-memory-index",
	"bar3-memory-index", "bar4-memory-index", "bar5-memory-index"
};

static inline void
outw(uint16_t port, uint16_t value)
{
	__asm__ volatile("outw %0, %w1" : : "a"(value), "d"(port));
}

static inline uint16_t
inw(uint16_t port)
{
	uint16_t value;
	__asm__ volatile("inw %w1, %0" : "=a"(value) : "d"(port));
	return value;
}

/*
 * The Dispi registers sit behind the 0x1CE index / 0x1D0 data pair. This is the
 * documented x86 path and is independent of how firmware mapped the BARs, so it
 * is used instead of the MMIO window.
 */
static uint16_t
readRegister(uint16_t index)
{
	outw(kDispiIndexPort, index);
	__asm__ volatile("" ::: "memory");
	return inw(kDispiDataPort);
}

static void
writeRegister(uint16_t index, uint16_t value)
{
	outw(kDispiIndexPort, index);
	__asm__ volatile("" ::: "memory");
	outw(kDispiDataPort, value);
	__asm__ volatile("" ::: "memory");
}

static bool
readConfigDword(IOService *provider, uint8_t offset, uint32_t *value)
{
	return value && provider->callPlatformFunction("PearPCIReadConfigDword",
	    false, (void *)(uintptr_t)offset, value, NULL, NULL) == kIOReturnSuccess;
}

class PearVGA : public IOService {
	OSDeclareDefaultStructors(PearVGA);

	IOMemoryMap *fFramebufferMap;
	volatile uint32_t *fFramebuffer;

	bool enableLinearMode();

public:
	virtual bool init(OSDictionary *dictionary = NULL) override;
	virtual bool start(IOService *provider) override;
	virtual void stop(IOService *provider) override;
	virtual void free(void) override;
};

OSDefineMetaClassAndStructors(PearVGA, IOService);

bool
PearVGA::init(OSDictionary *dictionary)
{
	if (!super::init(dictionary)) {
		return false;
	}
	fFramebufferMap = NULL;
	fFramebuffer = NULL;
	return true;
}

bool
PearVGA::enableLinearMode()
{
	/*
	 * The id register already encodes the interface version (QEMU returns
	 * 0xB0C5, i.e. version 5); the separate version register reads zero until a
	 * VBE mode is active, so only the id is a valid probe here.
	 */
	const uint16_t vbeId = readRegister(kDispiId);
	if (vbeId < 0xB0C0) {
		IOLog("PearVGA: Bochs VBE interface missing (id 0x%x)\n",
		    (unsigned)vbeId);
		return false;
	}
	IOLog("PearVGA: Bochs VBE id 0x%x\n", (unsigned)vbeId);

	/* Disable the adapter first, then program the mode registers. */
	writeRegister(kDispiEnable, 0);
	writeRegister(kDispiXres, (uint16_t)kWidth);
	writeRegister(kDispiYres, (uint16_t)kHeight);
	writeRegister(kDispiBpp, 32);
	writeRegister(kDispiVirtualWidth, (uint16_t)kWidth);
	writeRegister(kDispiVirtualHeight, (uint16_t)kHeight);
	writeRegister(kDispiXOffset, 0);
	writeRegister(kDispiYOffset, 0);
	/* Linear, no bank switching; keep existing memory contents. */
	writeRegister(kDispiEnable,
	    (uint16_t)(kDispiEnabled | kDispiLinear | kDispiNoClear));

	if (readRegister(kDispiXres) != kWidth ||
	    readRegister(kDispiYres) != kHeight ||
	    readRegister(kDispiBpp) != 32) {
		IOLog("PearVGA: adapter did not accept the 1280x800x32 mode\n");
		return false;
	}
	IOLog("PearVGA: linear mode %ux%u x32 enabled\n", kWidth, kHeight);
	return true;
}

bool
PearVGA::start(IOService *provider)
{
	if (!super::start(provider) || !provider) {
		return false;
	}

	OSNumber *framebufferIndex = OSDynamicCast(OSNumber,
	    provider->getProperty(kBarMemoryIndexKeys[0]));
	if (!framebufferIndex ||
	    framebufferIndex->unsigned32BitValue() >=
	    provider->getDeviceMemoryCount()) {
		IOLog("PearVGA: validated framebuffer BAR is unavailable\n");
		return false;
	}
	/*
	 * Enable I/O and memory decode through the PCI owner (bits 0 and 1). The
	 * scanner deliberately leaves bus mastering off, and a display adapter never
	 * needs it, so only these two bits are requested.
	 */
	if (provider->callPlatformFunction("PearPCIUpdateCommand", false,
	    (void *)(uintptr_t)0x3, (void *)(uintptr_t)0, NULL, NULL) !=
	    kIOReturnSuccess) {
		IOLog("PearVGA: the PCI owner could not enable decode\n");
		return false;
	}
	uint32_t commandAndStatus = 0;
	if (!readConfigDword(provider, 0x04, &commandAndStatus) ||
	    (commandAndStatus & 0x3) != 0x3) {
		IOLog("PearVGA: memory and I/O decode are still disabled\n");
		return false;
	}
	if ((commandAndStatus & 0x4) != 0) {
		IOLog("PearVGA: unexpected bus mastering is enabled\n");
		return false;
	}

	/*
	 * XNU has already mapped and acquired GOP. Do not reset the mode,
	 * clear the pixels or create an alias mapping over its framebuffer.
	 */
	if (pear_video_console_uses_gop()) {
		IOLog("PearVGA: preserving firmware text console\n");
		registerService();
		return true;
	}

	unsigned int paintTest = 0;
	if (!PE_parse_boot_argn("pear_vga_test", &paintTest, sizeof(paintTest)) ||
	    paintTest == 0) {
		IOLog("PearVGA: no GOP text console; leaving firmware mode unchanged\n");
		registerService();
		return true;
	}

	fFramebufferMap = provider->mapDeviceMemoryWithIndex(
	    framebufferIndex->unsigned32BitValue(), kIOMapDefaultCache);
	if (!fFramebufferMap || !fFramebufferMap->getVirtualAddress()) {
		IOLog("PearVGA: could not map the framebuffer BAR\n");
		return false;
	}
	fFramebuffer = (volatile uint32_t *)fFramebufferMap->getVirtualAddress();
	if (fFramebufferMap->getLength() < (uint64_t)kWidth * kHeight * 4) {
		IOLog("PearVGA: framebuffer BAR is too small for the diagnostic mode\n");
		return false;
	}
	if (!enableLinearMode()) {
		return false;
	}

	/*
	 * Paint three solid bands plus a white 64-pixel block at a fixed offset. The
	 * marker is what the QEMU screendump test samples, so it must not be
	 * reachable by a stray gradient or leftover firmware content.
	 */
	for (uint32_t y = 0; y < kHeight; ++y) {
		for (uint32_t x = 0; x < kWidth; ++x) {
			uint32_t colour;
			if (y < kHeight / 3) {
				colour = 0x00202020U;
			} else if (y < (2 * kHeight) / 3) {
				colour = 0x00408040U;
			} else {
				colour = 0x00204080U;
			}
			if (x >= 64 && x < 128 && y >= 64 && y < 128) {
				colour = 0x00FFFFFFU;
			}
			fFramebuffer[y * kWidth + x] = colour;
		}
	}
	__asm__ volatile("" ::: "memory");

	IOLog("PearVGA: framebuffer painted %ux%u, marker at 64,64\n",
	    kWidth, kHeight);
	registerService();
	return true;
}

void
PearVGA::stop(IOService *provider)
{
	if (fFramebufferMap) {
		fFramebufferMap->release();
		fFramebufferMap = NULL;
	}
	super::stop(provider);
}

void
PearVGA::free(void)
{
	stop(getProvider());
	super::free();
}

static kern_return_t
pear_vga_start(kmod_info_t *info, void *data)
{
	printf("PearVGA: kext loaded (id %u)\n", info->id);
	return KERN_SUCCESS;
}

static kern_return_t
pear_vga_stop(kmod_info_t *info, void *data)
{
	printf("PearVGA: kext unloaded (id %u)\n", info->id);
	return KERN_SUCCESS;
}

KMOD_EXPLICIT_DECL(pear_vga, "0.1.0", pear_vga_start, pear_vga_stop);
