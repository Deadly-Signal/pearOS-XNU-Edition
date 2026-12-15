// SPDX-License-Identifier: MIT
//! XNU adapter for the host-tested interrupt-remapping controller.
//! All calls are serialized by the platform expert's route lock.
#[path = "../../../pearboot/src/vtd.rs"]
mod core_ir;

use alloc::boxed::Box;
use core::{ffi::c_void, ptr::{read_volatile, write_volatile},
    sync::atomic::{fence, Ordering}};
use core_ir::{Controller, Hardware, Source};

struct Mmio {
    regs: *mut u8,
    table: *mut [u64; 2],
    queue: *mut [u64; 2],
    status: *mut u32,
    cache_line: usize,
}
impl Mmio {
    fn flush(&self, ptr: *const u8, len: usize) {
        if self.cache_line == 0 { return; }
        let mut p = (ptr as usize) & !(self.cache_line - 1);
        let end = ptr as usize + len;
        while p < end {
            unsafe { core::arch::asm!("clflush [{}]", in(reg) p, options(nostack, preserves_flags)); }
            p += self.cache_line;
        }
        fence(Ordering::SeqCst);
    }
}
impl Hardware for Mmio {
    fn prepare(&mut self, coherent: bool) -> bool {
        if coherent { return true; }
        let cpu = unsafe { core::arch::x86_64::__cpuid(1) };
        let line = (((cpu.ebx >> 8) & 255) * 8) as usize;
        if cpu.edx & (1 << 19) == 0 || !(16..=4096).contains(&line) || !line.is_power_of_two() { return false; }
        self.cache_line = line;
        self.flush(self.table.cast(), 4096);
        self.flush(self.queue.cast(), 4096);
        self.flush(self.status.cast(), 4096);
        true
    }
    fn read32(&mut self, off: u32) -> u32 { unsafe { read_volatile(self.regs.add(off as usize).cast()) } }
    fn read64(&mut self, off: u32) -> u64 { unsafe { read_volatile(self.regs.add(off as usize).cast()) } }
    fn write32(&mut self, off: u32, value: u32) { unsafe { write_volatile(self.regs.add(off as usize).cast(), value) } }
    fn write64(&mut self, off: u32, value: u64) { unsafe { write_volatile(self.regs.add(off as usize).cast(), value) } }
    fn entry(&mut self, index: u8, words: [u64; 2]) {
        unsafe {
            let p = self.table.add(index as usize).cast::<u64>();
            // Unpublish before changing source verification; present last.
            write_volatile(p, 0);
            fence(Ordering::SeqCst);
            write_volatile(p.add(1), words[1]);
            fence(Ordering::SeqCst);
            write_volatile(p, words[0]);
            self.flush(p.cast(), 16);
        }
    }
    fn descriptor(&mut self, index: u8, words: [u64; 2]) {
        unsafe {
            let p = self.queue.add(index as usize);
            write_volatile(p, words);
            self.flush(p.cast(), 16);
        }
    }
    fn completion(&mut self) -> u32 {
        self.flush(self.status.cast(), 4);
        unsafe { read_volatile(self.status) }
    }
    fn clear_completion(&mut self) {
        unsafe { write_volatile(self.status, 0); }
        self.flush(self.status.cast(), 4);
    }
    fn fence(&mut self) { fence(Ordering::SeqCst); }
}

struct Unit { hardware: Mmio, controller: Controller }

/// The platform passes three zeroed wired pages, with their actual physical
/// addresses. They remain owned for boot lifetime, even on a failed start.
#[no_mangle]
pub unsafe extern "C" fn pear_ir_start(regs: *mut u8, table: *mut [u64; 2], table_pa: u64,
    queue: *mut [u64; 2], queue_pa: u64, status: *mut u32, status_pa: u64, width: u8,
    extended: bool) -> *mut c_void {
    if regs.is_null() || table.is_null() || queue.is_null() || status.is_null() {
        return core::ptr::null_mut();
    }
    let mut hardware = Mmio { regs, table, queue, status, cache_line: 0 };
    let version = hardware.read32(0);
    let ecap = hardware.read64(0x10);
    super::log(&alloc::format!("VT-d VER={version:#x} ECAP={ecap:#x} extended={extended}"));
    match Controller::start(&mut hardware, table_pa, queue_pa, status_pa, width, extended) {
        Ok(controller) => Box::into_raw(Box::new(Unit { hardware, controller })).cast(),
        Err(e) => {
            super::log(&alloc::format!("VT-d initialization: {e:?}"));
            core::ptr::null_mut()
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn pear_ir_program(unit: *mut c_void, index: u8, vector: u8,
    destination: u32, source: u16, source_type: u8, present: bool) -> bool {
    let Some(unit) = unit.cast::<Unit>().as_mut() else { return false; };
    // Removal carries no source identity; only present entries need a
    // validated source policy. SVT=01 checks every requester bit; SVT=10
    // checks an inclusive bus range for a validated PCIe-to-PCI bridge alias.
    let route = if present {
        let source = match source_type {
            1 => Source::Sid(source),
            2 => Source::Bus { start: (source >> 8) as u8, end: source as u8 },
            _ => return false,
        };
        Some((vector, destination, source))
    } else {
        None
    };
    // No allocation or sleeping while routeLock is held.
    unit.controller.program(&mut unit.hardware, index, route).is_ok()
}

#[no_mangle]
pub extern "C" fn pear_ir_msi(index: u8, address: &mut u32, data: &mut u32) {
    (*address, *data) = core_ir::msi(index);
}

#[no_mangle]
pub extern "C" fn pear_ir_ioapic(index: u8, pin: u8, flags: u32, lo: &mut u32, hi: &mut u32) {
    (*lo, *hi) = core_ir::ioapic(index, pin, flags);
}
