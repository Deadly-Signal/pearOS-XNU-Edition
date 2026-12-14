// SPDX-License-Identifier: MIT
#pragma once

#include "ec.h"
#include <IOKit/IOLib.h>

namespace pear_acpi {

// Byte-wide ACPI EC SystemIO interface; the command port doubles as status.
struct EcSystemIO {
	uint8_t read(uint16_t port) {
		uint8_t value;
		__asm__ volatile("inb %w1, %0" : "=a"(value) : "Nd"(port) : "memory");
		return value;
	}
	void write(uint16_t port, uint8_t value) {
		__asm__ volatile("outb %0, %w1" :: "a"(value), "Nd"(port) : "memory");
	}
	void pause() { IODelay(10); }
};

using SystemIOController = EmbeddedController<EcSystemIO>;

} // namespace pear_acpi
