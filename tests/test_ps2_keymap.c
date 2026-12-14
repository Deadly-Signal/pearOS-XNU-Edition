/* SPDX-License-Identifier: MIT
 * Exercise the real XNU decoder without I/O or tty dependencies.
 */
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include "../xnu/osfmk/i386/pear_ps2_keymap.h"

static struct pear_ps2_keymap state;

static void
key(uint8_t scan, const char *expected, unsigned int len)
{
	uint8_t out[PEAR_PS2_MAX_BYTES];
	unsigned int n = pear_ps2_decode(&state, scan, out);
	assert(n == len);
	assert(!n || memcmp(out, expected, n) == 0);
}
#define KEY(code, text) key(code, text, sizeof(text) - 1)
#define DROP(code) KEY(code, "")

int
main(void)
{
	KEY(0x1e, "a"); DROP(0x9e);
	DROP(0x2a); KEY(0x1e, "A"); KEY(0x02, "!");
	DROP(0x36); DROP(0xaa); KEY(0x1e, "A");
	DROP(0xb6); KEY(0x1e, "a");
	DROP(0x3a); DROP(0x3a); KEY(0x1e, "A"); DROP(0xba);
	DROP(0x2a); KEY(0x1e, "a"); DROP(0xaa);
	DROP(0x3a); DROP(0xba); KEY(0x1e, "a");
	DROP(0x1d); KEY(0x2e, "\003"); KEY(0x20, "\004");
	KEY(0x39, "\000"); DROP(0x9d);
	DROP(0xe0); DROP(0x1d); KEY(0x16, "\025");
	DROP(0xe0); DROP(0x9d); KEY(0x16, "u");
	DROP(0x38); KEY(0x21, "\033f"); DROP(0xb8);
	KEY(0x0e, "\177"); KEY(0x0f, "\t"); KEY(0x1c, "\r");
	DROP(0xe0); KEY(0x48, "\033[A");
	DROP(0xe0); DROP(0xc8);
	DROP(0xe0); KEY(0x53, "\033[3~");
	DROP(0xe0); DROP(0x2a); DROP(0xe0); DROP(0x37);
	KEY(0x1e, "a"); /* Print Screen did not hold Shift. */
	DROP(0xe1); DROP(0x1d); DROP(0x45); DROP(0xe1); DROP(0x9d);
	DROP(0xc5); KEY(0x1e, "a"); /* Pause did not change Ctrl/Num. */
	KEY(0x48, "\033[A"); DROP(0x45); DROP(0xc5); KEY(0x48, "8");
	DROP(0x2a); KEY(0x48, "\033[A"); DROP(0xaa);
	KEY(0x3b, "\033OP"); KEY(0x58, "\033[24~");
	puts("PASS: translated PS/2 keymap, modifiers, control bytes, keypad and navigation");
	return 0;
}
