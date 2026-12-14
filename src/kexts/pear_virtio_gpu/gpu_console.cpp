/* SPDX-License-Identifier: MIT */
#include <IOKit/IOLib.h>
#include <libkern/libkern.h>
#include <string.h>
#include "gpu_console.h"

PearGpuConsole *gPearGpuConsole;

/*
 * Kernel console entry points added by the pearOS fork. Declared here rather
 * than including <console/video_console.h>: the kext only needs these three
 * scalar signatures, and the private header changes shape with XNU internals.
 */
extern "C" {
void pear_console_set_mirror(void (*mirror)(char));
int pear_video_console_attach(uint64_t baseaddr, uint32_t width,
    uint32_t height, uint32_t depth, uint32_t rowbytes);
void pear_video_console_putc(char c);
}

PearGpuConsole::PearGpuConsole()
	: fDevice{}
	, fLock(NULL)
	, fRunning(false)
	, fStop(false)
	, fPaused(false)
	, fBusy(false)
	, fHead(0)
	, fTail(0)
{
}

void
PearGpuConsole::mirror(char c)
{
	PearGpuConsole *self = gPearGpuConsole;
	if (!self || !c) {
		return;
	}
	uint32_t head = __atomic_load_n(&self->fHead, __ATOMIC_RELAXED);
	if (head - self->fTail >= sizeof(self->fRing)) {
		return; /* full: drop instead of blocking a console writer */
	}
	self->fRing[head % sizeof(self->fRing)] = c;
	__atomic_store_n(&self->fHead, head + 1, __ATOMIC_RELEASE);
	IOLockWakeup(self->fLock, &self->fHead, false);
}

void
PearGpuConsole::wake()
{
	IOLockWakeup(fLock, &fHead, false);
}

bool
PearGpuConsole::attach()
{
	if (!fDevice.info) {
		return false;
	}
	PearFBInfo info = {};
	uint32_t length = 0;
	uint32_t stride = 0;
	uint8_t *pixels = fDevice.pixels(fDevice.context, &length, &stride);
	if (!fDevice.info(fDevice.context, &info) || !pixels) {
		return false;
	}
	/* The video console only paints glyph cells; start from a clean surface. */
	memset(pixels, 0, length);
	if (pear_video_console_attach((uint64_t)(uintptr_t)pixels, info.width,
	    info.height, info.depth, info.stride) != 0) {
		IOLog("PearVirtIOGpu: text console attach failed\n");
		return false;
	}
	static const char banner[] =
	    "pearOS XNU text console - kernel log and shell\n";
	for (const char *p = banner; *p; ++p) {
		mirror(*p);
	}
	IOLog("PearVirtIOGpu: text console %ux%u on the scanout\n",
	    info.width, info.height);
	return true;
}

void
PearGpuConsole::suspend()
{
	if (!fLock) {
		return;
	}
	IOLockLock(fLock);
	fPaused = true;
	while (fBusy) {
		IOLockSleep(fLock, &fBusy, THREAD_UNINT);
	}
	IOLockUnlock(fLock);
}

void
PearGpuConsole::resume()
{
	if (!fLock) {
		return;
	}
	attach();
	IOLockLock(fLock);
	fPaused = false;
	IOLockUnlock(fLock);
	wake();
}

bool
PearGpuConsole::paint()
{
	uint32_t length = 0;
	uint32_t stride = 0;
	uint8_t *pixels = fDevice.pixels(fDevice.context, &length, &stride);
	PearFBInfo info = {};
	if (!pixels || !fDevice.info(fDevice.context, &info) || info.height < 16 ||
	    stride == 0 || length < (uint64_t)stride * info.height) {
		return false;
	}
	/* A solid marker proves the text plane, not just a cleared buffer. */
	for (uint32_t y = info.height - 16; y < info.height; ++y) {
		uint32_t *row = (uint32_t *)(pixels + (uint64_t)y * stride);
		for (uint32_t x = 0; x < 16; ++x) {
			row[x] = 0x00FFFFFFU;
		}
	}
	return fDevice.present(fDevice.context, {0, 0, info.width, info.height});
}

void
PearGpuConsole::thread(void *argument, wait_result_t)
{
	PearGpuConsole *self = (PearGpuConsole *)argument;
	for (;;) {
		IOLockLock(self->fLock);
		if (self->fStop) {
			self->fRunning = false;
			IOLockWakeup(self->fLock, &self->fRunning, false);
			IOLockUnlock(self->fLock);
			break;
		}
		const uint32_t head = __atomic_load_n(&self->fHead, __ATOMIC_ACQUIRE);
		if (head == self->fTail || self->fPaused) {
			IOLockSleep(self->fLock, &self->fHead, THREAD_UNINT);
			IOLockUnlock(self->fLock);
			continue;
		}
		self->fBusy = true;
		IOLockUnlock(self->fLock);

		/* Render into the attached scanout, then push one frame. */
		while (self->fTail != head) {
			pear_video_console_putc(
			    self->fRing[self->fTail % sizeof(self->fRing)]);
			++self->fTail;
		}
		self->paint();

		IOLockLock(self->fLock);
		self->fBusy = false;
		IOLockWakeup(self->fLock, &self->fBusy, false);
		IOLockUnlock(self->fLock);
	}
	thread_terminate(current_thread());
}

bool
PearGpuConsole::start(const PearConsoleDevice &device)
{
	if (!device.info || !device.pixels || !device.present || fLock) {
		return false;
	}
	fDevice = device;
	fLock = IOLockAlloc();
	if (!fLock) {
		return false;
	}
	if (!attach()) {
		IOLockFree(fLock);
		fLock = NULL;
		return false;
	}
	gPearGpuConsole = this;
	pear_console_set_mirror(mirror);
	thread_t worker = NULL;
	fRunning = true;
	if (kernel_thread_start(thread, this, &worker) != KERN_SUCCESS) {
		fRunning = false;
		pear_console_set_mirror(NULL);
		gPearGpuConsole = NULL;
		return false;
	}
	thread_deallocate(worker);
	return true;
}

void
PearGpuConsole::stop()
{
	if (!fLock) {
		return;
	}
	pear_console_set_mirror(NULL);
	IOLockLock(fLock);
	fStop = true;
	IOLockWakeup(fLock, &fHead, false);
	while (fRunning) {
		IOLockSleep(fLock, &fRunning, THREAD_UNINT);
	}
	IOLockUnlock(fLock);
	gPearGpuConsole = NULL;
}
