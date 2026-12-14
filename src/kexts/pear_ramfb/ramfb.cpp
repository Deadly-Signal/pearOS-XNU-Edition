/* SPDX-License-Identifier: MIT
 *
 * QEMU RAMFB driver over the fw_cfg device.
 *
 * RAMFB is a firmware-configured framebuffer: the guest gives QEMU a physical
 * address and a description through the fw_cfg file `etc/ramfb`, and the host
 * maps that guest RAM as a scanout.
 *
 * Two fw_cfg details drive this implementation:
 *
 *   - On x86 the selector/data registers are 16/8-bit I/O ports at 0x510/0x511,
 *     and the data port is an in-order byte stream. Reads therefore use 8-bit
 *     accesses only, which keeps every field's byte order well defined.
 *   - Since QEMU 2.4 direct writes to the data port are ignored; writes happen
 *     through the DMA interface at port 0x514. RAMFB's `etc/ramfb` item is
 *     read-only for ordinary access, so publishing the configuration must use
 *     that DMA write path.
 *
 * Distribution disk images do not carry fw_cfg at run time, so the item is
 * supplied by the QEMU command line (`-device ramfb`), which is also what makes
 * the item writable.
 */
#include <mach/kmod.h>
#include <libkern/libkern.h>
#include <IOKit/IODMACommand.h>
#include <IOKit/IOBufferMemoryDescriptor.h>
#include <IOKit/IOLib.h>
#include <IOKit/IOService.h>
#include <kern/task.h>
#include <stdint.h>
#include <string.h>

/* fw_cfg x86 I/O ports. Selector and data overlap: data is selector + 1. */
static constexpr uint16_t kFwCfgSelector = 0x510;
static constexpr uint16_t kFwCfgData = 0x511;
static constexpr uint16_t kFwCfgDmaAddress = 0x514;

/* Well-known selectors. */
static constexpr uint16_t kFwCfgSignature = 0x0000;
static constexpr uint16_t kFwCfgId = 0x0001;
static constexpr uint16_t kFwCfgFileDir = 0x0019;

/* FW_CFG_ID feature bits. */
static constexpr uint32_t kFwCfgIdDma = 1U << 1;

/* DMA access control bits. */
static constexpr uint32_t kDmaControlError = 1U << 0;
static constexpr uint32_t kDmaControlRead = 1U << 1;
static constexpr uint32_t kDmaControlSelect = 1U << 3;
static constexpr uint32_t kDmaControlWrite = 1U << 4;

/* DRM_FORMAT_XRGB8888 as the big-endian fourcc QEMU expects ("XR24"). */
static constexpr uint32_t kDrmFormatXrgb8888 = 0x34325258;

/*
 * Match QEMU's default console size. The firmware's VGA scanout also defaults to
 * 1280x800, so publishing the same geometry keeps RAMFB capable of replacing it
 * as the active console instead of being scaled into a corner.
 */
static constexpr uint32_t kWidth = 1280;
static constexpr uint32_t kHeight = 800;

static const char kRamfbFileName[] = "etc/ramfb";
static constexpr uint32_t kFileEntrySize = 64;

struct FwCfgDmaAccess {
	uint32_t control;
	uint32_t length;
	uint64_t address;
};

/* The 28-byte descriptor QEMU's ramfb.c parses. */
struct RamfbConfig {
	uint32_t addressHigh;
	uint32_t addressLow;
	uint32_t fourcc;
	uint32_t flags;
	uint32_t width;
	uint32_t height;
	uint32_t stride;
};

static inline void
outw(uint16_t port, uint16_t value)
{
	__asm__ volatile("outw %0, %w1" : : "a"(value), "d"(port));
}

static inline void
outb(uint16_t port, uint8_t value)
{
	__asm__ volatile("outb %0, %w1" : : "a"(value), "d"(port));
}

static inline uint8_t
inb(uint16_t port)
{
	uint8_t value;
	__asm__ volatile("inb %w1, %0" : "=a"(value) : "d"(port));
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

/* Selector writes are 16-bit little-endian on I/O ports. */
static void
fwCfgSelect(uint16_t selector)
{
	outw(kFwCfgSelector, selector);
	__asm__ volatile("" ::: "memory");
}

/* Data-port reads are a byte stream: every field is assembled here explicitly. */
static void
fwCfgReadBytes(void *dest, uint32_t length)
{
	uint8_t *bytes = (uint8_t *)dest;
	for (uint32_t index = 0; index < length; ++index) {
		bytes[index] = inb(kFwCfgData);
	}
}

static uint32_t
readBe32(const uint8_t *bytes)
{
	return ((uint32_t)bytes[0] << 24) | ((uint32_t)bytes[1] << 16) |
	    ((uint32_t)bytes[2] << 8) | bytes[3];
}

static uint16_t
readBe16(const uint8_t *bytes)
{
	return (uint16_t)(((uint16_t)bytes[0] << 8) | bytes[1]);
}

/*
 * Keep the framebuffer alive for the kext's lifetime: the host reads it
 * continuously as a scanout, so it must not be freed.
 */
static IOBufferMemoryDescriptor *gFramebuffer;
static IODMACommand *gFramebufferCommand;
static uint64_t gFramebufferAddress;
static IOBufferMemoryDescriptor *gAccessMemory;
static IODMACommand *gAccessCommand;
static uint64_t gAccessAddress;
static uint16_t gRamfbSelector;

static void
clearDmaState()
{
	if (gFramebufferCommand) {
		(void)gFramebufferCommand->clearMemoryDescriptor(true);
		gFramebufferCommand->release();
		gFramebufferCommand = NULL;
	}
	if (gFramebuffer) {
		gFramebuffer->release();
		gFramebuffer = NULL;
	}
	if (gAccessCommand) {
		(void)gAccessCommand->clearMemoryDescriptor(true);
		gAccessCommand->release();
		gAccessCommand = NULL;
	}
	if (gAccessMemory) {
		gAccessMemory->release();
		gAccessMemory = NULL;
	}
}

/* Map a page and return its device-visible address, or 0 on failure. */
static uint64_t
allocateDmaPage(IOBufferMemoryDescriptor **memory, IODMACommand **command,
    uint8_t **bytes, uint32_t length)
{
	/*
	 * RAMFB hands QEMU a single physical base address, so the pixels must live in
	 * one physically contiguous run. Requesting contiguity is discouraged for
	 * general use, but a 4 MiB scanout legitimately needs it, and a failure is
	 * reported rather than silently mapped wrong.
	 */
	*memory = IOBufferMemoryDescriptor::inTaskWithOptions(kernel_task,
	    kIODirectionInOut | kIOMemoryPhysicallyContiguous, length, 4096);
	*command = IODMACommand::withSpecification(
	    kIODMACommandOutputHost64, 64, 0, IODMACommand::kMapped, 0, 1);
	if (!*memory || !*command ||
	    (*command)->setMemoryDescriptor(*memory, true) != kIOReturnSuccess) {
		return 0;
	}
	IODMACommand::Segment64 segment = {};
	UInt32 segmentCount = 1;
	UInt64 offset = 0;
	if ((*command)->gen64IOVMSegments(&offset, &segment, &segmentCount) !=
	    kIOReturnSuccess || segmentCount != 1) {
		return 0;
	}
	*bytes = (uint8_t *)(*memory)->getBytesNoCopy();
	if (!*bytes) {
		return 0;
	}
	memset(*bytes, 0, length);
	return segment.fIOVMAddr;
}

/*
 * Read an fw_cfg item through the DMA interface. Streaming large items (the file
 * directory, and the RAMFB descriptor write) through the byte port is slow and
 * only defined for 8-bit accesses; the DMA interface is the documented bulk path
 * and, importantly, the only path that can write an item.
 */
static bool
fwCfgDmaTransfer(uint16_t selector, bool write, uint8_t *buffer, uint32_t length)
{
	if (!gAccessMemory || length == 0 || length > 4096 - sizeof(FwCfgDmaAccess)) {
		return false;
	}
	uint8_t *accessBytes = (uint8_t *)gAccessMemory->getBytesNoCopy();
	FwCfgDmaAccess *access = (FwCfgDmaAccess *)accessBytes;
	uint8_t *data = accessBytes + sizeof(FwCfgDmaAccess);
	if (write) {
		memcpy(data, buffer, length);
	} else {
		memset(data, 0, length);
	}

	const uint32_t control = ((uint32_t)selector << 16) | kDmaControlSelect |
	    (write ? kDmaControlWrite : kDmaControlRead);
	const uint64_t dataAddress = gAccessAddress + sizeof(FwCfgDmaAccess);
	/*
	 * QEMU maps the descriptor as a native host structure, so the fields are
	 * little-endian here even though the *register* holding its address is
	 * documented as big-endian. Byte-swapping the fields makes QEMU decode a
	 * nonsense control word and never complete the operation.
	 */
	/* DMA descriptor fields and the address register are big-endian. */
	access->control = (uint32_t)__builtin_bswap32(control);
	access->length = (uint32_t)__builtin_bswap32(length);
	access->address = __builtin_bswap64(dataAddress);
	(void)gAccessCommand->synchronize(kIODirectionOut);
	__asm__ volatile("" ::: "memory");

	outl(kFwCfgDmaAddress,
	    (uint32_t)__builtin_bswap32((uint32_t)(gAccessAddress >> 32)));
	outl(kFwCfgDmaAddress + 4,
	    (uint32_t)__builtin_bswap32((uint32_t)gAccessAddress));
	__asm__ volatile("" ::: "memory");

	for (unsigned int attempt = 0; attempt < 10000; ++attempt) {
		(void)gAccessCommand->synchronize(kIODirectionIn);
		const uint32_t controlNow =
		    (uint32_t)__builtin_bswap32(access->control);
		if (controlNow == 0) {
			if (!write) {
				memcpy(buffer, data, length);
			}
			return true;
		}
		if ((controlNow & 0xFFU) != 0) {
			IOLog("PearRamfb: fw_cfg DMA rejected sel 0x%x control 0x%x len %u\n",
			    (unsigned)selector, (unsigned)controlNow,
			    (unsigned)length);
			return false;
		}
		IOSleep(1);
	}
	IOLog("PearRamfb: fw_cfg DMA timed out for selector 0x%x\n",
	    (unsigned)selector);
	return false;
}

static bool
findRamfbFile()
{
	fwCfgSelect(kFwCfgSignature);
	uint8_t signature[4] = {};
	fwCfgReadBytes(signature, sizeof(signature));
	if (memcmp(signature, "QEMU", 4) != 0) {
		IOLog("PearRamfb: fw_cfg is not present\n");
		return false;
	}

	fwCfgSelect(kFwCfgId);
	uint8_t idBytes[4] = {};
	fwCfgReadBytes(idBytes, sizeof(idBytes));
	const uint32_t features = (uint32_t)idBytes[0] |
	    ((uint32_t)idBytes[1] << 8) |
	    ((uint32_t)idBytes[2] << 16) |
	    ((uint32_t)idBytes[3] << 24);
	if ((features & kFwCfgIdDma) == 0) {
		IOLog("PearRamfb: fw_cfg has no DMA interface (id 0x%x)\n",
		    (unsigned)features);
		return false;
	}

	/*
	 * The file directory is a big-endian count followed by 64-byte entries. Read
	 * it through the DMA interface: the directory is larger than the byte port's
	 * useful window on q35 and DMA is the documented bulk path.
	 */
	/*
	 * QEMU rejects a DMA read longer than the selected item, so the 4-byte count
	 * is fetched first and the directory is then read at its exact size.
	 */
	uint8_t countBytes[4] = {};
	fwCfgSelect(kFwCfgFileDir);
	fwCfgReadBytes(countBytes, sizeof(countBytes));
	const uint32_t count = readBe32(countBytes);
	const uint32_t directorySize = 4 + count * kFileEntrySize;
	if (count == 0 || directorySize > 4096 - sizeof(FwCfgDmaAccess)) {
		IOLog("PearRamfb: fw_cfg directory size %u is unusable\n",
		    (unsigned)directorySize);
		return false;
	}
	uint8_t directory[4096 - sizeof(FwCfgDmaAccess)] = {};
	if (!fwCfgDmaTransfer(kFwCfgFileDir, false, directory, directorySize)) {
		IOLog("PearRamfb: cannot read the fw_cfg file directory\n");
		return false;
	}
	printf("PearRamfb: fw_cfg id 0x%x file count %u\n",
	    (unsigned)features, (unsigned)count);
	for (uint32_t index = 0; index < count && index < 63; ++index) {
		const uint8_t *entry = directory + 4 + index * kFileEntrySize;
		const uint32_t size = readBe32(entry);
		const uint16_t select = readBe16(entry + 4);
		/*
		 * A zero size is not a terminator: `bios-geometry` is a legitimate empty
		 * item, and the directory length already bounds this walk.
		 */
		const char *name = (const char *)(entry + 8);
		if (strncmp(name, kRamfbFileName, sizeof(kRamfbFileName)) == 0) {
			IOLog("PearRamfb: found %s (%u bytes, select 0x%x)\n",
			    kRamfbFileName, (unsigned)size, (unsigned)select);
			gRamfbSelector = select;
			return size >= sizeof(RamfbConfig);
		}
	}
	IOLog("PearRamfb: fw_cfg has no %s item\n", kRamfbFileName);
	return false;
}

static bool
ramfbConfigure()
{
	/*
	 * The DMA access page has to exist before the file directory can be read,
	 * because both the directory read and the later descriptor write use it.
	 */
	uint8_t *accessBytes = NULL;
	gAccessAddress = allocateDmaPage(&gAccessMemory, &gAccessCommand,
	    &accessBytes, 4096);
	if (gAccessAddress == 0) {
		IOLog("PearRamfb: cannot allocate the fw_cfg DMA page\n");
		return false;
	}
	if (!findRamfbFile()) {
		return false;
	}

	const uint32_t stride = kWidth * 4;
	/*
	 * QEMU maps exactly `stride * (height - 1) + width * bpp / 8` bytes and
	 * refuses the scanout if the guest buffer is larger (physical_memory_map
	 * returns a smaller mapping). Allocating more than the descriptor needs makes
	 * the publish silently fail, so size the buffer to that exact formula.
	 */
	const uint32_t length = stride * (kHeight - 1) + kWidth * 4;
	uint8_t *framebufferBytes = NULL;
	gFramebufferAddress = allocateDmaPage(&gFramebuffer,
	    &gFramebufferCommand, &framebufferBytes, length);
	if (gFramebufferAddress == 0) {
		IOLog("PearRamfb: cannot allocate the framebuffer\n");
		return false;
	}

	/* Paint: dark blue field, a green band, and a white marker block. */
	for (uint32_t y = 0; y < kHeight; ++y) {
		for (uint32_t x = 0; x < kWidth; ++x) {
			uint32_t colour = 0x00102040U; /* XRGB8888: dark blue */
			if (y >= kHeight / 2 && y < kHeight / 2 + 120) {
				colour = 0x00408040U;    /* green band */
			}
			if (x >= 32 && x < 96 && y >= 32 && y < 96) {
				colour = 0x00FFFFFFU;    /* white marker */
			}
			memcpy(framebufferBytes + y * stride + x * 4, &colour, 4);
		}
	}
	(void)gFramebufferCommand->synchronize(kIODirectionOut);

	/*
	 * Publish the configuration to the host. The 28-byte descriptor is
	 * big-endian, and bit 14 of the selector requests write access.
	 */
	uint8_t encoded[28];
	const uint32_t words[7] = {
		(uint32_t)(gFramebufferAddress >> 32),
		(uint32_t)gFramebufferAddress,
		kDrmFormatXrgb8888,
		0,
		kWidth,
		kHeight,
		stride,
	};
	for (unsigned int field = 0; field < 7; ++field) {
		encoded[field * 4 + 0] = (uint8_t)(words[field] >> 24);
		encoded[field * 4 + 1] = (uint8_t)(words[field] >> 16);
		encoded[field * 4 + 2] = (uint8_t)(words[field] >> 8);
		encoded[field * 4 + 3] = (uint8_t)words[field];
	}
	const uint16_t writeSelector = (uint16_t)(0x4000 | gRamfbSelector);
	if (!fwCfgDmaTransfer(writeSelector, true, encoded, sizeof(encoded))) {
		IOLog("PearRamfb: RAMFB configuration write failed\n");
		return false;
	}

	IOLog("PearRamfb: RAMFB active %ux%u stride %u phys 0x%llx\n",
	    kWidth, kHeight, stride, (unsigned long long)gFramebufferAddress);
	return true;
}

static kern_return_t
pear_ramfb_start(kmod_info_t *info, void *data)
{
	printf("PearRamfb: kext loaded (id %u)\n", info->id);
	if (!ramfbConfigure()) {
		printf("PearRamfb: RAMFB setup failed\n");
		clearDmaState();
	}
	return KERN_SUCCESS;
}

static kern_return_t
pear_ramfb_stop(kmod_info_t *info, void *data)
{
	clearDmaState();
	printf("PearRamfb: kext unloaded (id %u)\n", info->id);
	return KERN_SUCCESS;
}

KMOD_EXPLICIT_DECL(pear_ramfb, "0.1.0", pear_ramfb_start, pear_ramfb_stop);
