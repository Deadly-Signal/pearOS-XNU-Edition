/* SPDX-License-Identifier: MIT */
#include "../src/kexts/pear_vga/svga2_geometry.h"

#include <assert.h>
#include <stdint.h>
#include <stdio.h>

int
main(void)
{
	uint32_t length = 0;
	uint16_t index_port = 0;
	uint16_t value_port = 0;
	assert(pear_svga2_validate_register_bar(0x2100, 8, 1,
	    &index_port, &value_port));
	assert(index_port == 0x2100 && value_port == 0x2101);
	assert(!pear_svga2_validate_register_bar(0x2100, 4, 1,
	    &index_port, &value_port));
	assert(!pear_svga2_validate_register_bar(0x100000, 8, 1,
	    &index_port, &value_port));
	assert(!pear_svga2_validate_register_bar(0x2100, 8, 0,
	    &index_port, &value_port));

	assert(pear_svga2_validate_scanout(1024, 768, 24, 32, 4096,
	    0, 8 * 1024 * 1024, 8 * 1024 * 1024, &length));
	assert(length == 3 * 1024 * 1024);

	assert(!pear_svga2_validate_scanout(1024, 768, 24, 32, 4095,
	    0, 8 * 1024 * 1024, 8 * 1024 * 1024, &length));
	assert(!pear_svga2_validate_scanout(1024, 768, 16, 32, 4096,
	    0, 8 * 1024 * 1024, 8 * 1024 * 1024, &length));
	assert(!pear_svga2_validate_scanout(4096, 2160, 24, 32, 16384,
	    1, 8 * 1024 * 1024, 8 * 1024 * 1024, &length));
	assert(!pear_svga2_validate_scanout(1024, 768, 24, 32, 4096,
	    1024 * 1024, 2 * 1024 * 1024, 1024 * 1024, &length));

	uint32_t fifo_min = 0;
	const uint32_t legacy_fifo_bytes =
	    PEAR_SVGA2_FIFO_HEADER_BYTES +
	    PEAR_SVGA2_FIFO_MINIMUM_DATA_BYTES;
	assert(pear_svga2_fifo_minimum(legacy_fifo_bytes, legacy_fifo_bytes,
	    false, 0, &fifo_min));
	assert(fifo_min == PEAR_SVGA2_FIFO_HEADER_BYTES);
	assert(!pear_svga2_fifo_minimum(legacy_fifo_bytes - 4,
	    legacy_fifo_bytes, false, 0, &fifo_min));

	const uint32_t extended_registers =
	    PEAR_SVGA2_FIFO_EXTENDED_MANDATORY_REGS + 3;
	const uint32_t extended_min = extended_registers * sizeof(uint32_t);
	const uint32_t extended_fifo_bytes =
	    extended_min + PEAR_SVGA2_FIFO_MINIMUM_DATA_BYTES;
	assert(pear_svga2_fifo_minimum(extended_fifo_bytes, extended_fifo_bytes,
	    true, extended_registers, &fifo_min));
	assert(fifo_min == extended_min);
	assert(!pear_svga2_fifo_minimum(extended_fifo_bytes, extended_fifo_bytes,
	    true, PEAR_SVGA2_FIFO_EXTENDED_MANDATORY_REGS - 1, &fifo_min));
	assert(!pear_svga2_fifo_minimum(extended_fifo_bytes,
	    extended_fifo_bytes - 4, true, extended_registers, &fifo_min));

	uint32_t fifo[4096] = {0};
	const uint32_t fifo_max = extended_min +
	    PEAR_SVGA2_FIFO_MINIMUM_DATA_BYTES;
	const uint32_t wrap_start = fifo_max - 2 * sizeof(uint32_t);
	uint32_t next = 0;
	assert(pear_svga2_fifo_enqueue_update(fifo, sizeof(fifo), extended_min,
	    fifo_max, wrap_start, wrap_start, 10, 20, 30, 40, &next));
	assert(fifo[wrap_start / sizeof(uint32_t)] == PEAR_SVGA2_CMD_UPDATE);
	assert(fifo[(wrap_start / sizeof(uint32_t)) + 1] == 10);
	assert(fifo[extended_min / sizeof(uint32_t)] == 20);
	assert(fifo[extended_min / sizeof(uint32_t) + 1] == 30);
	assert(fifo[extended_min / sizeof(uint32_t) + 2] == 40);
	assert(next == extended_min + 3 * sizeof(uint32_t));
	assert(!pear_svga2_fifo_enqueue_update(fifo, sizeof(fifo), extended_min,
	    fifo_max, wrap_start, wrap_start - 4, 10, 20, 30, 40, &next));

	puts("PASS: SVGA-II geometry, pixel format, and BAR range validation");
	return 0;
}
