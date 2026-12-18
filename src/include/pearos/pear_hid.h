/* SPDX-License-Identifier: MIT */
#ifndef PEAROS_PEAR_HID_H
#define PEAROS_PEAR_HID_H

#include <stdint.h>

/*
 * User-space mirror of the PearHID wire ABI in
 * xnu/EXTERNAL_HEADERS/pearos/pear_hid.h. Keep the values and layouts in sync;
 * this copy lets host-only Meson builds work without checking out XNU.
 */
enum {
	kPearHIDKey = 1,
	kPearHIDRelative = 2,
	kPearHIDAbsolute = 3,
	kPearHIDButton = 4,

	kPearHIDKeyboardPage = 0x07,
	kPearHIDButtonPage = 0x09,

	kPearHIDSourcePS2Keyboard = 1,
	kPearHIDSourcePS2Mouse = 2,
	kPearHIDSourceVirtIOKeyboard = 3,
	kPearHIDSourceVirtIOPointer = 4,

	kPearHIDEventCapacity = 256,
	kPearHIDBatchCapacity = 32,
};

typedef struct PearHIDEvent {
	uint64_t sequence;
	uint64_t timestamp;
	uint16_t type;
	uint16_t usagePage;
	uint16_t code;
	uint16_t source;
	int32_t value;
	uint32_t reserved;
} PearHIDEvent;

typedef struct PearHIDEventBatch {
	uint64_t nextSequence;
	uint32_t count;
	uint32_t flags;
	PearHIDEvent events[kPearHIDBatchCapacity];
} PearHIDEventBatch;

#if defined(__cplusplus)
static_assert(sizeof(PearHIDEvent) == 32,
    "PearHIDEvent is part of the userspace ABI");
static_assert(sizeof(PearHIDEventBatch) == 1040,
    "PearHIDEventBatch is part of the userspace ABI");
#elif defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
_Static_assert(sizeof(PearHIDEvent) == 32,
    "PearHIDEvent is part of the userspace ABI");
_Static_assert(sizeof(PearHIDEventBatch) == 1040,
    "PearHIDEventBatch is part of the userspace ABI");
#endif

enum {
	kPearHIDBatchOverflow = 1U,
};

enum {
	kPearHIDDesktopConnection = 1,
	kPearHIDReadEventsSelector = 0,
};

#endif /* PEAROS_PEAR_HID_H */
