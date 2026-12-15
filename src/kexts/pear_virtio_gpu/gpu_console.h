/* SPDX-License-Identifier: MIT
 *
 * Kernel text console for the pearOS VirtIO GPU display.
 *
 * XNU owns the text layout and the font: `pear_video_console_putc` renders a
 * character with the kernel video console into the framebuffer we attached with
 * `pear_video_console_attach`. This file only carries characters and manages
 * presentation:
 *
 *   console_write()  ->  mirror hook  ->  lock-free ring
 *                                            |
 *                     console thread  <-----+
 *                            |
 *                 video console glyphs into the scanout
 *                            |
 *                 TRANSFER_TO_HOST_2D + RESOURCE_FLUSH
 *
 * Kernel logs, panics and the BSD console tty (the shell) all pass through the
 * kernel console, so the scanout shows both. The ring is written from any
 * context, including interrupts; the thread is the only renderer.
 */
#ifndef PEAROS_GPU_CONSOLE_H
#define PEAROS_GPU_CONSOLE_H

#include <IOKit/IOLocks.h>
#include <stdint.h>
#include <pearos/pear_framebuffer.h>

/*
 * The console talks to its scanout through this small table, so it has no
 * dependency on the GPU driver's private class layout.
 */
struct PearConsoleDevice {
	void *context;
	bool (*info)(void *context, PearFBInfo *out);
	uint8_t *(*pixels)(void *context, uint32_t *length, uint32_t *stride);
	bool (*present)(void *context, const PearFBRect &rect);
};

class PearGpuConsole {
public:
	PearGpuConsole();
	/* Register the mirror and start the render thread. */
	bool start(const PearConsoleDevice &device);
	/* Stop presenting and unregister before the device goes away. */
	void stop();
	/* Point the kernel console at the current scanout (or a new mode). */
	bool attach();
	/* Stop the renderer while the scanout is replaced. */
	void suspend();
	void resume();
	/* Set by the kernel console, called from arbitrary context. */
	static void mirror(char c);

private:
	static void thread(void *argument, wait_result_t);
	bool paint();
	void wake();

	PearConsoleDevice fDevice;
	IOLock *fLock;
	bool fRunning;
	bool fStop;
	bool fPaused;
	bool fBusy;
	uint32_t fHead;
	uint32_t fTail;
	/* Long enough for a scrollback burst; overflow drops, never blocks. */
	char fRing[16384];
};

/* One console per GPU; the kernel mirror is a single C callback. */
extern PearGpuConsole *gPearGpuConsole;

#endif /* PEAROS_GPU_CONSOLE_H */
