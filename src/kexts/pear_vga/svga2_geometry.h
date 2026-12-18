/* SPDX-License-Identifier: MIT
 *
 * Geometry validation shared by the VMware SVGA-II kext and host tests.
 */
#ifndef PEAROS_SVGA2_GEOMETRY_H
#define PEAROS_SVGA2_GEOMETRY_H

#include <stdbool.h>
#include <stdint.h>

#define PEAR_SVGA2_FIFO_HEADER_BYTES 16u
#define PEAR_SVGA2_FIFO_MINIMUM_DATA_BYTES (10u * 1024u)
#define PEAR_SVGA2_FIFO_EXTENDED_MANDATORY_REGS (32u + 256u)
#define PEAR_SVGA2_CMD_UPDATE 1u

static inline bool
pear_svga2_validate_register_bar(uint64_t base, uint64_t size,
    uint32_t kind, uint16_t *index_port, uint16_t *value_port)
{
	if (!index_port || !value_port || kind != 1 || size < 8 ||
	    base > 0xfff8) {
		return false;
	}
	*index_port = (uint16_t)base;
	*value_port = (uint16_t)(base + 1);
	return true;
}

static inline bool
pear_svga2_validate_scanout(uint32_t width, uint32_t height,
    uint32_t depth, uint32_t bits_per_pixel, uint32_t stride,
    uint32_t framebuffer_offset, uint32_t framebuffer_size,
    uint64_t bar_size, uint32_t *length_out)
{
	if (!length_out || width < 640 || height < 480 ||
	    width > 4096 || height > 2160 || depth != 24 ||
	    bits_per_pixel != 32 || width > UINT32_MAX / 4 ||
	    stride < width * 4 || framebuffer_size == 0 ||
	    framebuffer_size > bar_size || framebuffer_offset > framebuffer_size) {
		return false;
	}

	const uint64_t length = (uint64_t)stride * height;
	if (length > UINT32_MAX ||
	    length > (uint64_t)framebuffer_size - framebuffer_offset ||
	    length > bar_size - framebuffer_offset) {
		return false;
	}
	*length_out = (uint32_t)length;
	return true;
}

static inline bool
pear_svga2_fifo_minimum(uint32_t fifo_bytes, uint64_t mapped_bytes,
    bool extended, uint32_t register_count, uint32_t *minimum_out)
{
	uint64_t minimum = PEAR_SVGA2_FIFO_HEADER_BYTES;
	if (!minimum_out || fifo_bytes > mapped_bytes || (fifo_bytes & 3) ||
	    fifo_bytes < PEAR_SVGA2_FIFO_HEADER_BYTES +
	        PEAR_SVGA2_FIFO_MINIMUM_DATA_BYTES) {
		return false;
	}
	if (extended) {
		if (register_count < PEAR_SVGA2_FIFO_EXTENDED_MANDATORY_REGS) {
			return false;
		}
		minimum = (uint64_t)register_count * sizeof(uint32_t);
	}
	if (minimum > fifo_bytes ||
	    fifo_bytes - minimum < PEAR_SVGA2_FIFO_MINIMUM_DATA_BYTES) {
		return false;
	}
	*minimum_out = (uint32_t)minimum;
	return true;
}

/*
 * Append one complete legacy UPDATE packet to an idle FIFO. The caller
 * publishes NEXT_CMD only after applying the device-specific write barrier.
 */
static inline bool
pear_svga2_fifo_enqueue_update(volatile uint32_t *fifo, uint64_t mapped_bytes,
    uint32_t fifo_min, uint32_t fifo_max, uint32_t next, uint32_t stop,
    uint32_t x, uint32_t y, uint32_t width, uint32_t height,
    uint32_t *next_out)
{
	if (!fifo || !next_out || next != stop ||
	    fifo_min < PEAR_SVGA2_FIFO_HEADER_BYTES || fifo_min > fifo_max ||
	    fifo_max > mapped_bytes ||
	    fifo_max - fifo_min < PEAR_SVGA2_FIFO_MINIMUM_DATA_BYTES ||
	    next < fifo_min || next >= fifo_max ||
	    ((next | fifo_min | fifo_max) & 3)) {
		return false;
	}

	const uint32_t command[] = {
		PEAR_SVGA2_CMD_UPDATE, x, y, width, height
	};
	for (uint32_t index = 0; index < 5; ++index) {
		fifo[next / sizeof(uint32_t)] = command[index];
		next += sizeof(uint32_t);
		if (next >= fifo_max) {
			next = fifo_min;
		}
	}
	*next_out = next;
	return true;
}

#endif /* PEAROS_SVGA2_GEOMETRY_H */
