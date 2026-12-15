// SPDX-License-Identifier: MIT
#include "../../src/kexts/pear_pci_scan/ich9_rcba_policy.h"
#include <cassert>

int main() {
	uint64_t base = 0;
	assert(PearIch9RcbaPolicy::validBase(0x29c08086, 0x29188086, 0xfed1c001, &base));
	assert(base == 0xfed1c000);
	assert(!PearIch9RcbaPolicy::validBase(0x29c08086, 0x29188086, 0xfed1c000, &base));
	assert(!PearIch9RcbaPolicy::validBase(0x29c08086, 0x29188086, 0xfed1c003, &base));
	assert(!PearIch9RcbaPolicy::validBase(0x29c08086, 0x29188087, 0xfed1c001, &base));
	assert(!PearIch9RcbaPolicy::validBase(0x29c08087, 0x29188086, 0xfed1c001, &base));
	assert(!PearIch9RcbaPolicy::validBase(0x29c08086, 0x29188086, 1, &base));
	assert(!PearIch9RcbaPolicy::validBase(0x29c08086, 0x29188086, 0xfed1c001, nullptr));
	assert(PearIch9RcbaPolicy::writeAllowed(0x3144, 0x3210, 0x3211, true));
	assert(PearIch9RcbaPolicy::writeAllowed(0x3146, 0x3210, 0x3212, true));
	assert(!PearIch9RcbaPolicy::writeAllowed(0x3144, 0x3210, 0x3211, false));
	assert(!PearIch9RcbaPolicy::writeAllowed(0x3145, 0x3210, 0x3211, true));
	assert(!PearIch9RcbaPolicy::writeAllowed(0x3144, 0x3210, 0x3221, true));
	assert(!PearIch9RcbaPolicy::writeAllowed(0x3144, 0x3210, 0x3218, true));
}
