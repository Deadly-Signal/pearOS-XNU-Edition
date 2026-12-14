// SPDX-License-Identifier: MIT
//! Resident AML namespace. Only the SCI worker holds or dereferences this VM.
#![no_std]
extern crate alloc;

use acpi::{Handler, Handle, PhysicalMapping, PciAddress};
use acpi::aml::{AmlError, GpeTrigger, Interpreter, namespace::AmlName, object::Object,
    op_region::{OpRegion, RegionHandler, RegionSpace}};
use alloc::{boxed::Box, format, rc::Rc};
use core::{alloc::{GlobalAlloc, Layout}, cell::Cell, ffi::c_void};

extern "C" {
    fn pear_aml_alloc(size: usize, align: usize) -> *mut u8;
    fn pear_aml_free(ptr: *mut u8, size: usize);
    fn pear_aml_abort() -> !;
    fn pear_aml_log(data: *const u8, len: usize);
    fn pear_aml_time() -> u64;
    fn pear_aml_delay(us: u32);
    fn pear_aml_port(port: u16, width: u32, write: bool, value: *mut u32) -> bool;
}

struct Kernel;
#[global_allocator]
static ALLOCATOR: Kernel = Kernel;
// XNU allocates and frees the same sized, aligned block on this worker.
unsafe impl GlobalAlloc for Kernel {
    unsafe fn alloc(&self, l: Layout) -> *mut u8 { pear_aml_alloc(l.size(), l.align()) }
    unsafe fn dealloc(&self, p: *mut u8, l: Layout) { pear_aml_free(p, l.size()) }
}
#[panic_handler]
fn panic(_: &core::panic::PanicInfo) -> ! { unsafe { pear_aml_abort() } }

fn log(message: &str) {
    // The host consumes the length-delimited string synchronously.
    unsafe { pear_aml_log(message.as_ptr(), message.len()) }
}

struct Ports;
impl Ports {
    fn access(region: &OpRegion, offset: usize, width: usize, write: bool, mut data: u32)
        -> Result<u64, AmlError> {
        let port = region.base.checked_add(offset as u64).and_then(|v| u16::try_from(v).ok())
            .ok_or(AmlError::IndexOutOfBounds)?;
        // The platform validates the whole access against its owned ranges.
        if !unsafe { pear_aml_port(port, width as u32, write, &mut data) } {
            return Err(AmlError::HostAccessDenied);
        }
        Ok(data as u64)
    }
}
impl RegionHandler for Ports {
    fn read(&self, r: &OpRegion, o: usize, w: usize) -> Result<u64, AmlError> {
        Self::access(r, o, w, false, 0)
    }
    fn write(&self, r: &OpRegion, o: usize, w: usize, v: u64) -> Result<(), AmlError> {
        Self::access(r, o, w, true, v as u32).map(|_| ())
    }
}

#[derive(Default)]
struct Budget {
    steps: Cell<u32>,
    delay: Cell<u64>,
    denied: Cell<bool>,
    handles: Cell<u32>,
}
#[derive(Clone, Default)]
struct Host(Rc<Budget>);
impl Host {
    fn reset(&self) {
        self.0.steps.set(500_000);
        self.0.delay.set(500_000);
        self.0.denied.set(false);
    }
    fn deny<T: Default>(&self) -> T { self.0.denied.set(true); T::default() }
}

// Raw memory/PCI/port access must not bypass registered OS region owners.
macro_rules! deny_access {
    ($read:ident, $write:ident, $ty:ty, $($arg:ident: $addr:ty),+) => {
        fn $read(&self, $($arg: $addr),+) -> $ty { self.deny() }
        fn $write(&self, $($arg: $addr),+, _: $ty) { self.deny() }
    };
}
impl Handler for Host {
    unsafe fn map_physical_region<T>(&self, _: usize, _: usize) -> PhysicalMapping<Self,T> {
        unreachable!("only copied definition blocks are accepted")
    }
    fn unmap_physical_region<T>(_: &PhysicalMapping<Self,T>) {}
    deny_access!(read_u8, write_u8, u8, _a: usize);
    deny_access!(read_u16, write_u16, u16, _a: usize);
    deny_access!(read_u32, write_u32, u32, _a: usize);
    deny_access!(read_u64, write_u64, u64, _a: usize);
    deny_access!(read_io_u8, write_io_u8, u8, _p: u16);
    deny_access!(read_io_u16, write_io_u16, u16, _p: u16);
    deny_access!(read_io_u32, write_io_u32, u32, _p: u16);
    deny_access!(read_pci_u8, write_pci_u8, u8, _a: PciAddress, _o: u16);
    deny_access!(read_pci_u16, write_pci_u16, u16, _a: PciAddress, _o: u16);
    deny_access!(read_pci_u32, write_pci_u32, u32, _a: PciAddress, _o: u16);
    fn nanos_since_boot(&self) -> u64 { unsafe { pear_aml_time() } }
    fn stall(&self, us: u64) {
        let Some(left) = self.0.delay.get().checked_sub(us) else { return self.deny(); };
        self.0.delay.set(left);
        unsafe { pear_aml_delay(us as u32) }
    }
    fn sleep(&self, ms: u64) { self.stall(ms.saturating_mul(1000)); }
    fn create_mutex(&self) -> Handle {
        let id = self.0.handles.get();
        self.0.handles.set(id + 1);
        Handle(id)
    }
    // No concurrent execution: every entry is serialized on the SCI worker.
    fn acquire(&self, _: Handle, _: u16) -> Result<(), AmlError> { Ok(()) }
    fn release(&self, _: Handle) {}
    fn handle_fatal_error(&self, _: u8, _: u32, _: u64) { self.deny() }
    fn aml_checkpoint(&self) -> Result<(), AmlError> {
        if self.0.denied.get() { return Err(AmlError::HostAccessDenied); }
        self.0.steps.set(self.0.steps.get().checked_sub(1).ok_or(AmlError::ExecutionLimit)?);
        Ok(())
    }
}

struct Runtime { host: Host, vm: Interpreter<Host> }
impl Runtime {
    fn load(mut data: &[u8]) -> Result<Box<Self>, AmlError> {
        let host = Host::default();
        host.reset();
        let version = *data.get(8).ok_or(AmlError::InvalidDataTable)?;
        let mut vm = Interpreter::new_discovery(host.clone(), version);
        let mut sig = b"DSDT";
        while !data.is_empty() {
            if data.len() < 36 || &data[..4] != sig { return Err(AmlError::InvalidDataTable); }
            let len = u32::from_le_bytes(data[4..8].try_into().unwrap()) as usize;
            if !(36..=data.len()).contains(&len) ||
                data[..len].iter().fold(0u8, |s,b| s.wrapping_add(*b)) != 0 {
                return Err(AmlError::InvalidDataTable);
            }
            vm.load_table(&data[36..len])?;
            host.aml_checkpoint()?;
            data = &data[len..];
            sig = b"SSDT";
        }
        vm.install_region_handler(RegionSpace::SystemIO, Ports);
        vm.enable_notifications();
        Ok(Box::new(Self { host, vm }))
    }
    fn trigger(&self, n: u8) -> i32 {
        let mut result = 0;
        for (kind, prefix) in [(1, 'L'), (2, 'E')] {
            let Ok(path) = format!("\\_GPE._{prefix}{n:02X}").parse::<AmlName>() else { return 0; };
            if let Ok(method) = self.vm.namespace.lock().get(path) {
                if result != 0 || !matches!(&*method, Object::Method { flags, .. } if flags.arg_count() == 0) { return 0; }
                result = kind;
            }
        }
        result
    }
    fn dispatch(&mut self, n: u8) -> Result<(), AmlError> {
        self.host.reset();
        let trigger = match self.trigger(n) {
            1 => GpeTrigger::Level, 2 => GpeTrigger::Edge, _ => return Err(AmlError::InvalidEventMethod)
        };
        let result = self.vm.dispatch_gpe(n, trigger);
        let notifications = self.vm.take_notifications();
        result?;
        self.host.aml_checkpoint()?;
        for event in notifications {
            self.vm.namespace.lock().traverse(|scope, level| {
                for (name, (flags, object)) in &level.values {
                    if !flags.is_alias() && core::ptr::eq(&**object, &*event.target) {
                        let path = AmlName::from_name_seg(*name).resolve(scope)?;
                        log(&format!("Notify {path} value={}", event.value));
                    }
                }
                Ok(true)
            })?;
        }
        Ok(())
    }
}

/// The immutable OSData bytes are borrowed only during loading. All method
/// code and namespace values are owned by the returned boot-lifetime VM.
#[no_mangle]
pub unsafe extern "C" fn pear_vm_create(data: *const u8, len: usize) -> *mut c_void {
    match Runtime::load(core::slice::from_raw_parts(data, len)) {
        Ok(vm) => Box::into_raw(vm).cast(),
        Err(e) => { log(&format!("load error {e:?}")); core::ptr::null_mut() }
    }
}
/// Both operations below are worker-only and receive the handle from create.
#[no_mangle]
pub unsafe extern "C" fn pear_vm_event(ptr: *mut c_void, number: u8, run: bool) -> i32 {
    let vm = &mut *ptr.cast::<Runtime>();
    if !run { return vm.trigger(number); }
    match vm.dispatch(number) {
        Ok(()) => 0,
        Err(e) => { log(&format!("GPE 0x{number:02X} error {e:?}")); -1 }
    }
}
