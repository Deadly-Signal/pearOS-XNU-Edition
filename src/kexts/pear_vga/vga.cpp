/* SPDX-License-Identifier: MIT
 *
 * QEMU standard VGA and VMware SVGA-II GOP framebuffer adapters.
 *
 * The standard VGA path leaves the firmware GOP mode untouched. VMware
 * explicitly enables SVGA scanout at the firmware geometry and uses its FIFO
 * to present updates from the shared framebuffer.
 * The old Bochs DispiInterface paint test is retained only for an explicit
 * diagnostic boot (pear_vga_test=1, with the GOP text console disabled).
 *
 * VMware enables native SVGA scanout before configuring its update FIFO.
 * VMware register definitions follow the open svga_reg.h interface.
 */
#include <libkern/libkern.h>
#include <IOKit/IODeviceMemory.h>
#include <IOKit/IOKitKeys.h>
#include <IOKit/IOLib.h>
#include <IOKit/IOService.h>
#include <IOKit/IOUserClient.h>
#include <IOKit/IOMemoryDescriptor.h>
#include <IOKit/IOLocks.h>
#include <stdint.h>
#include <string.h>
#include <pearos/pear_framebuffer.h>
#include "svga2_geometry.h"

#define super IOService

extern "C" {
bool pear_video_console_uses_gop(void);
void pear_console_set_mirror(void (*mirror)(char));
void pear_video_console_putc(char);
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

/* VMware SVGA-II registers and the guest-visible framebuffer controls. */
enum : uint32_t {
	kSvgaId = 0,
	kSvgaEnable = 1,
	kSvgaWidth = 2,
	kSvgaHeight = 3,
	kSvgaDepth = 6,
	kSvgaBitsPerPixel = 7,
	kSvgaBytesPerLine = 12,
	kSvgaFramebufferOffset = 14,
	kSvgaFramebufferSize = 16,
	kSvgaCapabilities = 17,
	kSvgaMemRegs = 30,
	kSvgaId2 = 0x90000002,
	kSvgaConfigDone = 20,
	kSvgaSync = 21,
	kSvgaBusy = 22,
	kSvgaFifoMin = 0,
	kSvgaFifoMax = 1,
	kSvgaFifoNext = 2,
	kSvgaFifoStop = 3,
	kSvgaFifoHeaderBytes = PEAR_SVGA2_FIFO_HEADER_BYTES,
	kSvgaFifoMinimumBytes = PEAR_SVGA2_FIFO_MINIMUM_DATA_BYTES,
	kSvgaCapExtendedFifo = 0x00008000,
};

/* DISPI enable bits. */
enum : uint16_t {
	kDispiEnabled = 1,
	kDispiLinear = 0x40,
	kDispiNoClear = 0x80,
};

static constexpr uint32_t kWidth = 1280;
static constexpr uint32_t kHeight = 800;
static constexpr PearFBMode kModes[] = {
	{1280, 800, {0, 0}},
	{1024, 768, {0, 0}},
	{800, 600, {0, 0}},
	{640, 480, {0, 0}},
};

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

static inline void
outl(uint16_t port, uint32_t value)
{
	__asm__ volatile("outl %0, %w1" : : "a"(value), "d"(port));
}

static inline uint32_t
inl(uint16_t port)
{
	uint32_t value;
	__asm__ volatile("inl %w1, %0" : "=a"(value) : "d"(port));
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

class PearVGAFramebuffer;
class PearVGAFramebufferUserClient;

class PearVGA : public IOService {
	OSDeclareDefaultStructors(PearVGA);

	IOMemoryMap *fFramebufferMap;
	volatile uint32_t *fFramebuffer;
	IOService *fDisplay;	/* published PearVGAFramebuffer, not retained */
	uint32_t fWidth;
	uint32_t fHeight;
	uint32_t fStride;
	uint32_t fLength;
	uint64_t fPhysicalBase;
	uint8_t fModeCount;
	bool fVMware;
	uint16_t fSvgaIndexPort;
	uint16_t fSvgaValuePort;
	IOMemoryMap *fSvgaFifoMap;
	volatile uint32_t *fSvgaFifo;
	IOLock *fSvgaLock;

	bool enableLinearMode(uint32_t width, uint32_t height);
	bool loadGeometry();
	bool startVMware(IOService *provider);
	uint32_t readSvgaRegister(uint32_t index) const;
	void writeSvgaRegister(uint32_t index, uint32_t value) const;
	void publishDisplay();

public:
	virtual bool init(OSDictionary *dictionary = NULL) override;
	virtual bool start(IOService *provider) override;
	virtual void stop(IOService *provider) override;
	virtual void free(void) override;

	/* Display-service operations, called by PearVGAFramebuffer. */
	bool displayInfo(PearFBInfo *out) const;
	uint32_t displayModeCount() const { return fModeCount; }
	bool displayMode(uint32_t index, PearFBMode *out) const;
	bool displaySetMode(uint32_t width, uint32_t height);
	uint8_t *displayPixels(uint32_t *length, uint32_t *stride) const;
	bool displayPresent(const PearFBRect &rect) const;
	void detachDisplay() { fDisplay = NULL; }
};

/*
 * Publish the common service name that WindowServer consumes. VGA only offers
 * its live firmware mode; it does not take over mode policy from XNU.
 */
class PearVGAFramebuffer : public IOService {
	OSDeclareDefaultStructors(PearVGAFramebuffer);

	PearVGA *fDevice;
	IOLock *fLock;
	IOUserClient *fOwner;
	uint32_t fModeGeneration;

public:
	bool initForDevice(PearVGA *device);
	void invalidate();
	IOReturn setOwner(IOUserClient *client, bool acquire);
	IOReturn copyInfo(PearFBClientInfo *info, uint32_t *generation);
	IOReturn copyModeCount(uint32_t *count);
	IOReturn copyMode(uint32_t index, PearFBMode *mode);
	IOReturn setMode(uint32_t width, uint32_t height);
	IOReturn present(const PearFBRect *rect, uint32_t generation);
	IOMemoryDescriptor *copyFramebufferMemory(uint32_t *generation);
	IOReturn setModeLocked(uint32_t width, uint32_t height);
	virtual void free(void) override;
	virtual IOReturn callPlatformFunction(const char *functionName,
	    bool waitForFunction, void *param1, void *param2,
	    void *param3, void *param4) override;
	virtual void stop(IOService *provider) override;
};

/* Writable scanout is restricted to the privileged display server. */
class PearVGAFramebufferUserClient : public IOUserClient {
	OSDeclareDefaultStructors(PearVGAFramebufferUserClient);
	PearVGAFramebuffer *fService;
	uint32_t fGeneration;

public:
	virtual bool initWithTask(task_t task, void *securityID, UInt32 type,
	    OSDictionary *properties) override;
	virtual bool start(IOService *provider) override;
	virtual void stop(IOService *provider) override;
	virtual IOReturn clientClose(void) override;
	virtual IOReturn externalMethod(uint32_t selector,
	    IOExternalMethodArguments *arguments,
	    IOExternalMethodDispatch *dispatch = NULL,
	    OSObject *target = NULL, void *reference = NULL) override;
	virtual IOReturn clientMemoryForType(UInt32 type, IOOptionBits *options,
	    IOMemoryDescriptor **memory) override;
	IOReturn getInfo(IOExternalMethodArguments *arguments);
	IOReturn getModeCount(IOExternalMethodArguments *arguments);
	IOReturn getMode(IOExternalMethodArguments *arguments);
	IOReturn setMode(IOExternalMethodArguments *arguments);
	IOReturn present(IOExternalMethodArguments *arguments);
	IOReturn acquireDisplay() {
		return fService && fGeneration ? fService->setOwner(this, true)
		    : kIOReturnNotReady;
	}
};

/*
 * Boot-time contract client. It proves the service is consumable without
 * changing the firmware GOP mode that the kernel console is using.
 */
class PearVGAFBTest : public IOService {
	OSDeclareDefaultStructors(PearVGAFBTest);
public:
	virtual bool start(IOService *provider) override;
};

OSDefineMetaClassAndStructors(PearVGA, IOService);
OSDefineMetaClassAndStructors(PearVGAFramebuffer, IOService);
OSDefineMetaClassAndStructors(PearVGAFramebufferUserClient, IOUserClient);
OSDefineMetaClassAndStructors(PearVGAFBTest, IOService);

bool
PearVGA::init(OSDictionary *dictionary)
{
	if (!super::init(dictionary)) {
		return false;
	}
	fFramebufferMap = NULL;
	fFramebuffer = NULL;
	fDisplay = NULL;
	fWidth = 0;
	fHeight = 0;
	fStride = 0;
	fLength = 0;
	fPhysicalBase = 0;
	fModeCount = 0;
	fVMware = false;
	fSvgaIndexPort = 0;
	fSvgaValuePort = 0;
	fSvgaFifoMap = NULL;
	fSvgaFifo = NULL;
	fSvgaLock = NULL;
	return true;
}

uint32_t
PearVGA::readSvgaRegister(uint32_t index) const
{
	outl(fSvgaIndexPort, index);
	__asm__ volatile("" ::: "memory");
	return inl(fSvgaValuePort);
}

void
PearVGA::writeSvgaRegister(uint32_t index, uint32_t value) const
{
	outl(fSvgaIndexPort, index);
	__asm__ volatile("" ::: "memory");
	outl(fSvgaValuePort, value);
	__asm__ volatile("" ::: "memory");
}

/*
 * VMware's 0405 SVGA-II device exposes its registers through BAR0 I/O and the
 * scanout through BAR1 memory. Only use the validated PCI scanner properties;
 * reject a bad aperture or malformed GOP mode instead of guessing at BARs.
 */
bool
PearVGA::startVMware(IOService *provider)
{
	OSNumber *bar0Base = OSDynamicCast(OSNumber, provider->getProperty("bar0-base"));
	OSNumber *bar0Size = OSDynamicCast(OSNumber, provider->getProperty("bar0-size"));
	OSNumber *bar0Kind = OSDynamicCast(OSNumber, provider->getProperty("bar0-kind"));
	OSNumber *fbBase = OSDynamicCast(OSNumber, provider->getProperty("bar1-host-base"));
	OSNumber *fbSize = OSDynamicCast(OSNumber, provider->getProperty("bar1-size"));
	OSNumber *fbIndex = OSDynamicCast(OSNumber,
	    provider->getProperty("bar1-memory-index"));
	OSNumber *fifoSize = OSDynamicCast(OSNumber,
	    provider->getProperty("bar2-size"));
	OSNumber *fifoIndex = OSDynamicCast(OSNumber,
	    provider->getProperty("bar2-memory-index"));
	uint16_t registerIndexPort = 0;
	uint16_t registerValuePort = 0;
	if (!bar0Base || !bar0Size || !bar0Kind || !fbBase || !fbSize ||
	    !fbIndex || !fifoSize || !fifoIndex ||
	    !pear_svga2_validate_register_bar(
	        bar0Base ? bar0Base->unsigned64BitValue() : 0,
	        bar0Size ? bar0Size->unsigned64BitValue() : 0,
	        bar0Kind ? bar0Kind->unsigned32BitValue() : 0,
	        &registerIndexPort, &registerValuePort) ||
	    fbIndex->unsigned32BitValue() >= provider->getDeviceMemoryCount() ||
	    fifoIndex->unsigned32BitValue() >= provider->getDeviceMemoryCount() ||
	    fbIndex->unsigned32BitValue() == fifoIndex->unsigned32BitValue() ||
	    fifoSize->unsigned64BitValue() < kSvgaFifoHeaderBytes +
	        kSvgaFifoMinimumBytes) {
		IOLog("PearVGA: VMware SVGA-II BAR metadata is incomplete or invalid\n");
		return false;
	}

	if (provider->callPlatformFunction("PearPCIUpdateCommand", false,
	    (void *)(uintptr_t)0x3, (void *)(uintptr_t)0, NULL, NULL) !=
	    kIOReturnSuccess) {
		IOLog("PearVGA: VMware PCI decode enable failed\n");
		return false;
	}
	uint32_t commandAndStatus = 0;
	if (!readConfigDword(provider, 0x04, &commandAndStatus) ||
	    (commandAndStatus & 0x7) != 0x3) {
		IOLog("PearVGA: VMware decode state invalid (command=0x%x)\n",
		    commandAndStatus & 0xffff);
		return false;
	}

	fSvgaIndexPort = registerIndexPort;
	fSvgaValuePort = registerValuePort;
	writeSvgaRegister(kSvgaId, kSvgaId2);
	if (readSvgaRegister(kSvgaId) != kSvgaId2) {
		IOLog("PearVGA: VMware SVGA-II version 2 negotiation failed\n");
		return false;
	}
	fFramebufferMap = provider->mapDeviceMemoryWithIndex(
	    fbIndex->unsigned32BitValue(), kIOMapDefaultCache);
	if (!fFramebufferMap || !fFramebufferMap->getVirtualAddress()) {
		IOLog("PearVGA: VMware framebuffer BAR1 could not be mapped\n");
		return false;
	}
	fSvgaFifoMap = provider->mapDeviceMemoryWithIndex(
	    fifoIndex->unsigned32BitValue(), kIOMapDefaultCache);
	if (!fSvgaFifoMap || !fSvgaFifoMap->getVirtualAddress() ||
	    fSvgaFifoMap->getLength() > fifoSize->unsigned64BitValue() ||
	    fSvgaFifoMap->getLength() < kSvgaFifoHeaderBytes +
	        kSvgaFifoMinimumBytes) {
		IOLog("PearVGA: VMware FIFO BAR2 could not be validated or mapped\n");
		if (fSvgaFifoMap) {
			fSvgaFifoMap->release();
			fSvgaFifoMap = NULL;
		}
		fFramebufferMap->release();
		fFramebufferMap = NULL;
		return false;
	}
	fSvgaFifo = (volatile uint32_t *)fSvgaFifoMap->getVirtualAddress();
	fSvgaLock = IOLockAlloc();
	if (!fSvgaLock) {
		IOLog("PearVGA: VMware FIFO lock allocation failed\n");
		return false;
	}

	/*
	 * SVGA-II can begin in legacy VGA compatibility mode. Re-enable linear
	 * scanout at the current GOP geometry; the firmware framebuffer mapping
	 * stays at the same BAR offset and is not replaced with another surface.
	 */
	uint32_t width = readSvgaRegister(kSvgaWidth);
	uint32_t height = readSvgaRegister(kSvgaHeight);
	if (width == 0 || height == 0) {
		width = 1024;
		height = 768;
	}
	writeSvgaRegister(kSvgaEnable, 0);
	writeSvgaRegister(kSvgaWidth, width);
	writeSvgaRegister(kSvgaHeight, height);
	writeSvgaRegister(kSvgaBitsPerPixel, 32);
	writeSvgaRegister(kSvgaEnable, 1);
	width = readSvgaRegister(kSvgaWidth);
	height = readSvgaRegister(kSvgaHeight);

	const uint64_t mappedSize = fFramebufferMap->getLength();
	const uint64_t declaredSize = fbSize->unsigned64BitValue();
	const uint64_t barHostBase = fbBase->unsigned64BitValue();
	const uint32_t depth = readSvgaRegister(kSvgaDepth);
	const uint32_t bitsPerPixel = readSvgaRegister(kSvgaBitsPerPixel);
	const uint32_t stride = readSvgaRegister(kSvgaBytesPerLine);
	const uint32_t framebufferOffset =
	    readSvgaRegister(kSvgaFramebufferOffset);
	const uint32_t framebufferSize = readSvgaRegister(kSvgaFramebufferSize);
	uint32_t usableLength = 0;
	if (mappedSize == 0 || mappedSize > declaredSize ||
	    !pear_svga2_validate_scanout(width, height, depth, bitsPerPixel,
	        stride, framebufferOffset, framebufferSize, mappedSize,
	        &usableLength) ||
	    barHostBase > UINT64_MAX - framebufferOffset ||
	    framebufferOffset > mappedSize) {
		IOLog("PearVGA: rejected VMware scanout %ux%u depth=%u bpp=%u "
		    "stride=%u offset=%u fb=%u BAR=%llu\n", width, height, depth,
		    bitsPerPixel, stride, framebufferOffset, framebufferSize,
		    (unsigned long long)mappedSize);
		fFramebufferMap->release();
		fFramebufferMap = NULL;
		return false;
	}

	fFramebuffer = (volatile uint32_t *)
	    (fFramebufferMap->getVirtualAddress() + framebufferOffset);
	fWidth = width;
	fHeight = height;
	fStride = stride;
	fLength = usableLength;
	fPhysicalBase = barHostBase + framebufferOffset;
	fModeCount = 1;
	fVMware = true;
	IOLog("PearVGA: preserving firmware text console on VMware SVGA-II\n");
	/*
	 * Configure the documented FIFO ring for SVGA_CMD_UPDATE. CPU framebuffer
	 * writes are not visible until the host is notified of the changed rect.
	 */
	const uint32_t fifoBytes = readSvgaRegister(19); /* SVGA_REG_MEM_SIZE */
	const uint32_t capabilities = readSvgaRegister(kSvgaCapabilities);
	const bool extendedFifo =
	    (capabilities & kSvgaCapExtendedFifo) != 0;
	const uint32_t registerCount = extendedFifo
	    ? readSvgaRegister(kSvgaMemRegs) : 0;
	uint32_t fifoMinimum = 0;
	if (!pear_svga2_fifo_minimum(fifoBytes, fSvgaFifoMap->getLength(),
	    extendedFifo, registerCount, &fifoMinimum)) {
		IOLog("PearVGA: rejected VMware FIFO bytes=%u mapped=%llu "
		    "extended=%u registers=%u capabilities=0x%x\n", fifoBytes,
		    (unsigned long long)fSvgaFifoMap->getLength(),
		    extendedFifo, registerCount, capabilities);
		return false;
	}
	writeSvgaRegister(kSvgaConfigDone, 0);
	fSvgaFifo[kSvgaFifoMin] = fifoMinimum;
	fSvgaFifo[kSvgaFifoMax] = fifoBytes;
	fSvgaFifo[kSvgaFifoNext] = fifoMinimum;
	fSvgaFifo[kSvgaFifoStop] = fifoMinimum;
	__asm__ volatile("sfence" ::: "memory");
	writeSvgaRegister(kSvgaConfigDone, 1);
	IOLog("PearVGA: VMware SVGA-II v2 GOP scanout %ux%u stride=%u "
	    "BAR1+0x%x length=%u capabilities=0x%x FIFO min=%u regs=%u\n",
	    fWidth, fHeight, fStride, framebufferOffset, fLength, capabilities,
	    fifoMinimum, registerCount);
	publishDisplay();
	return true;
}

bool
PearVGA::enableLinearMode(uint32_t width, uint32_t height)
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
	writeRegister(kDispiXres, (uint16_t)width);
	writeRegister(kDispiYres, (uint16_t)height);
	writeRegister(kDispiBpp, 32);
	writeRegister(kDispiVirtualWidth, (uint16_t)width);
	writeRegister(kDispiVirtualHeight, (uint16_t)height);
	writeRegister(kDispiXOffset, 0);
	writeRegister(kDispiYOffset, 0);
	/* Linear, no bank switching; keep existing memory contents. */
	writeRegister(kDispiEnable,
	    (uint16_t)(kDispiEnabled | kDispiLinear | kDispiNoClear));

	if (readRegister(kDispiXres) != width ||
	    readRegister(kDispiYres) != height ||
	    readRegister(kDispiBpp) != 32) {
		IOLog("PearVGA: adapter did not accept the %ux%ux32 mode\n",
		    width, height);
		return false;
	}
	IOLog("PearVGA: linear mode %ux%u x32 enabled\n", width, height);
	fWidth = width;
	fHeight = height;
	fStride = width * 4;
	fLength = fStride * height;
	return true;
}

/*
 * Read the live mode without changing it. The GOP console and the Bochs
 * interface share the same linear framebuffer, so a preserved firmware mode
 * can be described to display clients without a reset or a repaint.
 */
bool
PearVGA::loadGeometry()
{
	const uint32_t width = readRegister(kDispiXres);
	const uint32_t height = readRegister(kDispiYres);
	const uint32_t bpp = readRegister(kDispiBpp);
	const uint64_t stride = (uint64_t)width * 4;
	if (width < 640 || height < 480 || width > 4096 || height > 2160 ||
	    bpp != 32 || !fFramebufferMap || !fFramebuffer ||
	    stride * height > fFramebufferMap->getLength()) {
		IOLog("PearVGA: no describable 32-bit linear mode (%ux%u x%u)\n",
		    width, height, bpp);
		return false;
	}
	fWidth = width;
	fHeight = height;
	fStride = (uint32_t)stride;
	fLength = (uint32_t)(stride * height);
	fModeCount = 1;
	return true;
}

bool
PearVGA::start(IOService *provider)
{
	if (!super::start(provider) || !provider) {
		return false;
	}
	OSNumber *vendor = OSDynamicCast(OSNumber, provider->getProperty("vendor-id"));
	OSNumber *device = OSDynamicCast(OSNumber, provider->getProperty("device-id"));
	if (vendor && device && vendor->unsigned32BitValue() == 0x15ad &&
	    device->unsigned32BitValue() == 0x0405) {
		IOLog("PearVGA: matching VMware SVGA-II (15ad:0405)\n");
		if (!startVMware(provider)) return false;
		registerService();
		return true;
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

	fFramebufferMap = provider->mapDeviceMemoryWithIndex(
	    framebufferIndex->unsigned32BitValue(), kIOMapDefaultCache);
	if (!fFramebufferMap || !fFramebufferMap->getVirtualAddress()) {
		IOLog("PearVGA: could not map the framebuffer BAR\n");
		registerService();
		return true;
	}
	fFramebuffer = (volatile uint32_t *)fFramebufferMap->getVirtualAddress();
	OSNumber *physical = OSDynamicCast(OSNumber,
	    provider->getProperty("bar0-host-base"));
	if (physical) {
		fPhysicalBase = physical->unsigned64BitValue();
	}

	/*
	 * XNU has already mapped and acquired GOP. Do not reset the mode,
	 * clear the pixels or create an alias mapping over its framebuffer.
	 * The display service can still describe and map the live scanout.
	 */
	if (pear_video_console_uses_gop()) {
		IOLog("PearVGA: preserving firmware text console\n");
		if (loadGeometry()) publishDisplay();
		registerService();
		return true;
	}

	unsigned int paintTest = 0;
	if (!PE_parse_boot_argn("pear_vga_test", &paintTest, sizeof(paintTest)) ||
	    paintTest == 0) {
		IOLog("PearVGA: no GOP text console; leaving firmware mode unchanged\n");
		if (loadGeometry()) publishDisplay();
		registerService();
		return true;
	}

	if (fFramebufferMap->getLength() < (uint64_t)kWidth * kHeight * 4) {
		IOLog("PearVGA: framebuffer BAR is too small for the diagnostic mode\n");
		return false;
	}
	if (!enableLinearMode(kWidth, kHeight)) {
		return false;
	}
	fModeCount = sizeof(kModes) / sizeof(kModes[0]);

	/*
	 * Paint three solid bands plus a white 64-pixel block at a fixed offset. The
	 * marker is what the QEMU screendump test samples, so it must not be
	 * reachable by a stray gradient or leftover firmware content.
	 */
	for (uint32_t y = 0; y < fHeight; ++y) {
		for (uint32_t x = 0; x < fWidth; ++x) {
			uint32_t colour;
			if (y < fHeight / 3) {
				colour = 0x00202020U;
			} else if (y < (2 * fHeight) / 3) {
				colour = 0x00408040U;
			} else {
				colour = 0x00204080U;
			}
			if (x >= 64 && x < 128 && y >= 64 && y < 128) {
				colour = 0x00FFFFFFU;
			}
			fFramebuffer[y * fWidth + x] = colour;
		}
	}
	__asm__ volatile("" ::: "memory");

	IOLog("PearVGA: framebuffer painted %ux%u, marker at 64,64\n",
	    fWidth, fHeight);
	publishDisplay();
	registerService();
	return true;
}

/*
 * Display-service adapter. The VGA driver keeps its own class and mode policy;
 * this object only translates the shared call contract into driver methods.
 */
bool
PearVGA::displayInfo(PearFBInfo *out) const
{
	if (!out || !fFramebuffer || fWidth == 0 || fHeight == 0 ||
	    fModeCount == 0 || fWidth > UINT32_MAX / 4) {
		return false;
	}
	*out = {};
	out->width = fWidth;
	out->height = fHeight;
	out->stride = fStride;
	out->depth = 32;
	out->format = kPearFBPixelBGRX;
	out->modeCount = fModeCount;
	out->base = fPhysicalBase;
	out->length = fLength;
	return true;
}

bool
PearVGA::displayMode(uint32_t index, PearFBMode *out) const
{
	if (!out || index >= fModeCount) {
		return false;
	}
	if (fModeCount == 1) {
		out->width = fWidth;
		out->height = fHeight;
		out->reserved[0] = out->reserved[1] = 0;
		return true;
	}
	*out = kModes[index];
	return true;
}

bool
PearVGA::displaySetMode(uint32_t width, uint32_t height)
{
	/* The firmware GOP console is borrowed; mode policy stays with XNU. */
	if (pear_video_console_uses_gop()) {
		return width == fWidth && height == fHeight;
	}
	if (fVMware) {
		/* Firmware owns this mode; expose it read-only until a handoff exists. */
		return width == fWidth && height == fHeight;
	}
	bool advertised = false;
	for (uint32_t index = 0; index < sizeof(kModes) / sizeof(kModes[0]); ++index) {
		if (kModes[index].width == width && kModes[index].height == height) {
			advertised = true;
			break;
		}
	}
	if (!advertised || !enableLinearMode(width, height)) {
		return false;
	}
	fModeCount = sizeof(kModes) / sizeof(kModes[0]);
	fStride = width * 4;
	fLength = fStride * height;
	return true;
}

uint8_t *
PearVGA::displayPixels(uint32_t *length, uint32_t *stride) const
{
	if (!fFramebuffer || !fFramebufferMap || !length || !stride ||
	    fWidth == 0 || fHeight == 0) {
		return NULL;
	}
	*length = fLength;
	*stride = fStride;
	return (uint8_t *)fFramebuffer;
}

bool
PearVGA::displayPresent(const PearFBRect &rect) const
{
	if (!fFramebuffer || rect.width == 0 || rect.height == 0 ||
	    rect.x > fWidth || rect.y > fHeight ||
	    rect.width > fWidth - rect.x || rect.height > fHeight - rect.y) {
		return false;
	}
	/* Directly mapped linear memory: only the ordering barrier is needed. */
	__asm__ volatile("" ::: "memory");
	if (fVMware) {
		if (!fSvgaFifo || !fSvgaLock || !fSvgaFifoMap) return false;
		IOLockLock(fSvgaLock);
		const uint32_t fifoMin = fSvgaFifo[kSvgaFifoMin];
		const uint32_t fifoMax = fSvgaFifo[kSvgaFifoMax];
		/* Legacy SYNC drains every update. Never overwrite an unretired one. */
		const uint32_t next = fSvgaFifo[kSvgaFifoNext];
		const uint32_t stop = fSvgaFifo[kSvgaFifoStop];
		uint32_t publishedNext = 0;
		if (!pear_svga2_fifo_enqueue_update(fSvgaFifo,
		    fSvgaFifoMap->getLength(), fifoMin, fifoMax,
		    next, stop, rect.x, rect.y, rect.width, rect.height,
		    &publishedNext)) {
			IOLockUnlock(fSvgaLock);
			return false;
		}
		/*
		 * Publish NEXT_CMD only after the entire packet is visible. Updating
		 * it for each word would let the asynchronous host consume a partial
		 * UPDATE command, which the reference FIFO protocol forbids.
		 */
		__asm__ volatile("sfence" ::: "memory");
		fSvgaFifo[kSvgaFifoNext] = publishedNext;
		__asm__ volatile("" ::: "memory");
		writeSvgaRegister(kSvgaSync, 1);
		uint32_t spins = 1000000;
		while (readSvgaRegister(kSvgaBusy) != 0 && --spins != 0) {
			__asm__ volatile("pause");
		}
		const bool completed = spins != 0 &&
		    fSvgaFifo[kSvgaFifoStop] == publishedNext;
		IOLockUnlock(fSvgaLock);
		return completed;
	}
	return true;
}

void
PearVGA::publishDisplay()
{
	PearVGAFramebuffer *display = OSDynamicCast(PearVGAFramebuffer,
	    OSMetaClass::allocClassWithName("PearVGAFramebuffer"));
	if (!display) {
		IOLog("PearVGA: display service allocation failed\n");
		return;
	}
	if (!display->initForDevice(this) || !display->attach(this) ||
	    !display->start(this)) {
		IOLog("PearVGA: display service start failed\n");
		display->release();
		return;
	}
	fDisplay = display;
	display->registerService();
	IOLog("PearVGA: framebuffer service published %ux%u\n", fWidth, fHeight);
}

bool
PearVGAFramebuffer::initForDevice(PearVGA *device)
{
	if (!device || !super::init()) {
		return false;
	}
	fDevice = device;
	fOwner = NULL;
	fModeGeneration = 1;
	fLock = IOLockAlloc();
	if (!fLock) {
		return false;
	}
	setProperty("IOUserClientClass", "PearVGAFramebufferUserClient");
	setProperty("pearos,framebuffer", "vga-linear-gop");
	PearFBInfo info = {};
	if (device->displayInfo(&info)) {
		setProperty("width", info.width, 32);
		setProperty("height", info.height, 32);
		setProperty("stride", info.stride, 32);
		setProperty("depth", info.depth, 32);
		setProperty("format", info.format, 32);
		setProperty("framebuffer-base", info.base, 64);
		setProperty("framebuffer-length", info.length, 32);
	}
	return true;
}

/* Stop serial text mirroring only after WindowServer has mapped and acquired
 * the display. Other clients may map it without taking console ownership. */
IOReturn
PearVGAFramebuffer::setOwner(IOUserClient *client, bool acquire)
{
	IOLockLock(fLock);
	IOReturn result = kIOReturnSuccess;
	if (acquire && !fDevice) {
		result = kIOReturnOffline;
	} else if (acquire && fOwner && fOwner != client) {
		result = kIOReturnBusy;
	} else if (acquire && !fOwner) {
		fOwner = client;
		if (pear_video_console_uses_gop()) pear_console_set_mirror(NULL);
		IOLog("PearVGA: compositor acquired scanout\n");
	} else if (!acquire && fOwner == client) {
		fOwner = NULL;
		if (pear_video_console_uses_gop()) pear_console_set_mirror(pear_video_console_putc);
	}
	IOLockUnlock(fLock);
	return result;
}

void
PearVGAFramebuffer::invalidate()
{
	IOLockLock(fLock);
	fDevice = NULL;
	IOLockUnlock(fLock);
}

void
PearVGAFramebuffer::stop(IOService *provider)
{
	invalidate();
	super::stop(provider);
}

void
PearVGAFramebuffer::free(void)
{
	if (fLock) {
		IOLockFree(fLock);
		fLock = NULL;
	}
	super::free();
}

IOReturn
PearVGAFramebuffer::callPlatformFunction(const char *name, bool wait,
    void *a, void *b, void *c, void *d)
{
	if (!name) {
		return kIOReturnBadArgument;
	}
	const bool getInfo = !strcmp(name, kPearFBGetInfoFunction);
	const bool getModes = !strcmp(name, kPearFBGetModesFunction);
	const bool setMode = !strcmp(name, kPearFBSetModeFunction);
	const bool mapPixels = !strcmp(name, kPearFBMapPixelsFunction);
	const bool present = !strcmp(name, kPearFBPresentFunction);
	if (!getInfo && !getModes && !setMode && !mapPixels && !present) {
		return super::callPlatformFunction(name, wait, a, b, c, d);
	}
	if (!fLock) {
		return kIOReturnOffline;
	}
	IOLockLock(fLock);
	PearVGA *device = fDevice;
	IOReturn result = kIOReturnSuccess;
	if (!device) {
		result = kIOReturnOffline;
	} else if (getInfo) {
		result = device->displayInfo((PearFBInfo *)a)
		    ? kIOReturnSuccess : kIOReturnNotReady;
	} else if (getModes) {
		if (!a || !b) {
			result = kIOReturnBadArgument;
		} else {
			PearFBMode *modes = (PearFBMode *)a;
			const uint32_t capacity = c ? (uint32_t)(uintptr_t)c : 0;
			uint32_t count = 0;
			while (count < capacity &&
			    device->displayMode(count, &modes[count])) {
				++count;
			}
			*(uint32_t *)b = count;
		}
	} else if (setMode) {
		result = setModeLocked((uint32_t)(uintptr_t)a,
		    (uint32_t)(uintptr_t)b);
	} else if (mapPixels) {
		PearFBPixels *view = (PearFBPixels *)a;
		uint32_t length = 0;
		uint32_t stride = 0;
		uint8_t *bytes = view
		    ? device->displayPixels(&length, &stride) : NULL;
		if (!view) {
			result = kIOReturnBadArgument;
		} else if (!bytes) {
			result = kIOReturnNotReady;
		} else {
			view->bytes = bytes;
			view->length = length;
			view->stride = stride;
		}
	} else {
		PearFBRect *rect = (PearFBRect *)a;
		PearFBRect whole = {};
		if (!rect) {
			PearFBInfo info = {};
			if (device->displayInfo(&info)) {
				whole.width = info.width;
				whole.height = info.height;
				rect = &whole;
			}
		}
		result = rect && device->displayPresent(*rect)
		    ? kIOReturnSuccess : kIOReturnBadArgument;
	}
	IOLockUnlock(fLock);
	return result;
}

IOReturn
PearVGAFramebuffer::copyInfo(PearFBClientInfo *out, uint32_t *generation)
{
	if (!out || !fLock) return kIOReturnBadArgument;
	IOLockLock(fLock);
	PearFBInfo info = {};
	const bool valid = fDevice && fDevice->displayInfo(&info);
	if (valid) {
		out->width = info.width;
		out->height = info.height;
		out->stride = info.stride;
		out->depth = info.depth;
		out->format = info.format;
		out->modeCount = info.modeCount;
		out->length = info.length;
		out->modeGeneration = fModeGeneration;
		if (generation) *generation = fModeGeneration;
	}
	IOLockUnlock(fLock);
	return valid ? kIOReturnSuccess : kIOReturnNotReady;
}

IOReturn
PearVGAFramebuffer::copyModeCount(uint32_t *count)
{
	if (!count || !fLock) return kIOReturnBadArgument;
	IOLockLock(fLock);
	const bool valid = fDevice != NULL;
	*count = valid ? fDevice->displayModeCount() : 0;
	IOLockUnlock(fLock);
	return valid ? kIOReturnSuccess : kIOReturnNotReady;
}

IOReturn
PearVGAFramebuffer::copyMode(uint32_t index, PearFBMode *mode)
{
	if (!mode || !fLock) return kIOReturnBadArgument;
	IOLockLock(fLock);
	const bool valid = fDevice && fDevice->displayMode(index, mode);
	IOLockUnlock(fLock);
	return valid ? kIOReturnSuccess : kIOReturnBadArgument;
}

IOReturn
PearVGAFramebuffer::setModeLocked(uint32_t width, uint32_t height)
{
	if (!fDevice) {
		return kIOReturnOffline;
	}
	PearFBInfo previous = {};
	if (!fDevice->displayInfo(&previous)) {
		return kIOReturnNotReady;
	}
	if (!fDevice->displaySetMode(width, height)) {
		return kIOReturnUnsupported;
	}
	if (previous.width != width || previous.height != height) {
		++fModeGeneration;
		if (fModeGeneration == 0) {
			fModeGeneration = 1;
		}
	}
	PearFBInfo current = {};
	if (fDevice->displayInfo(&current)) {
		setProperty("width", current.width, 32);
		setProperty("height", current.height, 32);
		setProperty("stride", current.stride, 32);
		setProperty("depth", current.depth, 32);
		setProperty("format", current.format, 32);
		setProperty("framebuffer-base", current.base, 64);
		setProperty("framebuffer-length", current.length, 32);
	}
	return kIOReturnSuccess;
}

IOReturn
PearVGAFramebuffer::setMode(uint32_t width, uint32_t height)
{
	if (!fLock) return kIOReturnOffline;
	IOLockLock(fLock);
	const IOReturn result = setModeLocked(width, height);
	IOLockUnlock(fLock);
	return result;
}

IOReturn
PearVGAFramebuffer::present(const PearFBRect *rect, uint32_t generation)
{
	if (!fLock) return kIOReturnOffline;
	IOLockLock(fLock);
	PearFBInfo info = {};
	PearFBRect full = {};
	if (!rect && fDevice && fDevice->displayInfo(&info)) {
		full.width = info.width;
		full.height = info.height;
		rect = &full;
	}
	const bool valid = fDevice && generation == fModeGeneration && rect &&
	    fDevice->displayPresent(*rect);
	IOLockUnlock(fLock);
	return valid ? kIOReturnSuccess : kIOReturnBadArgument;
}

IOMemoryDescriptor *
PearVGAFramebuffer::copyFramebufferMemory(uint32_t *generation)
{
	if (!fLock) return NULL;
	IOLockLock(fLock);
	PearFBInfo info = {};
	IOMemoryDescriptor *memory = fDevice && fDevice->displayInfo(&info)
	    ? IOMemoryDescriptor::withPhysicalAddress(
	        (IOPhysicalAddress)info.base, info.length, kIODirectionInOut)
	    : NULL;
	if (memory && generation) *generation = fModeGeneration;
	IOLockUnlock(fLock);
	return memory;
}

bool
PearVGAFramebufferUserClient::initWithTask(task_t task, void *securityID,
    UInt32 type, OSDictionary *properties)
{
	if (task != kernel_task &&
	    clientHasPrivilege(securityID, kIOClientPrivilegeAdministrator) !=
	        kIOReturnSuccess) return false;
	return IOUserClient::initWithTask(task, securityID, type, properties);
}

bool
PearVGAFramebufferUserClient::start(IOService *provider)
{
	if (!IOUserClient::start(provider)) return false;
	fService = OSDynamicCast(PearVGAFramebuffer, provider);
	fGeneration = 0;
	if (!fService) return false;
	setProperty(kIOUserClientDefaultLockingKey, kOSBooleanTrue);
	setProperty(kIOUserClientDefaultLockingSetPropertiesKey, kOSBooleanTrue);
	setProperty(kIOUserClientDefaultLockingSingleThreadExternalMethodKey,
	    kOSBooleanTrue);
	return true;
}

void
PearVGAFramebufferUserClient::stop(IOService *provider)
{
	if (fService) fService->setOwner(this, false);
	fService = NULL;
	fGeneration = 0;
	IOUserClient::stop(provider);
}

IOReturn
PearVGAFramebufferUserClient::clientClose(void)
{
	if (!isInactive()) terminate();
	return kIOReturnSuccess;
}

IOReturn
PearVGAFramebufferUserClient::clientMemoryForType(UInt32 type,
    IOOptionBits *options, IOMemoryDescriptor **memory)
{
	if (!options || !memory || type != kPearFBUserClientMemoryScanout ||
	    !fService) return kIOReturnBadArgument;
	*options = 0;
	*memory = fService->copyFramebufferMemory(&fGeneration);
	if (!*memory) return kIOReturnNotReady;
	*options = kIOMapDefaultCache;
	return kIOReturnSuccess;
}

IOReturn
PearVGAFramebufferUserClient::getInfo(IOExternalMethodArguments *args)
{
	return args && args->structureOutput && fService
	    ? fService->copyInfo((PearFBClientInfo *)args->structureOutput, NULL)
	    : kIOReturnBadArgument;
}

IOReturn
PearVGAFramebufferUserClient::getModeCount(IOExternalMethodArguments *args)
{
	uint32_t count = 0;
	IOReturn result = args && args->scalarOutput && fService
	    ? fService->copyModeCount(&count) : kIOReturnBadArgument;
	if (result == kIOReturnSuccess) args->scalarOutput[0] = count;
	return result;
}

IOReturn
PearVGAFramebufferUserClient::getMode(IOExternalMethodArguments *args)
{
	return args && args->scalarInput && args->structureOutput && fService
	    ? fService->copyMode((uint32_t)args->scalarInput[0],
	        (PearFBMode *)args->structureOutput) : kIOReturnBadArgument;
}

IOReturn
PearVGAFramebufferUserClient::setMode(IOExternalMethodArguments *args)
{
	if (!args || !args->scalarInput || !fService ||
	    args->scalarInput[0] > UINT32_MAX || args->scalarInput[1] > UINT32_MAX)
		return kIOReturnBadArgument;
	fGeneration = 0;
	return fService->setMode((uint32_t)args->scalarInput[0],
	    (uint32_t)args->scalarInput[1]);
}

IOReturn
PearVGAFramebufferUserClient::present(IOExternalMethodArguments *args)
{
	if (!args || !args->structureInput || !fService || !fGeneration)
		return kIOReturnNotReady;
	return fService->present((PearFBRect *)args->structureInput, fGeneration);
}

static IOReturn
pearVgaAcquireDisplay(OSObject *target, void *, IOExternalMethodArguments *)
{
	PearVGAFramebufferUserClient *client =
	    OSDynamicCast(PearVGAFramebufferUserClient, target);
	return client ? client->acquireDisplay() : kIOReturnBadArgument;
}

static IOReturn
pearVgaGetInfo(OSObject *target, void *, IOExternalMethodArguments *args)
{
	PearVGAFramebufferUserClient *client =
	    OSDynamicCast(PearVGAFramebufferUserClient, target);
	return client ? client->getInfo(args) : kIOReturnBadArgument;
}

static IOReturn
pearVgaGetModeCount(OSObject *target, void *, IOExternalMethodArguments *args)
{
	PearVGAFramebufferUserClient *client =
	    OSDynamicCast(PearVGAFramebufferUserClient, target);
	return client ? client->getModeCount(args) : kIOReturnBadArgument;
}

static IOReturn
pearVgaGetMode(OSObject *target, void *, IOExternalMethodArguments *args)
{
	PearVGAFramebufferUserClient *client =
	    OSDynamicCast(PearVGAFramebufferUserClient, target);
	return client ? client->getMode(args) : kIOReturnBadArgument;
}

static IOReturn
pearVgaSetMode(OSObject *target, void *, IOExternalMethodArguments *args)
{
	PearVGAFramebufferUserClient *client =
	    OSDynamicCast(PearVGAFramebufferUserClient, target);
	return client ? client->setMode(args) : kIOReturnBadArgument;
}

static IOReturn
pearVgaPresent(OSObject *target, void *, IOExternalMethodArguments *args)
{
	PearVGAFramebufferUserClient *client =
	    OSDynamicCast(PearVGAFramebufferUserClient, target);
	return client ? client->present(args) : kIOReturnBadArgument;
}

IOReturn
PearVGAFramebufferUserClient::externalMethod(uint32_t selector,
    IOExternalMethodArguments *args, IOExternalMethodDispatch *, OSObject *,
    void *)
{
	static IOExternalMethodDispatch methods[] = {
		{ .function = pearVgaGetInfo, .checkScalarInputCount = 0,
		  .checkStructureInputSize = 0, .checkScalarOutputCount = 0,
		  .checkStructureOutputSize = sizeof(PearFBClientInfo) },
		{ .function = pearVgaGetModeCount, .checkScalarInputCount = 0,
		  .checkStructureInputSize = 0, .checkScalarOutputCount = 1,
		  .checkStructureOutputSize = 0 },
		{ .function = pearVgaGetMode, .checkScalarInputCount = 1,
		  .checkStructureInputSize = 0, .checkScalarOutputCount = 0,
		  .checkStructureOutputSize = sizeof(PearFBMode) },
		{ .function = pearVgaSetMode, .checkScalarInputCount = 2,
		  .checkStructureInputSize = 0, .checkScalarOutputCount = 0,
		  .checkStructureOutputSize = 0 },
		{ .function = pearVgaPresent, .checkScalarInputCount = 0,
		  .checkStructureInputSize = sizeof(PearFBRect),
		  .checkScalarOutputCount = 0, .checkStructureOutputSize = 0 },
		{ .function = pearVgaAcquireDisplay },
	};
	if (!args || selector >= sizeof(methods) / sizeof(methods[0]))
		return kIOReturnBadArgument;
	return IOUserClient::externalMethod(selector, args, &methods[selector],
	    this, NULL);
}

bool
PearVGAFBTest::start(IOService *provider)
{
	if (!provider || !super::start(provider)) {
		return false;
	}
	if (!provider->open(this)) {
		IOLog("PearVGAFBTest: display service is busy\n");
		return false;
	}
	PearFBInfo info = {};
	PearFBMode modes[kPearFBMaxModes] = {};
	PearFBPixels view = {};
	uint32_t count = 0;
	bool ok = provider->callPlatformFunction(kPearFBGetInfoFunction, false,
	    &info, NULL, NULL, NULL) == kIOReturnSuccess &&
	    info.width >= 640 && info.height >= 480 &&
	    info.stride >= info.width * 4 && info.depth == 32 &&
	    info.format == kPearFBPixelBGRX && info.base != 0 &&
	    info.length >= (uint64_t)info.stride * info.height &&
	    provider->callPlatformFunction(kPearFBGetModesFunction, false, modes,
	    &count, (void *)(uintptr_t)kPearFBMaxModes, NULL) == kIOReturnSuccess &&
	    count != 0 && count <= kPearFBMaxModes &&
	    provider->callPlatformFunction(kPearFBMapPixelsFunction, false, &view,
	    NULL, NULL, NULL) == kIOReturnSuccess && view.bytes &&
	    view.length >= info.length && view.stride == info.stride &&
	    provider->callPlatformFunction(kPearFBSetModeFunction, false,
	    (void *)(uintptr_t)info.width, (void *)(uintptr_t)info.height,
	    NULL, NULL) == kIOReturnSuccess &&
	    provider->callPlatformFunction(kPearFBPresentFunction, false, NULL,
	    NULL, NULL, NULL) == kIOReturnSuccess;
	if (ok) {
		IOLog("PearVGAFBTest: %ux%u service verified, base 0x%llx modes=%u\n",
		    info.width, info.height, (unsigned long long)info.base, count);
	} else {
		IOLog("PearVGAFBTest: framebuffer service contract failed\n");
	}
	provider->close(this);
	return ok;
}

void
PearVGA::stop(IOService *provider)
{
	if (fDisplay) {
		PearVGAFramebuffer *display = OSDynamicCast(PearVGAFramebuffer, fDisplay);
		if (display) {
			display->invalidate();
			display->terminate(kIOServiceSynchronous);
			display->release();
		}
		fDisplay = NULL;
	}
	if (fFramebufferMap) {
		fFramebufferMap->release();
		fFramebufferMap = NULL;
	}
	if (fSvgaFifoMap) {
		fSvgaFifoMap->release();
		fSvgaFifoMap = NULL;
	}
	fSvgaFifo = NULL;
	if (fSvgaLock) {
		IOLockFree(fSvgaLock);
		fSvgaLock = NULL;
	}
	fFramebuffer = NULL;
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
