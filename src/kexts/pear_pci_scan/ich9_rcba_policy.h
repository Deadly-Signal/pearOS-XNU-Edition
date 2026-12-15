// SPDX-License-Identifier: MIT
#pragma once

#include <stdint.h>

// Policy for the Q35 APIC-link fixture's two 16-bit device interrupt
// routing registers. This does not map RCBA or establish source ownership;
// the caller must prove quiescence and hold the complete old/new GSI union.
struct PearIch9RcbaPolicy {
	static bool registerOffset(uint32_t offset) {
		return offset == 0x3144 || offset == 0x3146;
	}

	static bool validBase(uint32_t hostId, uint32_t lpcId, uint32_t rcba,
	    uint64_t *base) {
		if (!base || hostId != 0x29c08086 || lpcId != 0x29188086 ||
		    !(rcba & 1) || (rcba & 0x3ffe)) return false;
		const uint32_t address = rcba & 0xffffc000U;
		if (!address) return false;
		*base = address;
		return true;
	}

	// Only the INTA selector is owned; preserve the other pins and the
	// reserved high bit of this nibble. A quarantined hold is not writable.
	static bool writeAllowed(uint32_t offset, uint16_t oldValue,
	    uint16_t newValue, bool transactionHeld) {
		return transactionHeld && registerOffset(offset) &&
		    ((oldValue ^ newValue) & ~uint16_t(7)) == 0;
	}
};
