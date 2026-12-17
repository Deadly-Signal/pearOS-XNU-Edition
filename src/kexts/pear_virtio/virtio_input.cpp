/* SPDX-License-Identifier: MIT
 * VirtIO input event queue for keyboards, mice and absolute pointers.
 */
#include <mach/kmod.h>
#include "virtio_common.h"
#include <pearos/pear_hid.h>

using namespace pearvirtio;
#define super IOService

namespace {
/* Thirty-two descriptors plus both split-ring indices fit in one DMA page. */
constexpr uint16_t kEventSlots = 32;
constexpr uint64_t kVersion1 = 1ULL << 32;
constexpr uint16_t kEventSyn = 0;
constexpr uint16_t kEventKey = 1;
constexpr uint16_t kEventRelative = 2;
constexpr uint16_t kEventAbsolute = 3;
constexpr uint16_t kSynReport = 0;
constexpr uint16_t kKeyBtnLeft = 0x110;
constexpr uint16_t kKeyBtnRight = 0x111;
constexpr uint16_t kKeyBtnMiddle = 0x112;
constexpr uint16_t kKeyBtnTask = 0x117;
constexpr uint16_t kRelX = 0;
constexpr uint16_t kRelY = 1;
constexpr uint16_t kRelHWheel = 6;
constexpr uint16_t kRelWheel = 8;

uint16_t linuxKeyToHID(uint16_t code)
{
	switch (code) {
	case 1: return 0x29; /* Escape */
	case 2: return 0x1e; case 3: return 0x1f; case 4: return 0x20;
	case 5: return 0x21; case 6: return 0x22; case 7: return 0x23;
	case 8: return 0x24; case 9: return 0x25; case 10: return 0x26;
	case 11: return 0x27; case 14: return 0x2a; case 15: return 0x2b;
	case 16: return 0x14; case 17: return 0x1a; case 18: return 0x08;
	case 19: return 0x15; case 20: return 0x17; case 21: return 0x1c;
	case 22: return 0x18; case 23: return 0x0c; case 24: return 0x12;
	case 25: return 0x13; case 26: return 0x2f; case 27: return 0x30;
	case 28: return 0x28; case 30: return 0x04; case 31: return 0x16;
	case 32: return 0x07; case 33: return 0x09; case 34: return 0x0a;
	case 35: return 0x0b; case 36: return 0x0d; case 37: return 0x0e;
	case 38: return 0x0f; case 39: return 0x33; case 40: return 0x34;
	case 41: return 0x35; case 42: return 0xe1; case 43: return 0x31;
	case 44: return 0x1d; case 45: return 0x1b; case 46: return 0x06;
	case 47: return 0x19; case 48: return 0x05; case 49: return 0x11;
	case 50: return 0x10; case 51: return 0x36; case 52: return 0x37;
	case 53: return 0x38; case 54: return 0xe5; case 55: return 0x55;
	case 56: return 0xe2; case 57: return 0x2c; case 58: return 0x39;
	case 59: return 0x3a; case 60: return 0x3b; case 61: return 0x3c;
	case 62: return 0x3d; case 63: return 0x3e; case 64: return 0x3f;
	case 65: return 0x40; case 66: return 0x41; case 67: return 0x42;
	case 68: return 0x43; case 87: return 0x44; case 88: return 0x45;
	case 69: return 0x53; case 70: return 0x47;
	case 71: return 0x5f; case 72: return 0x60; case 73: return 0x61;
	case 74: return 0x56;
	case 75: return 0x5c; case 76: return 0x5d; case 77: return 0x5e;
	case 78: return 0x57; case 79: return 0x59; case 80: return 0x5a;
	case 81: return 0x5b; case 82: return 0x62; case 83: return 0x63;
	case 96: return 0x58; case 97: return 0xe4; case 98: return 0x54;
	case 99: return 0x46; case 100: return 0xe6; case 119: return 0x48;
	case 102: return 0x4a; case 103: return 0x52; case 104: return 0x4b;
	case 105: return 0x50; case 106: return 0x4f; case 107: return 0x4d;
	case 108: return 0x51; case 109: return 0x4e; case 110: return 0x49;
	case 111: return 0x4c; case 117: return 0x67; case 125: return 0xe3;
	case 126: return 0xe7; case 139: return 0x65;
	default: return 0;
	}
}

struct VirtIOInputEvent {
	uint16_t type;
	uint16_t code;
	int32_t value;
};

struct InputQueue {
	SplitQueue queue{};
	DmaPage events{};
	uint16_t posted = 0;
	uint16_t consumed = 0;
	uint32_t owned = 0;

	void post(uint16_t id)
	{
		auto *descriptors = (VirtQueueDescriptor *)queue.ring.bytes;
		const uint32_t offset = id * sizeof(VirtIOInputEvent);
		descriptors[id] = {events.iova + offset, sizeof(VirtIOInputEvent),
		    kDescriptorWrite, 0};
		auto *available =
		    (volatile uint16_t *)(queue.ring.bytes + queue.availableOffset);
		available[2 + posted % kEventSlots] = id;
		owned |= 1U << id;
		__atomic_store_n(&available[1], ++posted, __ATOMIC_RELEASE);
	}

	bool pop(VirtQueueUsedElement &entry)
	{
		auto *used = queue.ring.bytes + queue.usedOffset;
		uint16_t end = __atomic_load_n((uint16_t *)(used + 2), __ATOMIC_ACQUIRE);
		if (end == consumed || (uint16_t)(end - consumed) > kEventSlots) {
			return false;
		}
		entry = ((VirtQueueUsedElement *)(used + 4))[consumed % kEventSlots];
		if (entry.id >= kEventSlots || !(owned & (1U << entry.id))) {
			return false;
		}
		owned &= ~(1U << entry.id);
		++consumed;
		return true;
	}
};

bool submit(IOService *provider, uint16_t type, uint16_t code, int32_t value)
{
	PearHIDEvent event{};
	event.source = kPearHIDSourceVirtIOPointer;
	event.code = code;
	event.value = value;
	switch (type) {
	case kEventKey:
		if (code >= kKeyBtnLeft && code <= kKeyBtnTask) {
			event.type = kPearHIDButton;
			event.usagePage = kPearHIDButtonPage;
			event.code = code - kKeyBtnLeft + 1;
		} else {
			uint16_t usage = linuxKeyToHID(code);
			if (!usage) {
				return false;
			}
			event.source = kPearHIDSourceVirtIOKeyboard;
			event.type = kPearHIDKey;
			event.usagePage = kPearHIDKeyboardPage;
			event.code = usage;
		}
		break;
	case kEventRelative:
		event.type = kPearHIDRelative;
		event.source = kPearHIDSourceVirtIOPointer;
		break;
	case kEventAbsolute:
		event.type = kPearHIDAbsolute;
		event.source = kPearHIDSourceVirtIOPointer;
		break;
	default:
		return false;
	}
	IOReturn result = provider->callPlatformFunction("PearHIDSubmitEvent", false,
	    &event, NULL, NULL, NULL);
	if (result != kIOReturnSuccess) {
		IOLog("PearVirtIOInput: HID event submission failed (%d)\n", result);
	}
	return result == kIOReturnSuccess;
}

struct AxisRange {
	int32_t minimum;
	int32_t maximum;
};

bool translate(IOService *provider, const VirtIOInputEvent &event,
    const AxisRange (&axes)[2])
{
	if (event.type == kEventAbsolute && event.code < 2) {
		// PearHID carries no device range. Normalize X/Y to unsigned
		// 15-bit coordinates, retaining native QEMU tablet precision.
		const auto &axis = axes[event.code];
		const int64_t span = (int64_t)axis.maximum - axis.minimum;
		if (span <= 0) {
			return false;
		}
		int64_t position = (int64_t)event.value - axis.minimum;
		position = position < 0 ? 0 : (position > span ? span : position);
		return submit(provider, event.type, event.code,
		    (int32_t)((position * INT16_MAX + span / 2) / span));
	}
	if (event.type == kEventSyn && event.code == kSynReport) {
		return false;
	}
	if (event.type == kEventRelative && event.code != kRelX &&
	    event.code != kRelY && event.code != kRelHWheel &&
	    event.code != kRelWheel) {
		return false;
	}
	return submit(provider, event.type, event.code, event.value);
}
}

class PearVirtIOInput : public IOService {
	OSDeclareDefaultStructors(PearVirtIOInput);
	Transport transport;
	InputQueue input{};
	AxisRange axes[2]{};
	IOLock *lock = NULL;
	bool stopping = false;
	bool running = false;
	bool pinned = false;
	static void worker(void *, wait_result_t);
	bool configure(IOService *);
	void shutdown(IOService *);

public:
	bool start(IOService *) override;
	void stop(IOService *) override;
	void free() override;
};

OSDefineMetaClassAndStructors(PearVirtIOInput, IOService);

bool
PearVirtIOInput::configure(IOService *provider)
{
	if (!transport.probe(provider)) {
		IOLog("PearVirtIOInput: modern PCI transport probe failed\n");
		return false;
	}
	if (!transport.reset()) {
		IOLog("PearVirtIOInput: device reset failed\n");
		return false;
	}
	auto *common = transport.common();
	common[kCommonDeviceStatus] = kStatusAcknowledge;
	common[kCommonDeviceStatus] = kStatusAcknowledge | kStatusDriver;
	uint64_t negotiated = 0;
	if (!transport.negotiate(kVersion1, kVersion1, &negotiated)) {
		IOLog("PearVirtIOInput: feature negotiation failed\n");
		return false;
	}
	if (!transport.featuresOk() || read16(common, kCommonNumQueues) < 1 ||
	    !transport.allocateQueue(0, &input.queue, kEventSlots)) {
		IOLog("PearVirtIOInput: event queue allocation failed\n");
		return false;
	}
	// VIRTIO_INPUT_CFG_ABS_INFO: select/subsel, size, five reserved
	// bytes, then little-endian min/max. Unsupported axes return size 0.
	if (transport.deviceConfigLength() >= 16) {
		auto *config = transport.deviceConfig();
		for (uint8_t axis = 0; axis < 2; ++axis) {
			config[0] = 0x12;
			config[1] = axis;
			uint8_t data[16];
			if (transport.readDeviceConfig(0, data, sizeof(data)) &&
			    data[2] >= sizeof(AxisRange)) {
				memcpy(&axes[axis], data + 8, sizeof(AxisRange));
				IOLog("PearVirtIOInput: absolute axis %u range %d..%d\n",
				    axis, axes[axis].minimum, axes[axis].maximum);
			}
		}
	}
	if (!transport.allocatePage(&input.events)) {
		return false;
	}
	for (uint16_t id = 0; id < kEventSlots; ++id) {
		input.post(id);
	}
	if (!transport.configureQueue(0, &input.queue, provider)) {
		return false;
	}
	transport.synchronize(true);
	uint32_t command = 0;
	if (provider->callPlatformFunction("PearPCIUpdateCommand", false,
	    (void *)4, NULL, NULL, NULL) != kIOReturnSuccess ||
	    !readConfigDword(provider, 4, &command) || !(command & 4) ||
	    !transport.driverOk()) {
		return false;
	}
	transport.notifyQueue(0, &input.queue);
	IOLog("PearVirtIOInput: event queue ready (%s)\n",
	    transport.interruptMode());
	return true;
}

void
PearVirtIOInput::worker(void *argument, wait_result_t)
{
	auto *self = (PearVirtIOInput *)argument;
	bool reported = false;
	for (;;) {
		IOLockLock(self->lock);
		if (__atomic_load_n(&self->stopping, __ATOMIC_ACQUIRE)) {
			self->running = false;
			IOLockWakeup(self->lock, &self->running, false);
			IOLockUnlock(self->lock);
			break;
		}
		IOLockUnlock(self->lock);
		const bool irq = self->transport.hasInterrupt();
		if (irq && !self->transport.waitForInterrupt()) {
			continue;
		}
		if (!irq) {
			IOSleep(1);
		}
		// The event buffers and used ring are device-written DMA memory. Make
		// those writes visible before reading completions, including on systems
		// where PCI DMA is not cache coherent.
		self->transport.synchronize(false);
		VirtQueueUsedElement used{};
		bool refill = false;
		while (self->input.pop(used)) {
			if (used.id < kEventSlots &&
			    used.length == sizeof(VirtIOInputEvent)) {
				VirtIOInputEvent event{};
				const uint32_t offset = used.id * sizeof(VirtIOInputEvent);
				memcpy(&event, self->input.events.bytes + offset,
				    sizeof(event));
				if (event.type == kEventAbsolute) {
					static bool absoluteReceived;
					if (!absoluteReceived) {
						IOLog("PearVirtIOInput: first absolute queue event code=%u value=%d\n",
						    (unsigned)event.code, event.value);
						absoluteReceived = true;
					}
				}
				const bool delivered = translate(self->getProvider(), event,
				    self->axes);
				if (delivered && !reported) {
					IOLog("PearVirtIOInput: first input event delivered\n");
					reported = true;
				}
				if (delivered &&
				    (event.type == kEventRelative || event.type == kEventAbsolute ||
				    (event.type == kEventKey && event.code >= kKeyBtnLeft &&
				        event.code <= kKeyBtnTask))) {
					static bool pointerReported;
					if (!pointerReported) {
						IOLog("PearVirtIOInput: first pointer event delivered\n");
						pointerReported = true;
					}
				}
				if (delivered && event.type == kEventAbsolute) {
					static bool absoluteReported;
					if (!absoluteReported) {
						IOLog("PearVirtIOInput: absolute pointer event delivered\n");
						absoluteReported = true;
					}
				}
			}
			self->input.post((uint16_t)used.id);
			refill = true;
		}
		if (refill) {
			// Publish descriptor and available-ring updates before notifying
			// the device that buffers have been replenished.
			self->transport.synchronize(true);
			self->transport.notifyQueue(0, &self->input.queue);
		}
	}
	thread_terminate(current_thread());
}

bool
PearVirtIOInput::start(IOService *provider)
{
	if (!super::start(provider) || !(lock = IOLockAlloc())) {
		return false;
	}
	IOLog("PearVirtIOInput: matched PCI input device\n");
	if (!configure(provider)) {
		IOLog("PearVirtIOInput: device configuration failed\n");
		shutdown(provider);
		return false;
	}
	thread_t thread = THREAD_NULL;
	running = true;
	if (kernel_thread_start(worker, this, &thread) != KERN_SUCCESS) {
		running = false;
		shutdown(provider);
		return false;
	}
	thread_deallocate(thread);
	registerService();
	return true;
}

void
PearVirtIOInput::shutdown(IOService *provider)
{
	if (lock) {
		IOLockLock(lock);
		__atomic_store_n(&stopping, true, __ATOMIC_RELEASE);
		while (running) {
			IOLockSleep(lock, &running, THREAD_UNINT);
		}
		IOLockUnlock(lock);
	}
	pinned = !transport.reset();
	if (provider) {
		(void)provider->callPlatformFunction("PearPCIUpdateCommand", false,
		    NULL, (void *)4, NULL, NULL);
	}
}

void
PearVirtIOInput::stop(IOService *provider)
{
	shutdown(provider);
	super::stop(provider);
}

void
PearVirtIOInput::free()
{
	if (!pinned) {
		transport.release();
	}
	if (lock) {
		IOLockFree(lock);
		lock = NULL;
	}
	super::free();
}
