// SPDX-License-Identifier: MIT
//! Resident AML namespace. Only the SCI worker holds or dereferences this VM.
#![no_std]
extern crate alloc;
mod interrupt_remap;
mod link_transaction;
#[path = "../../../pearboot/src/irq_resource.rs"]
mod irq_resource;

use acpi::{Handler, Handle, PhysicalMapping, PciAddress};
use acpi::aml::{AmlError, GpeTrigger, Interpreter, namespace::AmlName, object::Object,
    ec::{discover_ec, discover_smbus, EcController, EcIo, SmbusOwner},
    op_region::{OpRegion, RegionHandler, RegionSpace}};
use alloc::{boxed::Box, format, rc::Rc, sync::Arc, vec};
use core::{alloc::{GlobalAlloc, Layout}, cell::Cell, ffi::c_void, sync::atomic::{AtomicU64, Ordering}};

extern "C" {
    fn pear_aml_alloc(size: usize, align: usize) -> *mut u8;
    fn pear_aml_free(ptr: *mut u8, size: usize);
    fn pear_aml_abort() -> !;
    fn pear_aml_log(data: *const u8, len: usize);
    fn pear_aml_time() -> u64;
    fn pear_aml_delay(us: u32);
    fn pear_aml_port(port: u16, width: u32, write: bool, value: *mut u32) -> bool;
    fn pear_aml_ec_port(port: u16, write: bool, value: *mut u8) -> bool;
    fn pear_aml_ec_gpe_allowed(number: u8) -> bool;
    fn pear_aml_pci(op: u32, segment: u16, bus: u8, dev: u8, function: u8) -> u32;
    fn pear_aml_pci_read(segment: u16, bus: u8, dev: u8, function: u8, reg: u8, value: *mut u32) -> bool;
}

fn pci(op: u32, address: PciAddress) -> u32 {
    // The boot-lifetime provider serializes all configuration cycles.
    unsafe { pear_aml_pci(op, address.segment(), address.bus(), address.device(), address.function()) }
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

// A nonzero permit binds one _EJ0 call to the selected q35 bridge and
// slot. The high word contains BSEL, the low word a one-hot eject mask.
#[derive(Default)]
struct Ports {
    permit: AtomicU64,
    selected: AtomicU64,
}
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
struct OwnedPorts(Arc<Ports>);
impl RegionHandler for OwnedPorts {
    fn read(&self, r: &OpRegion, o: usize, w: usize) -> Result<u64, AmlError> {
        Ports::access(r, o, w, false, 0)
    }
    fn write(&self, r: &OpRegion, o: usize, w: usize, v: u64) -> Result<(), AmlError> {
        let port = r.base.checked_add(o as u64).ok_or(AmlError::IndexOutOfBounds)?;
        if port == 0xcc8 {
            let permit = self.0.permit.swap(0, Ordering::Relaxed);
            if permit == 0 || v != permit & 0xffff_ffff ||
                self.0.selected.load(Ordering::Relaxed) != permit >> 32 {
                return Err(AmlError::HostAccessDenied);
            }
        }
        Ports::access(r, o, w, true, v as u32)?;
        if port == 0xcd0 { self.0.selected.store(v, Ordering::Relaxed); }
        Ok(())
    }
}

// EC hardware is opt-in and independently gated by the platform expert.
struct KernelEcIo;
impl EcIo for KernelEcIo {
    fn read(&self, port: u16) -> Result<u8, AmlError> {
        let mut value = 0;
        if unsafe { pear_aml_ec_port(port, false, &mut value) } { Ok(value) }
        else { Err(AmlError::HostAccessDenied) }
    }
    fn write(&self, port: u16, mut value: u8) -> Result<(), AmlError> {
        if unsafe { pear_aml_ec_port(port, true, &mut value) } { Ok(()) }
        else { Err(AmlError::HostAccessDenied) }
    }
    fn pause(&self) { unsafe { pear_aml_delay(10) } }
}
type KernelEc = EcController<KernelEcIo>;
struct OwnedEc(Arc<KernelEc>);
impl RegionHandler for OwnedEc {
    fn read(&self, region: &OpRegion, offset: usize, width: usize) -> Result<u64, AmlError> {
        self.0.read(region, offset, width)
    }
    fn write(&self, region: &OpRegion, offset: usize, width: usize, value: u64) -> Result<(), AmlError> {
        self.0.write(region, offset, width, value)
    }
}

#[derive(Default)]
struct Budget {
    steps: Cell<u32>,
    delay: Cell<u64>,
    denied: Cell<bool>,
    handles: Cell<u32>,
    ec_enabled: Cell<bool>,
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
    fn read_config(&self, a: PciAddress, offset: u16, width: u16) -> u32 {
        if !matches!(width, 1 | 2 | 4) || offset % width != 0 || offset >= 64 || offset + width > 64 {
            return self.deny();
        }
        let mut value = 0;
        if !unsafe { pear_aml_pci_read(a.segment(), a.bus(), a.device(), a.function(),
            (offset & !3) as u8, &mut value) } { return self.deny(); }
        (value >> ((offset & 3) * 8)) & (u32::MAX >> (32 - width * 8))
    }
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
    // Reads go through the enumerator's config lock and ownership checks.
    // Writes remain denied, including Command/BAR/interrupt registers.
    fn read_pci_u8(&self, a: PciAddress, offset: u16) -> u8 { self.read_config(a, offset, 1) as u8 }
    fn write_pci_u8(&self, _: PciAddress, _: u16, _: u8) { self.deny() }
    fn read_pci_u16(&self, a: PciAddress, offset: u16) -> u16 { self.read_config(a, offset, 2) as u16 }
    fn write_pci_u16(&self, _: PciAddress, _: u16, _: u16) { self.deny() }
    fn read_pci_u32(&self, a: PciAddress, offset: u16) -> u32 { self.read_config(a, offset, 4) }
    fn write_pci_u32(&self, _: PciAddress, _: u16, _: u32) { self.deny() }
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
    fn aml_allow_unmapped_global_lock(&self) -> bool { !self.0.ec_enabled.get() }
    fn aml_checkpoint(&self) -> Result<(), AmlError> {
        if self.0.denied.get() { return Err(AmlError::HostAccessDenied); }
        self.0.steps.set(self.0.steps.get().checked_sub(1).ok_or(AmlError::ExecutionLimit)?);
        Ok(())
    }
}

// No operation-region owner is installed during namespace loading.
fn load_namespace(mut data: &[u8], host: &Host) -> Result<Interpreter<Host>, AmlError> {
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
    Ok(vm)
}

struct Runtime { host: Host, vm: Interpreter<Host>, ports: Arc<Ports>, ec: Option<Arc<KernelEc>> }
impl Runtime {
    fn load(data: &[u8], enable_ec: bool) -> Result<Box<Self>, AmlError> {
        let host = Host::default();
        let mut vm = load_namespace(data, &host)?;
        let ports = Arc::new(Ports::default());
        vm.install_region_handler(RegionSpace::SystemIO, OwnedPorts(ports.clone()));
        vm.enable_notifications();
        let mut runtime = Box::new(Self { host, vm, ports, ec: None });
        if enable_ec { runtime.attach_ec()?; }
        Ok(runtime)
    }
    fn attach_ec(&mut self) -> Result<(), AmlError> {
        self.host.reset();
        let Some(desc) = discover_ec(&self.vm)? else {
            log("no supported EC described by firmware");
            return Ok(());
        };
        // The native owner currently permits only conventional EC ports.
        // Never steal an AML GPE method or an unrelated device's ports.
        if (desc.data, desc.command) != (0x62, 0x66) ||
            !unsafe { pear_aml_ec_gpe_allowed(desc.gpe) } {
            return Err(AmlError::HostAccessDenied);
        }
        for prefix in ['L', 'E'] {
            let path = format!("\\_GPE._{prefix}{:02X}", desc.gpe).parse::<AmlName>()?;
            if self.vm.namespace.lock().get(path).is_ok() { return Err(AmlError::HostAccessDenied); }
        }
        self.host.0.ec_enabled.set(true);
        let hosts = discover_smbus(&self.vm, &desc)?;
        let ec = Arc::new(EcController::new(desc, KernelEcIo, 1000).reserve_smbus(&hosts));
        if !hosts.is_empty() {
            self.vm.install_region_handler(RegionSpace::SmBus, SmbusOwner::new(ec.clone(), hosts.clone(), 32));
        }
        self.vm.install_region_handler(RegionSpace::EmbeddedControl, OwnedEc(ec.clone()));
        let reg = "_REG".parse::<AmlName>()?.resolve(&ec.description.path)?;
        if let Ok(method) = self.vm.namespace.lock().get(reg.clone()) {
            if !matches!(&*method, Object::Method { flags, .. } if flags.arg_count() == 2) {
                return Err(AmlError::InvalidEventMethod);
            }
        }
        self.vm.evaluate_if_present(reg, vec![Object::Integer(3).wrap(), Object::Integer(1).wrap()])?;
        for host in &hosts {
            let reg = "_REG".parse::<AmlName>()?.resolve(&host.path)?;
            if let Ok(method) = self.vm.namespace.lock().get(reg.clone()) {
                if !matches!(&*method, Object::Method { flags, .. } if flags.arg_count() == 2) {
                    return Err(AmlError::InvalidEventMethod);
                }
            }
            self.vm.evaluate_if_present(reg, vec![Object::Integer(4).wrap(), Object::Integer(1).wrap()])?;
            log(&format!("EC SMBus owner {} query={:02X}", host.path, host.query));
        }
        self.host.aml_checkpoint()?;
        self.vm.take_notifications(); // Initialization must not run hotplug actions.
        log(&format!("EC owner {} GPE={:02X}", ec.description.path, ec.description.gpe));
        self.ec = Some(ec);
        Ok(())
    }
    fn trigger(&self, n: u8) -> i32 {
        if self.ec.as_ref().is_some_and(|ec| ec.description.gpe == n) { return 1; }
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
    fn hotplug(&self, path: &AmlName, value: u8) -> Result<(), AmlError> {
        let address = self.vm.pci_address_for_device(path)?;
        if value == 1 {
            if pci(1, address) != 0 { return Err(AmlError::HostAccessDenied); }
            return Ok(());
        }
        let method = "_EJ0".parse::<AmlName>()?.resolve(path)?;
        let object = self.vm.namespace.lock().get(method.clone())?;
        if !matches!(&*object, Object::Method { flags, .. } if flags.arg_count() == 1) {
            return Err(AmlError::InvalidEventMethod);
        }
        let selector = "BSEL".parse::<AmlName>()?.resolve(&path.parent()?)?;
        let bus = self.vm.evaluate(selector, vec![])?.as_integer()?;
        let slot = "_SUN".parse::<AmlName>()?.resolve(path)?;
        let device = self.vm.evaluate(slot, vec![])?.as_integer()?;
        if bus > u32::MAX as u64 || device != address.device() as u64 || address.function() != 0 {
            return Err(AmlError::PrtInvalidAddress);
        }
        // Never grant a firmware eject until the PCI provider has stopped
        // all clients and verified the endpoint's interrupt and DMA state.
        if pci(3, address) != 0 { return Err(AmlError::TableBusy); }
        self.ports.selected.store(u64::MAX, Ordering::Relaxed);
        self.ports.permit.store((bus << 32) | (1 << device), Ordering::Relaxed);
        let result = self.vm.evaluate(method, vec![Object::Integer(1).wrap()]);
        self.ports.permit.store(0, Ordering::Relaxed);
        // Even a failing AML method may have already removed the device.
        let confirmed = pci(4, address);
        result?;
        if confirmed != 0 { return Err(AmlError::HostAccessDenied); }
        Ok(())
    }

    fn dispatch(&mut self, n: u8) -> Result<(), AmlError> {
        self.host.reset();
        let trigger = match self.trigger(n) {
            1 => GpeTrigger::Level, 2 => GpeTrigger::Edge, _ => return Err(AmlError::InvalidEventMethod)
        };
        if let Some(ec) = &self.ec { ec.begin_event(); }
        let result = if let Some(ec) = self.ec.clone().filter(|ec| ec.description.gpe == n) {
            // Query the controller while this level GPE is masked, then
            // dispatch AML outside the EC transaction guard. Bounded drain.
            (|| {
                for _ in 0..16 {
                    let code = ec.query()?;
                    if code == 0 { return Ok(()); }
                    self.vm.dispatch_ec_query(&ec.description.path, code)?;
                }
                Err(AmlError::ExecutionLimit)
            })()
        } else { self.vm.dispatch_gpe(n, trigger) };
        let notifications = self.vm.take_notifications();
        result?;
        self.host.aml_checkpoint()?;
        for event in notifications {
            let mut target = None;
            self.vm.namespace.lock().traverse(|scope, level| {
                for (name, (flags, object)) in &level.values {
                    if !flags.is_alias() && core::ptr::eq(&**object, &*event.target) {
                        let path = AmlName::from_name_seg(*name).resolve(scope)?;
                        target = Some(path);
                        break;
                    }
                }
                Ok(target.is_none())
            })?;
            if let Some(path) = target {
                log(&format!("Notify {path} value={}", event.value));
                if matches!(event.value, 1 | 3) && matches!(&*event.target, Object::Device) {
                    // A declined request is not a GPE failure. Re-enable
                    // the source so other slots remain operational.
                    if let Err(error) = self.hotplug(&path, event.value) {
                        log(&format!("hotplug {path} failed: {error:?}"));
                    }
                }
            }
        }
        Ok(())
    }
}

/// The immutable OSData bytes are borrowed only during loading. All method
/// code and namespace values are owned by the returned boot-lifetime VM.
#[no_mangle]
pub unsafe extern "C" fn pear_vm_create(data: *const u8, len: usize, enable_ec: bool) -> *mut c_void {
    if data.is_null() || len == 0 { return core::ptr::null_mut(); }
    match Runtime::load(core::slice::from_raw_parts(data, len), enable_ec) {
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
