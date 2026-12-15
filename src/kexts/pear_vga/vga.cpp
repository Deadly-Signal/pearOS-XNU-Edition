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
#include <pearos/pear_framebuffer.h>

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

class PearVGA : public IOService {
	OSDeclareDefaultStructors(PearVGA);

	IOMemoryMap *fFramebufferMap;
	volatile uint32_t *fFramebuffer;
	IOService *fDisplay;	/* published PearVGAFramebuffer, not retained */
	uint32_t fWidth;
	uint32_t fHeight;
	uint64_t fPhysicalBase;
	uint8_t fModeCount;

	bool enableLinearMode(uint32_t width, uint32_t height);
	bool loadGeometry();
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
 * The VGA fallback publishes the same stable call contract as other pearOS
 * scanouts, but under its own class. It never owns the long-term display
 * policy and cannot be mistaken for the VirtIO GPU service.
 */
class PearVGAFramebuffer : public IOService {
	OSDeclareDefaultStructors(PearVGAFramebuffer);

	PearVGA *fDevice;

public:
	bool initForDevice(PearVGA *device);
	void invalidate();
	virtual IOReturn callPlatformFunction(const char *functionName,
	    bool waitForFunction, void *param1, void *param2,
	    void *param3, void *param4) override;
	virtual void stop(IOService *provider) override;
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
	fPhysicalBase = 0;
	fModeCount = 0;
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
	fModeCount = 1;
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
	out->stride = fWidth * 4;
	out->depth = 32;
	out->format = kPearFBPixelBGRX;
	out->modeCount = fModeCount;
	out->base = fPhysicalBase;
	out->length = out->stride * fHeight;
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
	return true;
}

uint8_t *
PearVGA::displayPixels(uint32_t *length, uint32_t *stride) const
{
	if (!fFramebuffer || !fFramebufferMap || !length || !stride ||
	    fWidth == 0 || fHeight == 0) {
		return NULL;
	}
	*length = (uint32_t)fFramebufferMap->getLength();
	*stride = fWidth * 4;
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

void
PearVGAFramebuffer::invalidate()
{
	fDevice = NULL;
}

void
PearVGAFramebuffer::stop(IOService *)
{
	fDevice = NULL;
}

IOReturn
PearVGAFramebuffer::callPlatformFunction(const char *name, bool wait,
    void *a, void *b, void *c, void *d)
{
	if (!name) {
		return kIOReturnBadArgument;
	}
	PearVGA *device = fDevice;
	if (!device) {
		return kIOReturnOffline;
	}
	const bool getInfo = !strcmp(name, kPearFBGetInfoFunction);
	const bool getModes = !strcmp(name, kPearFBGetModesFunction);
	const bool setMode = !strcmp(name, kPearFBSetModeFunction);
	const bool mapPixels = !strcmp(name, kPearFBMapPixelsFunction);
	const bool present = !strcmp(name, kPearFBPresentFunction);
	if (!getInfo && !getModes && !setMode && !mapPixels && !present) {
		return super::callPlatformFunction(name, wait, a, b, c, d);
	}
	if (getInfo) {
		return device->displayInfo((PearFBInfo *)a) ? kIOReturnSuccess
		    : kIOReturnNotReady;
	}
	if (getModes) {
		if (!a || !b) {
			return kIOReturnBadArgument;
		}
		PearFBMode *modes = (PearFBMode *)a;
		const uint32_t capacity = c ? (uint32_t)(uintptr_t)c : 0;
		uint32_t count = 0;
		while (count < capacity && device->displayMode(count, &modes[count])) {
			++count;
		}
		*(uint32_t *)b = count;
		return kIOReturnSuccess;
	}
	if (setMode) {
		const uint32_t width = (uint32_t)(uintptr_t)a;
		const uint32_t height = (uint32_t)(uintptr_t)b;
		return device->displaySetMode(width, height) ? kIOReturnSuccess
		    : kIOReturnUnsupported;
	}
	if (mapPixels) {
		PearFBPixels *view = (PearFBPixels *)a;
		uint32_t length = 0;
		uint32_t stride = 0;
		uint8_t *bytes = view ? device->displayPixels(&length, &stride) : NULL;
		if (!view) {
			return kIOReturnBadArgument;
		}
		if (!bytes) {
			return kIOReturnNotReady;
		}
		view->bytes = bytes;
		view->length = length;
		view->stride = stride;
		return kIOReturnSuccess;
	}
	PearFBRect *rect = (PearFBRect *)a;
	PearFBRect whole = {};
	if (!rect) {
		PearFBInfo info = {};
		if (!device->displayInfo(&info)) {
			return kIOReturnNotReady;
		}
		whole.width = info.width;
		whole.height = info.height;
		rect = &whole;
	}
	return device->displayPresent(*rect) ? kIOReturnSuccess : kIOReturnBadArgument;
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
