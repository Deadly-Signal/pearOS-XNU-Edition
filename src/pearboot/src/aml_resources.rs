// SPDX-License-Identifier: MIT
//! Evaluate AML namespace objects without firmware-specific I/O. This module
//! is shared by pearBoot and host tests, using the same pinned interpreter.
extern crate alloc;

use alloc::{rc::Rc, vec, vec::Vec};
use core::cell::Cell;
use ::acpi::{
    aml::{namespace::{AmlName, NamespaceLevelKind}, object::Object, AmlError, Interpreter},
    Handle, Handler, PciAddress, PhysicalMapping,
};
use crate::acpi;

/// Preserve SDT headers: their length fields delimit the unpadded stream.
pub fn snapshot_tables(dsdt: &[u8], ssdts: &[&[u8]]) -> Result<Vec<u8>, &'static str> {
    let mut bytes = Vec::new();
    for (index, table) in core::iter::once(dsdt).chain(ssdts.iter().copied()).enumerate() {
        let signature = if index == 0 { b"DSDT" } else { b"SSDT" };
        let length = acpi::validate_sdt(table, signature).map_err(|_| "invalid AML table")?;
        bytes.try_reserve(length).map_err(|_| "cannot allocate AML snapshot")?;
        bytes.extend_from_slice(&table[..length]);
    }
    Ok(bytes)
}

/// Read-only access to validated firmware memory and PCI configuration.
pub trait FirmwareReads {
    fn memory(&self, address: usize, width: usize) -> Option<u64>;
    fn pci(&self, address: PciAddress, offset: u16, width: usize) -> Option<u64>;
    fn io(&self, _port: u16, _width: usize) -> Option<u64> { None }
    fn monotonic_ns(&self) -> Option<u64> { None }
    fn delay_us(&self, _microseconds: u64) -> bool { false }
}

const MAX_AML_STEPS: u32 = 500_000;

#[derive(Clone)]
struct ReadOnlyHandler<'a> {
    denied: Rc<Cell<bool>>,
    next_mutex: Rc<Cell<u32>>,
    #[cfg(test)]
    locks: Rc<core::cell::RefCell<Vec<(u32, bool)>>>,
    steps: Rc<Cell<u32>>,
    delay_remaining_us: Rc<Cell<u64>>,
    access: Option<&'a dyn FirmwareReads>,
    tables: &'a [&'a [u8]],
}
impl<'a> ReadOnlyHandler<'a> {
    fn new(access: Option<&'a dyn FirmwareReads>) -> Self {
        Self { denied: Rc::new(Cell::new(false)), next_mutex: Rc::new(Cell::new(0)),
            #[cfg(test)]
            locks: Default::default(),
            steps: Rc::new(Cell::new(MAX_AML_STEPS)), delay_remaining_us: Rc::new(Cell::new(500_000)), access, tables: &[] }
    }
    fn reject(&self) { self.denied.set(true); }
    fn check(&self) -> Result<(), &'static str> {
        if self.denied.get() { Err("AML requires unsupported hardware access") } else { Ok(()) }
    }
    fn read_memory(&self, address: usize, width: usize) -> u64 {
        if let Some(value) = self.access.and_then(|a| a.memory(address, width)) { value }
        else { self.reject(); 0 }
    }
    fn delay(&self, us: u64) {
        let remaining = self.delay_remaining_us.get();
        if us > remaining || us > 100_000 || !self.access.is_some_and(|a| a.delay_us(us)) {
            self.reject();
        } else {
            self.delay_remaining_us.set(remaining - us);
        }
    }
    fn read_pci(&self, address: PciAddress, offset: u16, width: usize) -> u64 {
        if let Some(value) = self.access.and_then(|a| a.pci(address, offset, width)) { value }
        else { self.reject(); 0 }
    }
}
macro_rules! memory_access {
    ($read:ident, $write:ident, $ty:ty) => {
        fn $read(&self, address: usize) -> $ty {
            self.read_memory(address, core::mem::size_of::<$ty>()) as $ty
        }
        fn $write(&self, _address: usize, _value: $ty) { self.reject(); }
    };
}
macro_rules! pci_access {
    ($read:ident, $write:ident, $ty:ty) => {
        fn $read(&self, address: PciAddress, offset: u16) -> $ty {
            self.read_pci(address, offset, core::mem::size_of::<$ty>()) as $ty
        }
        fn $write(&self, _address: PciAddress, _offset: u16, _value: $ty) { self.reject(); }
    };
}
macro_rules! io_access {
    ($read:ident, $write:ident, $ty:ty) => {
        fn $read(&self, port: u16) -> $ty {
            if let Some(value) = self.access.and_then(|a| a.io(port, core::mem::size_of::<$ty>())) {
                value as $ty
            } else { self.reject(); 0 }
        }
        fn $write(&self, _port: u16, _value: $ty) { self.reject(); }
    };
}
impl Handler for ReadOnlyHandler<'_> {
    unsafe fn map_physical_region<T>(&self, _physical_address: usize, _size: usize)
        -> PhysicalMapping<Self, T>
    {
        // Discovery constructs no fixed registers or FACS mappings.
        // Never fabricate a mapping.
        unreachable!("AML discovery does not map hardware")
    }
    fn unmap_physical_region<T>(_region: &PhysicalMapping<Self, T>) {}

    memory_access!(read_u8, write_u8, u8);
    memory_access!(read_u16, write_u16, u16);
    memory_access!(read_u32, write_u32, u32);
    memory_access!(read_u64, write_u64, u64);
    io_access!(read_io_u8, write_io_u8, u8);
    io_access!(read_io_u16, write_io_u16, u16);
    io_access!(read_io_u32, write_io_u32, u32);
    pci_access!(read_pci_u8, write_pci_u8, u8);
    pci_access!(read_pci_u16, write_pci_u16, u16);
    pci_access!(read_pci_u32, write_pci_u32, u32);

    fn nanos_since_boot(&self) -> u64 {
        if let Some(value) = self.access.and_then(|a| a.monotonic_ns()) { value }
        else { self.reject(); 0 }
    }
    fn stall(&self, microseconds: u64) { self.delay(microseconds); }
    fn sleep(&self, milliseconds: u64) {
        if let Some(us) = milliseconds.checked_mul(1000) { self.delay(us); }
        else { self.reject(); }
    }
    fn create_mutex(&self) -> Handle {
        let next = self.next_mutex.get();
        self.next_mutex.set(next.saturating_add(1));
        Handle(next)
    }
    fn acquire(&self, _mutex: Handle, _timeout: u16) -> Result<(), AmlError> {
        #[cfg(test)]
        self.locks.borrow_mut().push((_mutex.0, true));
        Ok(())
    }
    fn release(&self, _mutex: Handle) {
        #[cfg(test)]
        self.locks.borrow_mut().push((_mutex.0, false));
    }
    fn handle_fatal_error(&self, _typ: u8, _code: u32, _arg: u64) { self.reject(); }

    fn aml_data_table(&self, signature: &str, oem_id: &str, table_id: &str) -> Option<&[u8]> {
        fn matches(field: &[u8], value: &str) -> bool {
            if value.is_empty() { return true; }
            let end = field.iter().rposition(|b| *b != 0 && *b != b' ').map_or(0, |i| i + 1);
            value.as_bytes() == &field[..end]
        }
        self.tables.iter().copied().find(|table| table.len() >= 36 &&
            matches(&table[..4], signature) && matches(&table[10..16], oem_id) &&
            matches(&table[16..24], table_id))
    }

    fn aml_checkpoint(&self) -> Result<(), AmlError> {
        if self.denied.get() { return Err(AmlError::HostAccessDenied); }
        let remaining = self.steps.get().checked_sub(1).ok_or(AmlError::ExecutionLimit)?;
        self.steps.set(remaining);
        Ok(())
    }
}

fn child(path: &AmlName, name: &str) -> Result<AmlName, &'static str> {
    name.parse::<AmlName>().and_then(|name| name.resolve(path)).map_err(|_| "invalid AML name")
}

fn root_id(object: &Object) -> bool {
    match object {
        Object::String(s) => s == "PNP0A03" || s == "PNP0A08",
        Object::Integer(id) => matches!(*id, 0x030ad041 | 0x080ad041),
        Object::Package(ids) => ids.iter().any(|id| match &**id {
            Object::String(_) | Object::Integer(_) => root_id(id),
            _ => false,
        }),
        _ => false,
    }
}

fn optional_integer(interpreter: &Interpreter<ReadOnlyHandler<'_>>, path: &AmlName,
    name: &str, default: u64) -> Result<u64, &'static str> {
    match interpreter.evaluate_if_present(child(path, name)?, vec![])
        .map_err(|e| aml_error(e, "AML integer evaluation failed"))? {
        Some(value) => value.as_integer().map_err(|_| "AML integer type mismatch"),
        None => Ok(default),
    }
}

/// Evaluate an already-discovered DSDT and all SSDTs, in firmware order.
/// Preserve the segment and bus-number aperture of each root bridge.
/// Hardware writes and initialization are forbidden.
pub fn evaluate(
    fadt: &[u8], dsdt: &[u8], ssdts: &[&[u8]], out: &mut [acpi::PciRootResource],
) -> Result<usize, &'static str> {
    evaluate_with_access(fadt, dsdt, ssdts, out, None)
}

fn aml_error(error: AmlError, fallback: &'static str) -> &'static str {
    match error {
        AmlError::ExecutionLimit => "AML execution budget exhausted",
        AmlError::HostAccessDenied => "AML requires unsupported hardware access",
        AmlError::LibUnimplemented => "AML opcode unsupported",
        _ => fallback,
    }
}

pub fn evaluate_with_access(
    fadt: &[u8], dsdt: &[u8], ssdts: &[&[u8]], out: &mut [acpi::PciRootResource],
    access: Option<&dyn FirmwareReads>,
) -> Result<usize, &'static str> {
    evaluate_with_routes(fadt, dsdt, ssdts, out, access, &mut [])
        .map(|(count, _)| count)
}

/// Optional route extraction is isolated from successful resource discovery:
/// _PIC/_PRT/link failures discard the interrupt map, never the BAR map.
pub fn evaluate_with_routes(
    fadt: &[u8], dsdt: &[u8], ssdts: &[&[u8]], out: &mut [acpi::PciRootResource],
    access: Option<&dyn FirmwareReads>, routes: &mut [acpi::PciIntxRoute],
) -> Result<(usize, usize), &'static str> {
    evaluate_with_catalog(fadt, dsdt, ssdts, &[], out, access, routes)
}

/// Extra tables are validated snapshots from the firmware root table, not
/// definition blocks to execute. DataTableRegion can inspect their headers.
pub fn evaluate_with_catalog(
    fadt: &[u8], dsdt: &[u8], ssdts: &[&[u8]], extra_tables: &[&[u8]],
    out: &mut [acpi::PciRootResource], access: Option<&dyn FirmwareReads>,
    routes: &mut [acpi::PciIntxRoute],
) -> Result<(usize, usize), &'static str> {
    evaluate_with_catalog_stats(fadt, dsdt, ssdts, extra_tables, out, access, routes)
        .map(|(count, routes, _)| (count, routes))
}

pub fn evaluate_with_catalog_stats(
    fadt: &[u8], dsdt: &[u8], ssdts: &[&[u8]], extra_tables: &[&[u8]],
    out: &mut [acpi::PciRootResource], access: Option<&dyn FirmwareReads>,
    routes: &mut [acpi::PciIntxRoute],
) -> Result<(usize, usize, usize), &'static str> {
    let fadt_len = acpi::validate_sdt(fadt, b"FACP").map_err(|_| "invalid FADT")?;
    let fadt = &fadt[..fadt_len];
    let mut catalog = vec![fadt];
    if fadt.len() < 116 { return Err("short FADT"); }
    // Discovery never touches PM1 or FACS. Hardware-reduced and
    // memory-backed fixed registers are irrelevant to this namespace pass.
    let dsdt_len = acpi::validate_sdt(dsdt, b"DSDT").map_err(|_| "invalid DSDT")?;
    let dsdt = &dsdt[..dsdt_len];
    for table in ssdts {
        let length = acpi::validate_sdt(table, b"SSDT").map_err(|_| "invalid SSDT")?;
        catalog.push(&table[..length]);
    }
    for table in extra_tables {
        let signature = table.get(..4).ok_or("short ACPI table")?.try_into().unwrap();
        let length = acpi::validate_sdt(table, signature).map_err(|_| "invalid catalog table")?;
        catalog.push(&table[..length]);
    }
    let mut handler = ReadOnlyHandler::new(access);
    handler.tables = &catalog;
    let interpreter = Interpreter::new_discovery(handler.clone(), dsdt[8]);
    interpreter.load_table(&dsdt[36..]).map_err(|e| aml_error(e, "DSDT AML load failed"))?;
    handler.check()?;
    for table in ssdts {
        let length = acpi::validate_sdt(table, b"SSDT").map_err(|_| "invalid SSDT")?;
        interpreter.load_table(&table[36..length]).map_err(|e| aml_error(e, "SSDT AML load failed"))?;
        handler.check()?;
    }
    // Do not run _INI, _REG, _PIC or _OSC: firmware remains the owner.
    // Collect paths under the lock, then release it before evaluating methods.
    let mut devices = Vec::new();
    interpreter.namespace.lock().traverse(|path, level| {
        if level.kind == NamespaceLevelKind::Device {
            devices.push(path.clone());
        }
        Ok(true)
    }).map_err(|_| "AML namespace traversal failed")?;

    let initial_dynamic_count = interpreter.dynamic_table_count();
    let mut count = 0;
    let mut roots = Vec::new();
    for path in &devices {
        let mut matches = false;
        for name in ["_HID", "_CID"] {
            if let Some(value) = interpreter.evaluate_if_present(child(&path, name)?, vec![])
                .map_err(|e| aml_error(e, "AML device ID evaluation failed"))? {
                matches |= root_id(&value);
            }
        }
        handler.check()?;
        if !matches { continue; }
        if optional_integer(&interpreter, &path, "_STA", 0x0f)? & 3 != 3 { continue; }
        let segment = u16::try_from(optional_integer(&interpreter, &path, "_SEG", 0)?)
            .map_err(|_| "PCI segment out of range")?;
        let bbn = match interpreter.evaluate_if_present(child(&path, "_BBN")?, vec![])
            .map_err(|e| aml_error(e, "PCI _BBN evaluation failed"))? {
            Some(value) => Some(u8::try_from(value.as_integer().map_err(|_| "invalid _BBN")?)
                .map_err(|_| "PCI bus out of range")?),
            None => None,
        };
        let crs = interpreter.evaluate(child(&path, "_CRS")?, vec![])
            .map_err(|e| aml_error(e, "PCI _CRS evaluation failed"))?;
        handler.check()?;
        let buffer = crs.as_buffer().map_err(|_| "PCI _CRS did not return a buffer")?;
        let n = acpi::parse_aml_root_resources(buffer, &mut out[count..])
            .map_err(|_| "invalid PCI _CRS resource template")?;
        acpi::assign_root(&mut out[count..count + n], segment, bbn)
            .map_err(|_| "incomplete PCI _CRS windows")?;
        if let Some(bus) = out[count..count+n].iter().find(|r| r.kind == 2) {
            roots.push((path.clone(), segment, bus.root_start_bus));
        }
        count += n;
    }
    handler.check()?;
    if interpreter.dynamic_table_count() != initial_dynamic_count {
        let mut current = Vec::new();
        interpreter.namespace.lock().traverse(|path, level| {
            if level.kind == NamespaceLevelKind::Device { current.push(path.clone()); }
            Ok(true)
        }).map_err(|_| "AML namespace traversal failed")?;
        if current != devices { return Err("dynamic AML changed PCI topology during discovery"); }
    }
    if count == 0 { return Err("no active PCI root in AML"); }
    acpi::validate_root_topology(&out[..count]).map_err(|_| "overlapping PCI _CRS roots")?;
    let dynamic_count = interpreter.dynamic_table_count();
    let route_count = if routes.is_empty() { 0 } else {
        discover_routes(&interpreter, &handler, &devices, &roots, routes).unwrap_or(0)
    };
    Ok((count, route_count, dynamic_count))
}

fn discover_routes(interpreter: &Interpreter<ReadOnlyHandler<'_>>, handler: &ReadOnlyHandler<'_>,
    devices: &[AmlName], roots: &[(AmlName, u16, u8)], out: &mut [acpi::PciIntxRoute],
) -> Result<usize, &'static str> {
    // Select APIC routing in this disposable AML namespace. Any attempted
    // firmware write fails closed; no _SRS or interrupt programming occurs.
    interpreter.evaluate_if_present("\\_PIC".parse().map_err(|_| "invalid _PIC")?,
        vec![Object::Integer(1).wrap()]).map_err(|_| "_PIC failed")?;
    let mut count = 0;
    for path in devices {
        let Some(prt) = interpreter.evaluate_if_present(child(path, "_PRT")?, vec![])
            .map_err(|_| "_PRT failed")? else { continue; };
        let (segment, bus) = if let Some((_, seg, bus)) = roots.iter().find(|(p, _, _)| p == path) {
            (*seg, *bus)
        } else {
            // A bridge's _PRT describes its secondary bus, not its own BDF.
            let address = interpreter.pci_address_for_device(path).map_err(|_| "invalid _PRT bridge")?;
            let header = handler.read_pci_u8(address, 0x0e);
            let buses = handler.read_pci_u32(address, 0x18);
            handler.aml_checkpoint().map_err(|_| "bridge read denied")?;
            let secondary = (buses >> 8) as u8;
            if header & 0x7f != 1 || buses as u8 != address.bus() ||
                secondary <= address.bus() || ((buses >> 16) as u8) < secondary {
                return Err("invalid _PRT bridge bus");
            }
            (address.segment(), secondary)
        };
        let Object::Package(entries) = &*prt else { return Err("invalid _PRT package"); };
        for entry in entries {
            let Object::Package(fields) = &**entry else { return Err("invalid _PRT entry"); };
            if fields.len() != 4 { return Err("invalid _PRT entry length"); }
            let adr = fields[0].as_integer().map_err(|_| "invalid _PRT address")?;
            let pin = fields[1].as_integer().map_err(|_| "invalid _PRT pin")?;
            let index = fields[3].as_integer().map_err(|_| "invalid _PRT index")?;
            let function = adr & 0xffff;
            if adr >> 16 > 31 || (function > 7 && function != 0xffff) || pin > 3 {
                return Err("invalid _PRT address or pin");
            }
            let (gsi, flags, source) = match &*fields[2] {
                Object::Integer(0) => (u32::try_from(index).map_err(|_| "invalid GSI")?, 7, acpi::PciIntxSource::DIRECT),
                Object::String(name) => {
                    let source = name.parse::<AmlName>().map_err(|_| "invalid link name")?;
                    let link = if source.search_rules_apply() {
                        interpreter.namespace.lock().search_for_level(&source, path)
                            .map_err(|_| "missing interrupt link")?
                    } else {
                        source.resolve(path).map_err(|_| "invalid link path")?
                    };
                    let crs = interpreter.evaluate(child(&link, "_CRS")?, vec![])
                        .map_err(|_| "link _CRS failed")?;
                    let index = u32::try_from(index).map_err(|_| "invalid link index")?;
                    let (gsi, flags) = acpi::link_irq(crs.as_buffer().map_err(|_| "invalid link _CRS")?,
                        index as usize).ok_or("invalid link IRQ")?;
                    let source = acpi::PciIntxSource::link(&link.as_string(), index)
                        .ok_or("unrepresentable interrupt link path")?;
                    (gsi, flags, source)
                }
                _ => return Err("unsupported interrupt link source"),
            };
            let route = acpi::PciIntxRoute { segment, bus, device: (adr >> 16) as u8,
                function: function as u8, pin: pin as u8 + 1, flags, gsi, source };
            if let Some(previous) = out[..count].iter().find(|r| r.segment == segment &&
                r.bus == bus && r.device == route.device && r.function == route.function && r.pin == route.pin) {
                if previous != &route { return Err("conflicting _PRT entries"); }
                continue;
            }
            *out.get_mut(count).ok_or("too many interrupt routes")? = route;
            count += 1;
        }
    }
    handler.aml_checkpoint().map_err(|_| "interrupt route evaluation denied")?;
    Ok(count)
}

#[cfg(all(test, unix))]
#[path = "aml_q35_test.rs"]
mod q35_test;

#[cfg(test)]
mod tests {
    extern crate std;
    use super::*;

    /// Replay acpidump text without granting access to the machine running
    /// the tests. Keep vendor tables outside the source tree.
    #[test]
    #[ignore = "set ACPI_DUMP to an acpidump text capture"]
    fn firmware_capture() {
        let text = std::fs::read_to_string(std::env::var_os("ACPI_DUMP").unwrap()).unwrap();
        let mut tables = Vec::new();
        for section in text.split("\n\n") {
            let mut lines = section.lines();
            let Some((signature, _)) = lines.next().and_then(|s| s.split_once(" @ ")) else { continue };
            if !matches!(signature, "DSDT" | "SSDT" | "MCFG" | "FACP" | "DMAR") { continue; }
            let mut data = Vec::new();
            for line in lines {
                let (pos, row) = line.trim_start().split_once(": ").unwrap();
                assert_eq!(usize::from_str_radix(pos, 16).unwrap(), data.len());
                for byte in row.split("  ").next().unwrap().split_ascii_whitespace() {
                    data.push(u8::from_str_radix(byte, 16).unwrap());
                }
            }
            assert_eq!(acpi::validate_sdt(&data, signature.as_bytes().try_into().unwrap()).unwrap(), data.len());
            tables.push(data);
        }
        let get = |sig: &[u8]| tables.iter().find(|t| t.starts_with(sig)).unwrap().as_slice();
        let mut allocations = [acpi::McfgAllocation { base: 0, segment: 0, start_bus: 0, end_bus: 0 }; 64];
        let count = acpi::parse_mcfg(get(b"MCFG"), &mut allocations).unwrap();
        assert!(count > 0);
        for range in &allocations[..count] {
            std::println!("MCFG: segment {:04x}, buses {:02x}-{:02x}, base {:#x}",
                range.segment, range.start_bus, range.end_bus, range.base);
        }
        acpi::fadt_dsdt_address(get(b"FACP")).unwrap();
        if let Some(table) = tables.iter().find(|t| t.starts_with(b"DMAR")) {
            let topology = crate::dmar::Topology::parse(table).unwrap();
            std::println!("DMAR: {} units, interrupt remapping advertised: {}", topology.units.len(), topology.interrupt_remapping);
            for unit in &topology.units {
                std::println!("DRHD: segment {:04x}, base {:#x}, include_all={}, scopes={}",
                    unit.segment, unit.registers, unit.include_all, unit.scopes.len());
            }
        }
        let dsdt = get(b"DSDT");
        // A table dump does not contain the firmware's live NVS or register
        // contents. Model those reads explicitly and report their use.
        struct Replay(Cell<usize>);
        impl FirmwareReads for Replay {
            fn memory(&self, _: usize, _: usize) -> Option<u64> {
                self.0.set(self.0.get() + 1);
                Some(0)
            }
            fn pci(&self, _: PciAddress, _: u16, _: usize) -> Option<u64> {
                self.0.set(self.0.get() + 1);
                Some(u64::MAX)
            }
        }
        let replay = Replay(Cell::new(0));
        let vm = Interpreter::new_discovery(ReadOnlyHandler::new(Some(&replay)), dsdt[8]);
        vm.load_table(&dsdt[36..]).unwrap();
        let mut loaded = 0;
        for table in tables.iter().filter(|t| t.starts_with(b"SSDT")) {
            vm.load_table(&table[36..]).unwrap_or_else(|e| panic!("SSDT {loaded}: {e:?}"));
            loaded += 1;
        }
        let mut devices = 0;
        vm.namespace.lock().traverse(|_, level| {
            if level.kind == NamespaceLevelKind::Device { devices += 1; }
            Ok(true)
        }).unwrap();
        assert!(devices > 0);
        std::println!("Validated {count} MCFG ranges, FADT, DSDT and {loaded} SSDTs; {devices} devices, {} simulated reads", replay.0.get());
        // This is discovery only. Do not install an EC controller or write
        // firmware registers based on an offline capture.
        use ::acpi::aml::ec::{discover_ec, discover_smbus};
        match discover_ec(&vm) {
            Ok(Some(ec)) => {
                std::println!("Offline EC candidate: {ec:?}");
                match discover_smbus(&vm, &ec) {
                    Ok(hosts) => std::println!("Offline SMBus candidates: {hosts:?}"),
                    Err(error) => std::println!("SMBus discovery unsupported: {error:?}"),
                }
            }
            Ok(None) => std::println!("No supported EC candidate"),
            Err(error) => std::println!("EC discovery unsupported: {error:?}"),
        }
        std::println!("Offline replay only; {} simulated reads in total. Live EC/SMBus and IRQ delivery NOT VERIFIED.", replay.0.get());
    }

    const EMPTY: acpi::PciRootResource = acpi::PciRootResource {
        segment: 0, root_start_bus: 0, root_end_bus: 255, kind: 0, general_flags: 0, type_flags: 0,
        granularity: 0, minimum: 0, maximum: 0, translation: 0, length: 0,
    };

    // AML fixtures are real bytecode, not mocks of the interpreter. The
    // package length includes its own encoded bytes (ACPI 6.x section 20).
    fn package(opcode: &[u8], payload: &[u8]) -> Vec<u8> {
        let mut bytes = opcode.to_vec();
        if payload.len() < 63 {
            bytes.push((payload.len() + 1) as u8);
        } else {
            let n = payload.len() + 2;
            assert!(n < 4096);
            bytes.extend([0x40 | (n as u8 & 0x0f), (n >> 4) as u8]);
        }
        bytes.extend(payload);
        bytes
    }

    fn table(signature: &[u8; 4], aml: &[u8]) -> Vec<u8> {
        let mut bytes = vec![0u8; 36];
        bytes[..4].copy_from_slice(signature);
        bytes[4..8].copy_from_slice(&((36 + aml.len()) as u32).to_le_bytes());
        bytes[8] = 2;
        bytes.extend_from_slice(aml);
        checksum(&mut bytes);
        bytes
    }

    #[test]
    fn snapshot_preserves_full_tables_in_firmware_order() {
        let dsdt = table(b"DSDT", &[1]);
        let first = table(b"SSDT", &[2, 3]);
        let mut last = table(b"SSDT", &[4]);
        assert_eq!(snapshot_tables(&dsdt, &[&first, &last]).unwrap(),
            [dsdt.as_slice(), &first, &last].concat());
        assert!(snapshot_tables(&first, &[]).is_err());
        assert!(snapshot_tables(&dsdt, &[&dsdt]).is_err());
        last[36] ^= 1;
        assert!(snapshot_tables(&dsdt, &[&first, &last]).is_err());
    }

    fn checksum(bytes: &mut [u8]) {
        bytes[9] = 0;
        bytes[9] = 0u8.wrapping_sub(bytes.iter().fold(0u8, |a, b| a.wrapping_add(*b)));
    }

    fn fadt() -> Vec<u8> {
        let mut fadt = table(b"FACP", &[0; 240]);
        fadt[56..60].copy_from_slice(&0x600u32.to_le_bytes());
        fadt[64..68].copy_from_slice(&0x604u32.to_le_bytes());
        fadt[88] = 4;
        fadt[89] = 2;
        checksum(&mut fadt);
        fadt
    }

    fn resources() -> Vec<u8> {
        // WordBusNumber, small IO consumer for CF8-CFF, DWordMemory,
        // QWordMemory and EndTag. The consumer must never authorize BARs.
        let mut bytes = vec![0x88, 13, 0, 2, 0x0c, 0,
            0, 0, 0, 0, 255, 0, 0, 0, 0, 1,
            0x47, 1, 0xf8, 0x0c, 0xf8, 0x0c, 1, 8];
        bytes.extend([0x87, 23, 0, 0, 0x0c, 0]);
        for n in [0, 0x8000_0000u32, 0x8fff_ffff, 0, 0x1000_0000] {
            bytes.extend(n.to_le_bytes());
        }
        bytes.extend([0x8a, 43, 0, 0, 0x0c, 0]);
        for n in [0, 0x1_0000_0000u64, 0x1_0fff_ffff, 0x1000_0000, 0x1000_0000] {
            bytes.extend(n.to_le_bytes());
        }
        bytes.extend([0x79, 0]);
        bytes
    }

    fn name_buffer(name: &[u8; 4], data: &[u8]) -> Vec<u8> {
        let mut name_op = vec![0x08];
        name_op.extend(name);
        let mut buffer = vec![0x0a, data.len() as u8]; // BytePrefix, length
        buffer.extend(data);
        name_op.extend(package(&[0x11], &buffer));
        name_op
    }

    fn dsdt(method: bool, segment: u8, resources: &[u8]) -> Vec<u8> {
        let mut dev = b"PCI0".to_vec();
        // Name(_HID, EisaId("PNP0A08"))
        dev.extend([0x08, b'_', b'H', b'I', b'D', 0x0c, 0x41, 0xd0, 0x0a, 0x08]);
        dev.extend([0x08, b'_', b'S', b'E', b'G', 0x0a, segment]);
        if method {
            let mut body = b"_CRS".to_vec();
            body.extend([0, 0xa4]); // zero arguments; Return(RSRC)
            body.extend(b"RSRC");
            dev.extend(package(&[0x14], &body));
        } else {
            dev.extend(name_buffer(b"_CRS", resources));
        }
        let mut scope = b"_SB_".to_vec();
        scope.extend(package(&[0x5b, 0x82], &dev));
        table(b"DSDT", &package(&[0x10], &scope))
    }

    fn ssdt(resources: &[u8]) -> Vec<u8> {
        let mut scope = vec![0x5c, 0x2e]; // root prefix + DualNamePrefix
        scope.extend(b"_SB_PCI0");
        scope.extend(name_buffer(b"RSRC", resources));
        table(b"SSDT", &package(&[0x10], &scope))
    }

    #[test]
    fn evaluates_crs_method_using_buffer_defined_in_ssdt() {
        let mut out = [EMPTY; 8];
        let fadt = fadt();
        let data = resources();
        let dsdt = dsdt(true, 0, &data);
        let ssdt = ssdt(&data);
        assert_eq!(evaluate(&fadt, &dsdt, &[&ssdt], &mut out), Ok(3));
        assert_eq!(out[0].kind, 2);
        assert_eq!(out[0].maximum, 255);
        assert_eq!(out[1].minimum, 0x8000_0000);
        assert_eq!(out[2].minimum, 0x1_0000_0000);
        assert_eq!(out[2].translation, 0x1000_0000);
    }

    #[test]
    fn evaluates_named_crs_buffer_and_preserves_nonzero_segment() {
        let mut out = [EMPTY; 8];
        let fadt = fadt();
        let data = resources();
        assert_eq!(evaluate(&fadt, &dsdt(false, 0, &data), &[], &mut out), Ok(3));
        assert_eq!(evaluate(&fadt, &dsdt(false, 1, &data), &[], &mut out), Ok(3));
        assert!(out[..3].iter().all(|r| r.segment == 1));
    }

    #[test]
    fn rejects_malformed_resources_and_corrupt_ssdt() {
        let mut out = [EMPTY; 8];
        let fadt = fadt();
        let mut data = resources();
        data.pop(); // missing EndTag checksum byte
        assert_eq!(evaluate(&fadt, &dsdt(false, 0, &data), &[], &mut out),
            Err("invalid PCI _CRS resource template"));
        let mut secondary = ssdt(&resources());
        secondary[9] ^= 1;
        assert_eq!(evaluate(&fadt, &dsdt(true, 0, &resources()), &[&secondary], &mut out),
            Err("invalid SSDT"));
    }

    struct MockReads;
    impl FirmwareReads for MockReads {
        fn io(&self, port: u16, width: usize) -> Option<u64> {
            (port == 0x608 && width == 4).then_some(7)
        }
        fn monotonic_ns(&self) -> Option<u64> { Some(1000) }
        fn delay_us(&self, us: u64) -> bool { us <= 100_000 }
        fn memory(&self, address: usize, width: usize) -> Option<u64> {
            (address == 0x12345000 && width == 1).then_some(1)
        }
        fn pci(&self, address: PciAddress, offset: u16, width: usize) -> Option<u64> {
            (address.segment() == 0 && address.bus() == 0 &&
                address.device() == 31 && address.function() == 0 &&
                offset == 0x60 && width == 1).then_some(1)
        }
    }

    fn root_with_method(extra: &[u8], method: &[u8]) -> Vec<u8> {
        let mut dev = b"PCI0".to_vec();
        dev.extend([0x08, b'_', b'H', b'I', b'D', 0x0c, 0x41, 0xd0, 0x0a, 0x08]);
        dev.extend(name_buffer(b"RSRC", &resources()));
        dev.extend(extra);
        let mut body = b"_CRS".to_vec();
        body.push(0);
        body.extend(method);
        dev.extend(package(&[0x14], &body));
        let mut scope = b"_SB_".to_vec();
        scope.extend(package(&[0x5b, 0x82], &dev));
        table(b"DSDT", &package(&[0x10], &scope))
    }

    fn field() -> Vec<u8> {
        package(&[0x5b, 0x81], b"REG0\x01FLD0\x08")
    }

    fn conditional_return(predicate: &[u8]) -> Vec<u8> {
        let mut then = predicate.to_vec();
        then.extend(b"\xa4RSRC");
        let mut body = package(&[0xa0], &then);
        body.extend([0xa4, 0]);
        body
    }

    #[test]
    fn reads_firmware_memory_operation_region() {
        let mut region = b"\x5b\x80REG0\x00\x0c\x00\x50\x34\x12\x01".to_vec();
        region.extend(field());
        let dsdt = root_with_method(&region, &conditional_return(b"FLD0"));
        let mut out = [EMPTY; 8];
        assert_eq!(evaluate_with_access(&fadt(), &dsdt, &[], &mut out, Some(&MockReads)), Ok(3));
        assert_eq!(evaluate(&fadt(), &dsdt, &[], &mut out),
            Err("AML requires unsupported hardware access"));
    }

    #[test]
    fn reads_pci_operation_region_at_nonzero_register_base() {
        let mut dev = b"LPC0\x08_ADR\x0c\x00\x00\x1f\x00".to_vec();
        dev.extend(b"\x5b\x80REG0\x02\x0a\x60\x01");
        dev.extend(field());
        let dsdt = root_with_method(&package(&[0x5b, 0x82], &dev),
            &conditional_return(b"\x5e\x2eLPC0FLD0"));
        let mut out = [EMPTY; 8];
        assert_eq!(evaluate_with_access(&fadt(), &dsdt, &[], &mut out, Some(&MockReads)), Ok(3));
    }

    #[test]
    fn ec_owner_discovery_and_query_transactions() {
        use ::acpi::aml::{ec::{discover_ec, EcController, EcIo}, op_region::{OpRegion, RegionHandler, RegionSpace}};
        use std::{collections::VecDeque, sync::{Arc, Mutex}};
        type Cycle = (bool, u16, u8);
        struct Mock(Arc<Mutex<VecDeque<Cycle>>>);
        impl EcIo for Mock {
            fn read(&self, port: u16) -> Result<u8, AmlError> {
                let (write, p, v) = self.0.lock().unwrap().pop_front().unwrap();
                assert_eq!((write, p), (false, port));
                Ok(v)
            }
            fn write(&self, port: u16, value: u8) -> Result<(), AmlError> {
                assert_eq!(self.0.lock().unwrap().pop_front(), Some((true, port, value)));
                Ok(())
            }
            fn pause(&self) {}
        }
        let mut vm = Interpreter::new_discovery(ReadOnlyHandler::new(None), 2);
        let mut dev = b"EC00\x08_HID\x0dPNP0C09\x00\x08_GPE\x0a\x17".to_vec();
        dev.extend(name_buffer(b"_CRS", &[0x47, 1, 0x62,0,0x62,0,1,1,
            0x4b,0x66,0,1,0x79,0]));
        dev.extend(b"\x08_GLK\x00\x08FLAG\x00");
        dev.extend(package(&[0x14], b"_Q12\x00\x70\x01FLAG"));
        vm.load_table(&package(&[0x5b, 0x82], &dev)).unwrap();
        let desc = discover_ec(&vm).unwrap().unwrap();
        assert_eq!((desc.data, desc.command, desc.gpe), (0x62, 0x66, 0x17));
        let queue = Arc::new(Mutex::new(VecDeque::from([
            (false,0x66,0), (true,0x66,0x80), (false,0x66,0),
            (true,0x62,0x42), (false,0x66,1), (false,0x62,0xab),
            (false,0x66,0), (true,0x66,0x81), (false,0x66,0),
            (true,0x62,0x42), (false,0x66,0), (true,0x62,0x55), (false,0x66,0),
            (false,0x66,0x20), (true,0x66,0x84), (false,0x66,1), (false,0x62,0x12),
            (false,0x66,0),
            (false,0x66,0), (true,0x66,0x80), (false,0x66,2),
            (false,0x66,2), (false,0x66,2),
        ])));
        let ec = EcController::new(desc.clone(), Mock(queue.clone()), 4);
        let mut region = OpRegion { space: RegionSpace::EmbeddedControl, base: 0x40,
            length: 4, parent_device_path: desc.path.clone() };
        assert_eq!(ec.read(&region, 2, 1), Ok(0xab));
        assert_eq!(ec.write(&region, 2, 1, 0x55), Ok(()));
        assert!(ec.read(&region, 4, 1).is_err());
        region.parent_device_path = "\\OTHR".parse().unwrap();
        assert_eq!(ec.read(&region, 0, 1), Err(AmlError::HostAccessDenied));
        let code = ec.query().unwrap();
        assert_eq!(code, 0x12);
        vm.dispatch_ec_query(&desc.path, code).unwrap();
        assert_eq!(vm.evaluate("\\EC00.FLAG".parse().unwrap(), vec![]).unwrap().as_integer(), Ok(1));
        assert_eq!(ec.query(), Ok(0));
        assert_eq!(ec.read_byte(0), Err(AmlError::EcTimeout));
        assert_eq!(ec.read_byte(0), Err(AmlError::EcOffline));
        assert!(queue.lock().unwrap().is_empty());

        // Shared-with-firmware EC needs real FACS arbitration.
        vm.namespace.lock().insert("\\EC00._GLK".parse().unwrap(), Object::Integer(1).wrap()).unwrap();
        assert_eq!(discover_ec(&vm), Err(AmlError::HostAccessDenied));
    }

    #[test]
    fn ec_smbus_aml_buffer_access_and_result() {
        use ::acpi::aml::{ec::{discover_ec, discover_smbus, EcController, EcIo, SmbusOwner},
            op_region::{OpRegion, RegionHandler, RegionSpace}};
        use std::{collections::VecDeque, sync::{Arc, Mutex}};
        type Cycle = (bool, u16, u8);
        struct Mock(Arc<Mutex<VecDeque<Cycle>>>);
        impl EcIo for Mock {
            fn read(&self, port: u16) -> Result<u8, AmlError> {
                let (write, p, v) = self.0.lock().unwrap().pop_front().expect("unexpected read");
                assert_eq!((write, p), (false, port));
                Ok(v)
            }
            fn write(&self, port: u16, value: u8) -> Result<(), AmlError> {
                assert_eq!(self.0.lock().unwrap().pop_front(), Some((true, port, value)));
                Ok(())
            }
            fn pause(&self) {}
        }
        let mut vm = Interpreter::new_discovery(ReadOnlyHandler::new(None), 2);
        let mut ec = b"EC00\x08_HID\x0c\x41\xd0\x0c\x09\x08_GPE\x0a\x17".to_vec();
        ec.extend(name_buffer(b"_CRS", &[0x47,1,0x62,0,0x62,0,1,1,0x4b,0x66,0,1,0x79,0]));
        let mut host = b"SMB0\x08_HID\x0dACPI0001\x00\x08_EC_\x0b\x30\x20".to_vec();
        host.extend(b"\x5b\x80REG0\x04\x0b\x10\x0b\x0a\xf0");
        host.extend(package(&[0x5b,0x81], b"REG0\x05\x01\x05\x06FB00\x08\x01\x05\x8cFW01\x08"));
        host.extend(package(&[0x14], b"RD00\x00\xa4FB00"));
        host.extend(package(&[0x14], b"WR00\x01\xa4\x70\x68FB00"));
        host.extend(package(&[0x14], b"PC00\x01\xa4\x70\x68FW01"));
        host.extend(name_buffer(b"BUFF", &[0;34]));
        host.extend(package(&[0x14], b"CP00\x01\x70\x70\x68FW01BUFF\xa4BUFF"));
        ec.extend(package(&[0x5b,0x82], &host));
        vm.load_table(&package(&[0x5b,0x82], &ec)).unwrap();
        let desc = discover_ec(&vm).unwrap().unwrap();
        let hosts = discover_smbus(&vm, &desc).unwrap();
        assert_eq!(hosts.len(),1);
        assert_eq!(hosts[0].query,0x30);
        assert_eq!(vm.evaluate("\\EC00.SMB0.RD00".parse().unwrap(),vec![]).unwrap_err(),
            AmlError::NoHandlerForRegionAccess(RegionSpace::SmBus));
        let mut cycles = VecDeque::new();
        let rd = |q: &mut VecDeque<Cycle>, o: u8, v: u8| {
            q.extend([(false,0x66,0),(true,0x66,0x80),(false,0x66,0),
                (true,0x62,0x20+o),(false,0x66,1),(false,0x62,v)]);
        };
        let wr = |q: &mut VecDeque<Cycle>, o: u8, v: u8| {
            q.extend([(false,0x66,0),(true,0x66,0x81),(false,0x66,0),
                (true,0x62,0x20+o),(false,0x66,0),(true,0x62,v),(false,0x66,0)]);
        };
        let start = |q: &mut VecDeque<Cycle>, cmd| {
            rd(q,0,0); wr(q,2,0x16); wr(q,3,cmd);
        };
        start(&mut cycles,0x10); wr(&mut cycles,0,7); rd(&mut cycles,0,0);
        rd(&mut cycles,1,0x80); rd(&mut cycles,4,0xab);
        start(&mut cycles,0x10); wr(&mut cycles,4,0x33); wr(&mut cycles,0,6);
        rd(&mut cycles,0,0); rd(&mut cycles,1,0x1f);
        for _ in 0..2 {
            start(&mut cycles,0x11); wr(&mut cycles,4,0x33); wr(&mut cycles,5,0x44);
            wr(&mut cycles,0,0x8c); rd(&mut cycles,0,0); rd(&mut cycles,1,0x80);
            rd(&mut cycles,4,0x55); rd(&mut cycles,5,0x66);
        }
        let queue = Arc::new(Mutex::new(cycles));
        let ec = Arc::new(EcController::new(desc.clone(), Mock(queue.clone()), 8).reserve_smbus(&hosts));
        let region = OpRegion { space: RegionSpace::EmbeddedControl, base: 0x20, length: 40,
            parent_device_path: desc.path };
        assert_eq!(ec.read(&region, 0, 1), Err(AmlError::HostAccessDenied));
        vm.install_region_handler(RegionSpace::SmBus, SmbusOwner::new(ec.clone(), hosts, 4));
        let reply = vm.evaluate("\\EC00.SMB0.RD00".parse().unwrap(),vec![]).unwrap();
        assert_eq!(reply.as_buffer().unwrap().len(),34);
        assert_eq!(&reply.as_buffer().unwrap()[..3], &[0,0,0xab]);
        let mut request = vec![0;34];
        request[2] = 0x33; request[3] = 0x44;
        let arg = || Object::Buffer(request.clone()).wrap();
        let reply = vm.evaluate("\\EC00.SMB0.WR00".parse().unwrap(),vec![arg()]).unwrap();
        assert_eq!(reply.as_buffer().unwrap()[0],0x1f);
        for method in ["PC00","CP00"] {
            let path = alloc::format!("\\EC00.SMB0.{method}").parse().unwrap();
            let reply = vm.evaluate(path, vec![arg()]).unwrap();
            assert_eq!(&reply.as_buffer().unwrap()[..4], &[0,0,0x55,0x66]);
        }
        assert!(vm.evaluate("\\EC00.SMB0.WR00".parse().unwrap(),vec![Object::Buffer(vec![0;3]).wrap()]).is_err());
        assert!(queue.lock().unwrap().is_empty());
    }

    #[test]
    fn malformed_packages_and_methods_fail_without_panicking() {
        // Variable packages must pad short initializers and reject excess
        // elements, even if AML reaches the end before the count is parsed.
        let mut vm = Interpreter::new_discovery(ReadOnlyHandler::new(None), 2);
        let mut aml = b"\x08PKG0".to_vec();
        aml.extend(package(&[0x13], &[0x0a, 3, 1]));
        vm.load_table(&aml).unwrap();
        let value = vm.evaluate("\\PKG0".parse().unwrap(), vec![]).unwrap();
        let Object::Package(values) = &*value else { panic!("not a package"); };
        assert_eq!(values.len(), 3);
        assert!(matches!(&*values[2], Object::Uninitialized));
        for payload in [&[1, 1, 1][..], &[][..], &[0x0c, 1, 0, 1, 0][..]] {
            let mut bad = b"\x08BAD0".to_vec();
            bad.extend(package(&[0x13], payload));
            assert!(vm.load_table(&bad).is_err());
        }
        let aml = package(&[0x14], b"BADM\x00\xa4");
        vm.load_table(&aml).unwrap();
        assert!(vm.evaluate("\\BADM".parse().unwrap(), vec![]).is_err());
        assert!(vm.load_table(&[0x5b]).is_err());
    }

    #[test]
    fn link_batch_planning_and_rollback() {
        use ::acpi::aml::pci_routing::{plan_links, apply_link_plan, apply_reserved_link_plan,
            choose_link, LinkIrqClaim, LinkReservation, LinkTransactionOutcome};
        struct Reservation {
            allow: bool,
            held: bool,
            outcome: Option<LinkTransactionOutcome>,
        }
        impl LinkReservation for Reservation {
            fn begin(&mut self, before: &[LinkIrqClaim], after: &[LinkIrqClaim]) -> Result<(), AmlError> {
                assert!(!self.held && self.outcome.is_none());
                assert_eq!(before.len(), 2);
                assert_eq!(after.len(), 2);
                assert!(before.iter().any(|r| r.gsi == 23));
                assert!(after.iter().any(|r| r.gsi == 22));
                if !self.allow { return Err(AmlError::HostAccessDenied); }
                self.held = true;
                Ok(())
            }
            fn finish(&mut self, outcome: LinkTransactionOutcome) -> Result<(), AmlError> {
                assert!(self.held);
                self.held = outcome == LinkTransactionOutcome::Quarantine;
                self.outcome = Some(outcome);
                Ok(())
            }
        }
        let mut vm = Interpreter::new_discovery(ReadOnlyHandler::new(None), 2);
        // Two exclusive level-triggered links. LNKA can use 18 or 22;
        // LNKB needs 18 when GSI 23 is occupied by another kernel owner.
        for (name, other, current) in [(b"LNKA",22,18),(b"LNKB",23,23)] {
            let mut link = name.to_vec();
            link.extend(name_buffer(b"_PRS", &[0x89,10,0,5,2,18,0,0,0,other,0,0,0,0x79,0]));
            link.extend(name_buffer(b"_CRS", &[0x89,6,0,5,1,current,0,0,0,0x79,0]));
            link.extend(package(&[0x14], b"_SRS\x01\x9d\x68_CRS"));
            vm.load_table(&package(&[0x5b,0x82], &link)).unwrap();
        }
        let a: AmlName = "\\LNKA".parse().unwrap();
        let b: AmlName = "\\LNKB".parse().unwrap();
        let reserved = choose_link(&vm, &b, |r| (r.irq == 23).then_some(0)).unwrap();
        let plan = plan_links(&vm, &[a.clone(),b.clone()], &[reserved], |_| Some(0)).unwrap();
        assert_eq!(plan.iter().find(|x| x.link == a).unwrap().after.irq,22);
        assert_eq!(plan.iter().find(|x| x.link == b).unwrap().after.irq,18);
        assert!(plan_links(&vm,&[a.clone(),a.clone()],&[], |_|Some(0)).is_err());
        assert!(plan_links(&vm,&[a.clone(),b.clone()],&[], |r|(r.irq==18).then_some(0)).is_err());
        let mut rejected = Reservation { allow: false, held: false, outcome: None };
        assert_eq!(apply_reserved_link_plan(&mut vm, &plan, &mut rejected), Err(AmlError::HostAccessDenied));
        for assignment in &plan {
            assert_eq!(choose_link(&vm,&assignment.link, |_|Some(0)).unwrap(),assignment.before);
        }
        // Fail the second _SRS; the first must be restored.
        let last = plan.last().unwrap();
        let path = "_SRS".parse::<AmlName>().unwrap().resolve(&last.link).unwrap();
        let saved = vm.namespace.lock().get(path.clone()).unwrap();
        vm.namespace.lock().insert(path.clone(),Object::native_method(1, |_| Ok(Object::Integer(0).wrap())).wrap()).unwrap();
        let mut owner = Reservation { allow: true, held: false, outcome: None };
        assert_eq!(apply_reserved_link_plan(&mut vm,&plan,&mut owner),Err(AmlError::PrtInvalidGsi));
        assert_eq!(owner.outcome, Some(LinkTransactionOutcome::RolledBack));
        assert!(!owner.held);
        for assignment in &plan {
            assert_eq!(choose_link(&vm,&assignment.link, |_|Some(0)).unwrap(),assignment.before);
        }
        vm.namespace.lock().insert(path,saved).unwrap();
        let mut owner = Reservation { allow: true, held: false, outcome: None };
        apply_reserved_link_plan(&mut vm,&plan,&mut owner).unwrap();
        assert_eq!(owner.outcome, Some(LinkTransactionOutcome::Committed));
        assert!(!owner.held);
        for assignment in &plan {
            assert_eq!(choose_link(&vm,&assignment.link, |_|Some(0)).unwrap(),assignment.after);
        }
        // An already-applied/stale plan cannot be replayed.
        assert!(apply_link_plan(&mut vm,&plan).is_err());
        // If a later _SRS corrupts another link, the individual readbacks
        // can still succeed. A complete group readback must catch it.
        let reverse: Vec<_> = plan.iter().map(|a| ::acpi::aml::pci_routing::LinkAssignment {
            link: a.link.clone(), before: a.after.clone(), after: a.before.clone()
        }).collect();
        apply_link_plan(&mut vm, &reverse).unwrap();
        let mut body = b"_SRS\x01\x9d\x68_CRS".to_vec();
        // Most constrained LNKB is programmed first; LNKA changes LNKB
        // behind the allocator's back. Store a malformed IRQ template.
        body.extend(b"\x9d\x11\x03\x01\x00\\LNKB_CRS");
        // Use a dual-name absolute path for the target.
        let n = body.len();
        body.splice(n-9.., b"\\\x2eLNKB_CRS".iter().copied());
        // Replace only LNKA's _SRS; keep the original for future tests.
        vm.load_table(&package(&[0x10], &[b"\\LNKA".as_slice(), &package(&[0x14], &body)].concat())).unwrap();
        let mut owner = Reservation { allow: true, held: false, outcome: None };
        assert_eq!(apply_reserved_link_plan(&mut vm,&plan,&mut owner),Err(AmlError::LinkRestoreFailed));
        assert_eq!(owner.outcome, Some(LinkTransactionOutcome::Quarantine));
        assert!(owner.held);
    }

    #[test]
    fn link_programming_requires_advertisement_and_readback() {
        use ::acpi::aml::pci_routing::{choose_link, program_link};
        let mut vm = Interpreter::new_discovery(ReadOnlyHandler::new(None), 2);
        let mut link = b"LNKA".to_vec();
        link.extend(name_buffer(b"_PRS", &[0x89, 10, 0, 13, 2, 18, 0, 0, 0, 22, 0, 0, 0, 0x79, 0]));
        link.extend(name_buffer(b"_CRS", &[0x89, 6, 0, 13, 1, 18, 0, 0, 0, 0x79, 0]));
        // Firmware copies Arg0 into its current resource template.
        link.extend(package(&[0x14], b"_SRS\x01\x9d\x68_CRS"));
        vm.load_table(&package(&[0x5b, 0x82], &link)).unwrap();
        let name = "\\LNKA".parse().unwrap();
        assert_eq!(choose_link(&vm, &name, |_| Some(0)).unwrap().irq, 18);
        assert_eq!(choose_link(&vm, &name, |r| (r.irq == 22).then_some(1)).unwrap().irq, 22);
        assert_eq!(choose_link(&vm, &name, |_| None), Err(AmlError::PrtInvalidGsi));
        assert_eq!(program_link(&mut vm, &name, 22).unwrap().irq, 22);
        assert_eq!(choose_link(&vm, &name, |r| Some(r.irq)).unwrap().irq, 22);
        assert_eq!(program_link(&mut vm, &name, 23), Err(AmlError::PrtInvalidGsi));
        // A no-op _SRS must never be mistaken for a successful change.
        vm.namespace.lock().insert("\\LNKA._SRS".parse().unwrap(),
            Object::native_method(1, |_| Ok(Object::Integer(0).wrap())).wrap()).unwrap();
        assert_eq!(program_link(&mut vm, &name, 18), Err(AmlError::PrtInvalidGsi));
        assert_eq!(program_link(&mut vm, &name, 22).unwrap().irq, 22);
    }

    #[test]
    fn routes_direct_and_linked_interrupts_from_aml_packages() {
        let mut link = b"LNKA".to_vec();
        link.extend(name_buffer(b"_CRS", &[0x89, 6, 0, 0x09, 1, 22, 0, 0, 0, 0x79, 0]));
        let mut extra = package(&[0x5b, 0x82], &link);
        // Name(_PRT, Package() { Package(4){0x2ffff,0,0,18},
        // Package(4){0x3ffff,1,"LNKA",0} })
        extra.extend(b"\x08_PRT");
        let mut rows = vec![2];
        rows.extend(package(&[0x12], &[4, 0x0c, 0xff, 0xff, 2, 0, 0, 0, 0x0a, 18]));
        rows.extend(package(&[0x12], b"\x04\x0c\xff\xff\x03\x00\x01\x0dLNKA\x00\x00"));
        extra.extend(package(&[0x12], &rows));
        let dsdt = root_with_method(&extra, b"\xa4RSRC");
        let mut windows = [EMPTY; 8];
        let mut routes = [acpi::PciIntxRoute::EMPTY; 8];
        assert_eq!(evaluate_with_routes(&fadt(), &dsdt, &[], &mut windows, None, &mut routes), Ok((3, 2)));
        assert_eq!(routes[0], acpi::PciIntxRoute { segment: 0, bus: 0, device: 2,
            function: 0xff, pin: 1, flags: 7, gsi: 18, source: acpi::PciIntxSource::DIRECT });
        assert_eq!(routes[1].gsi, 22);
        assert_eq!(routes[1].flags, 5);
        assert_eq!(routes[1].pin, 2);
        assert_eq!(routes[1].source, acpi::PciIntxSource::link("\\_SB_.PCI0.LNKA", 0).unwrap());
    }

    #[test]
    fn bounded_timer_delay_and_system_io() {
        let mut region = b"\x5b\x80REG0\x01\x0b\x08\x06\x0a\x04".to_vec();
        region.extend(package(&[0x5b, 0x81], b"REG0\x03FLD0\x20"));
        let mut method = vec![0x5b, 0x21, 0x0a, 10, 0x5b, 0x22, 1]; // Stall and Sleep
        method.extend(conditional_return(b"\x90\x93FLD0\x0a\x07\x93\x5b\x33\x0a\x0a"));
        let dsdt = root_with_method(&region, &method);
        let mut out = [EMPTY; 8];
        assert_eq!(evaluate_with_access(&fadt(), &dsdt, &[], &mut out, Some(&MockReads)), Ok(3));
        assert_eq!(evaluate(&fadt(), &dsdt, &[], &mut out), Err("AML requires unsupported hardware access"));
        let dsdt = root_with_method(&[], b"\x5b\x22\x0b\xe8\x03\xa4RSRC");
        assert_eq!(evaluate_with_access(&fadt(), &dsdt, &[], &mut out, Some(&MockReads)),
            Err("AML requires unsupported hardware access"));
    }

    #[test]
    fn bounded_dynamic_definition_blocks() {
        let oem = table(b"OEM1", b"\x08FLAG\x00");
        let mut body = b"\x5b\x1f\x0dOEM1\x00\x0d\x00\x0d\x00\x0d\\_SB.PCI0\x00\x0dFLAG\x00\x01".to_vec();
        body.extend(conditional_return(b"FLAG"));
        let dsdt = root_with_method(&[], &body);
        let mut out = [EMPTY; 8];
        assert_eq!(evaluate_with_catalog(&fadt(), &dsdt, &[], &[&oem], &mut out, None, &mut []), Ok((3, 0)));

        let ssdt = table(b"SSDT", b"\x08FLAG\x01");
        let dsdt = root_with_method(&name_buffer(b"TABL", &ssdt),
            b"\x5b\x20TABL\x60\xa4RSRC");
        assert_eq!(evaluate(&fadt(), &dsdt, &[], &mut out), Ok(3));

        // A partial load adds one name then hits a malformed opcode. The
        // failed block must disappear, leaving the existing namespace usable.
        let bad = table(b"SSDT", b"\x08GOOD\x01\x5b\xff");
        let interpreter = Interpreter::new_discovery(ReadOnlyHandler::new(None), 2);
        let mut aml = name_buffer(b"TABL", &bad);
        aml.extend(package(&[0x14], b"LOAD\x00\x5b\x20TABL\x60\xa4\x01"));
        aml.extend(package(&[0x14], b"TEST\x00\xa4\x01"));
        interpreter.load_table(&aml).unwrap();
        assert!(interpreter.evaluate("\\LOAD".parse().unwrap(), vec![]).is_err());
        assert_eq!(interpreter.evaluate("\\TEST".parse().unwrap(), vec![]).unwrap().as_integer().unwrap(), 1);
        assert!(interpreter.evaluate("\\GOOD".parse().unwrap(), vec![]).is_err());
    }

    #[test]
    fn unload_preserves_base_objects_and_rejects_stale_handles() {
        let mut vm = Interpreter::new_discovery(ReadOnlyHandler::new(None), 2);
        vm.load_table(b"\x08BASE\x00").unwrap();
        let mut block = package(&[0x5b, 0x82], b"DEV0\x08VAL0\x01");
        block.extend(b"\x06BASEALS0\x70\x01ALS0");
        let first = vm.install_definition_block(&block).unwrap();
        let second = vm.install_definition_block(&package(&[0x10], b"DEV0\x08VAL1\x01")).unwrap();
        assert_eq!(vm.unload_definition_block(first), Err(AmlError::TableBusy));
        vm.unload_definition_block(second).unwrap();
        assert!(vm.evaluate("\\DEV0.VAL1".parse().unwrap(), vec![]).is_err());
        assert!(vm.evaluate("\\DEV0.VAL0".parse().unwrap(), vec![]).is_ok());
        vm.unload_definition_block(first).unwrap();
        for path in ["\\DEV0", "\\DEV0.VAL0", "\\ALS0"] {
            assert!(vm.evaluate(path.parse().unwrap(), vec![]).is_err());
        }
        // A successful Store is not undone by a later unload.
        assert_eq!(vm.evaluate("\\BASE".parse().unwrap(), vec![]).unwrap().as_integer().unwrap(), 1);
        let again = vm.install_definition_block(&block).unwrap();
        assert_eq!(vm.unload_definition_block(first), Err(AmlError::UnknownTable));
        assert_eq!(vm.installed_tables(), [again]);
        vm.namespace.lock().insert("\\DEV0.HOST".parse().unwrap(), Object::Integer(2).wrap()).unwrap();
        assert_eq!(vm.unload_definition_block(again), Err(AmlError::TableBusy));
        assert!(vm.evaluate("\\ALS0".parse().unwrap(), vec![]).is_ok());
    }

    #[test]
    fn unload_aml_load_and_reload() {
        let mut vm = Interpreter::new_discovery(ReadOnlyHandler::new(None), 2);
        let mut aml = name_buffer(b"TABL", &table(b"SSDT", b"\x08GOOD\x01"));
        aml.extend(package(&[0x14], b"LOAD\x00\x5b\x20TABL\x60\xa4\x01"));
        vm.load_table(&aml).unwrap();
        for _ in 0..40 {
            vm.evaluate("\\LOAD".parse().unwrap(), vec![]).unwrap();
            assert!(vm.evaluate("\\GOOD".parse().unwrap(), vec![]).is_ok());
            vm.unload_definition_block(vm.installed_tables()[0]).unwrap();
            assert!(vm.evaluate("\\GOOD".parse().unwrap(), vec![]).is_err());
            assert_eq!(vm.dynamic_table_count(), 0);
        }
    }

    #[test]
    fn definition_block_rollback_restores_aliases_events_and_notifications() {
        let mut vm = Interpreter::new_discovery(ReadOnlyHandler::new(None), 2);
        let mut base = b"\x08OLD0\x00\x06OLD0ALS0\x5b\x02EVT0".to_vec();
        base.extend(package(&[0x5b, 0x82], b"DEV0"));
        base.extend(package(&[0x14], b"POLL\x00\xa4\x5b\x25EVT0\x00"));
        vm.load_table(&base).unwrap();
        vm.enable_notifications();
        let changes = b"\x70\x01ALS0\x5b\x24EVT0\x86DEV0\x01\x08NEW0\x01";
        let mut bad = changes.to_vec();
        bad.extend(b"\x08OLD0\x01");
        assert!(matches!(vm.install_definition_block(&bad), Err(AmlError::NameCollision(_))));
        assert!(vm.take_notifications().is_empty());
        assert!(vm.evaluate("\\NEW0".parse().unwrap(), vec![]).is_err());
        let read = |vm: &Interpreter<_>, name: &str| vm.evaluate(name.parse().unwrap(), vec![]).unwrap().as_integer().unwrap();
        assert_eq!(read(&vm, "\\OLD0"), 0);
        assert_ne!(read(&vm, "\\POLL"), 0);
        let id = vm.install_definition_block(changes).unwrap();
        assert_eq!(vm.unload_definition_block(id), Err(AmlError::TableBusy));
        assert_eq!(read(&vm, "\\OLD0"), 1);
        assert_eq!(read(&vm, "\\NEW0"), 1);
        assert_eq!(read(&vm, "\\POLL"), 0);
        assert_eq!(vm.take_notifications().len(), 1);
        vm.unload_definition_block(id).unwrap();
    }

    #[test]
    fn ec_query_requests_ordered_device_eject() {
        struct Bus(Vec<u32>);
        impl ::acpi::aml::HotplugHost for Bus {
            fn quiesce(&mut self, device: &AmlName) -> Result<(), AmlError> {
                assert_eq!(*device, "\\DEV0".parse().unwrap());
                self.0.push(1);
                Ok(())
            }
            fn rescan(&mut self, _: &AmlName, subtree: bool, status: u32) -> Result<(), AmlError> {
                assert!(subtree);
                self.0.push(status);
                Ok(())
            }
        }
        let mut device = b"DEV0\x08_STA\x0a\x0f".to_vec();
        device.extend(package(&[0x14], b"_EJ0\x01\x70\x00_STA"));
        device.extend(package(&[0x14], b"_QAB\x00\x86\\DEV0\x0a\x03"));
        let mut vm = Interpreter::new_discovery(ReadOnlyHandler::new(None), 2);
        vm.load_table(&package(&[0x5b, 0x82], &device)).unwrap();
        vm.enable_notifications();
        vm.dispatch_ec_query(&"\\DEV0".parse().unwrap(), 0xab).unwrap();
        let mut bus = Bus(vec![]);
        let event = vm.take_notifications().pop().unwrap();
        assert!(vm.dispatch_hotplug(&event, &mut bus).unwrap());
        assert_eq!(bus.0, [1, 0]);
    }

    #[test]
    fn deferred_events_and_zero_timeout_wait() {
        use ::acpi::aml::GpeTrigger;
        let mut aml = package(&[0x5b, 0x82], b"DEV0");
        let mut scope = b"_GPE".to_vec();
        scope.extend(package(&[0x14], b"_L2A\x00\x86\\DEV0\x01"));
        scope.extend(package(&[0x14], b"_E2A\x00\x86\\DEV0\x0a\x03"));
        aml.extend(package(&[0x10], &scope));
        aml.extend(b"\x5b\x02EVT0");
        aml.extend(package(&[0x14], b"POLL\x00\x5b\x24EVT0\xa4\x5b\x25EVT0\x00"));
        aml.extend(b"\x5b\x01MTX0\x00");
        aml.extend(package(&[0x14], b"LOCK\x00\x70\x5b\x23MTX0\x00\x00\x60\x5b\x27MTX0\xa4\x60"));
        let mut vm = Interpreter::new_discovery(ReadOnlyHandler::new(None), 2);
        vm.load_table(&aml).unwrap();
        vm.enable_notifications();
        vm.dispatch_gpe(42, GpeTrigger::Level).unwrap();
        vm.dispatch_gpe(42, GpeTrigger::Edge).unwrap();
        assert_eq!(vm.take_notifications().iter().map(|n| n.value).collect::<Vec<_>>(), [1, 3]);
        assert!(vm.take_notifications().is_empty());
        assert!(vm.dispatch_gpe(43, GpeTrigger::Level).is_err());
        assert_eq!(vm.evaluate("\\POLL".parse().unwrap(), vec![]).unwrap().as_integer().unwrap(), 0);
        assert_eq!(vm.evaluate("\\LOCK".parse().unwrap(), vec![]).unwrap().as_integer().unwrap(), 0);
    }

    #[test]
    fn lock_rule_and_error_unwind() {
        let handler = ReadOnlyHandler::new(None);
        let vm = Interpreter::new_discovery(handler.clone(), 2);
        let mut aml = b"\x5b\x80REG0\x03\x00\x01".to_vec();
        aml.extend(package(&[0x5b, 0x81], b"REG0\x11FLD0\x08"));
        // Explicit _GL plus LockRule must acquire FACS just once. Missing
        // EC backend fails the field access before the explicit Release.
        aml.extend(package(&[0x14], b"READ\x00\x5b\x23_GL_\x00\x00\xa4FLD0"));
        vm.load_table(&aml).unwrap();
        assert!(matches!(vm.evaluate("\\READ".parse().unwrap(), vec![]),
            Err(AmlError::NoHandlerForRegionAccess(_))));
        assert_eq!(&*handler.locks.borrow(), &[(0, true), (1, true), (1, false), (0, false)]);
        assert_eq!(vm.release_global_lock(), Err(AmlError::MutexNotOwned));
        assert!(!vm.namespace.lock().has_level(&"\\READ".parse().unwrap()));
    }

    #[test]
    fn scalar_custom_regions_and_index_bank_fields() {
        use ::acpi::aml::op_region::{OpRegion, RegionHandler, RegionSpace};
        extern crate std;
        use std::sync::{Arc, Mutex};

        // A mock indexed device with two selector registers and 4 data bytes.
        // No actual ports or EC writes are enabled in the loader.
        #[derive(Default)]
        struct Registers { index: u8, bank: u8, bytes: [u8; 4] }
        struct Backend(Arc<Mutex<Registers>>);
        impl RegionHandler for Backend {
            fn read(&self, region: &OpRegion, offset: usize, width: usize) -> Result<u64, AmlError> {
                assert_eq!(region.base, 0x40);
                if width != 1 { return Err(AmlError::InvalidFieldFlags); }
                let r = self.0.lock().unwrap();
                match offset {
                    0 => Ok(r.index as u64),
                    1 => Ok(r.bytes.get(r.index as usize).copied().ok_or(AmlError::IndexOutOfBounds)? as u64),
                    2 => Ok(r.bank as u64),
                    3 => Ok(r.bytes.get(r.bank as usize).copied().ok_or(AmlError::IndexOutOfBounds)? as u64),
                    _ => Err(AmlError::IndexOutOfBounds),
                }
            }
            fn write(&self, region: &OpRegion, offset: usize, width: usize, value: u64) -> Result<(), AmlError> {
                assert_eq!(region.base, 0x40);
                if width != 1 { return Err(AmlError::InvalidFieldFlags); }
                let mut r = self.0.lock().unwrap();
                match offset {
                    0 => r.index = value as u8,
                    1 => { let i = r.index as usize; *r.bytes.get_mut(i).ok_or(AmlError::IndexOutOfBounds)? = value as u8; }
                    2 => r.bank = value as u8,
                    3 => { let i = r.bank as usize; *r.bytes.get_mut(i).ok_or(AmlError::IndexOutOfBounds)? = value as u8; }
                    _ => return Err(AmlError::IndexOutOfBounds),
                }
                Ok(())
            }
        }
        let registers = Arc::new(Mutex::new(Registers { bytes: [1, 2, 3, 4], ..Registers::default() }));
        let interpreter = Interpreter::new_discovery(ReadOnlyHandler::new(None), 2);
        interpreter.install_region_handler(RegionSpace::EmbeddedControl, Backend(registers.clone()));
        let mut aml = b"\x5b\x80REG0\x03\x0a\x40\x0a\x04".to_vec();
        aml.extend(package(&[0x5b, 0x81], b"REG0\x01INDX\x08DATA\x08BANK\x08"));
        // IDX0 is at byte offset 2 of the indexed data space.
        aml.extend(package(&[0x5b, 0x86], b"INDXDATA\x01\x00\x10IDX0\x08"));
        // Bank 1, data at byte offset 3 of the backing region.
        aml.extend(package(&[0x5b, 0x87], b"REG0BANK\x01\x01\x00\x18BNK0\x08"));
        aml.extend(package(&[0x14], b"READ\x00\xa4IDX0"));
        aml.extend(package(&[0x14], b"BRED\x00\xa4BNK0"));
        aml.extend(package(&[0x14], b"WRIT\x00\x70\x0a\x2aIDX0\x70\x0a\x37BNK0\xa4\x01"));
        interpreter.load_table(&aml).unwrap();
        let evaluate = |name: &str| interpreter.evaluate(name.parse().unwrap(), vec![]).unwrap().as_integer().unwrap();
        assert_eq!(evaluate("\\READ"), 3);
        assert_eq!(evaluate("\\BRED"), 2);
        assert_eq!(evaluate("\\WRIT"), 1);
        assert_eq!(registers.lock().unwrap().bytes, [1, 55, 42, 4]);

        // An OS owner may also mediate standard spaces; no access should
        // reach the discovery handler's raw memory, port or PCI functions.
        for (id, space) in [(0, RegionSpace::SystemMemory), (1, RegionSpace::SystemIO),
                            (2, RegionSpace::PciConfig)] {
            let handler = ReadOnlyHandler::new(None);
            let vm = Interpreter::new_discovery(handler.clone(), 2);
            vm.install_region_handler(space, Backend(registers.clone()));
            let mut owned = aml.clone();
            owned[6] = id;
            vm.load_table(&owned).unwrap();
            vm.evaluate("\\WRIT".parse().unwrap(), vec![]).unwrap();
            assert_eq!(vm.evaluate("\\READ".parse().unwrap(), vec![]).unwrap().as_integer().unwrap(), 42);
            handler.check().unwrap();
        }

        // The loader's ordinary handler still has no installed EC backend.
        let interpreter = Interpreter::new_discovery(ReadOnlyHandler::new(None), 2);
        interpreter.load_table(&aml).unwrap();
        assert!(matches!(interpreter.evaluate("\\READ".parse().unwrap(), vec![]),
            Err(AmlError::NoHandlerForRegionAccess(RegionSpace::EmbeddedControl))));
    }

    #[test]
    fn unary_targets_and_full_length_comparisons() {
        // Not(0x55, Local0); FindSetLeftBit(0x80, Local1); both have targets.
        let mut method = vec![0x80, 0x0a, 0x55, 0x60, 0x81, 0x0a, 0x80, 0x61];
        method.extend(conditional_return(b"\x90\x93\x60\x0e\xaa\xff\xff\xff\xff\xff\xff\xff\x93\x61\x0a\x08"));
        let mut out = [EMPTY; 8];
        assert_eq!(evaluate(&fadt(), &root_with_method(&[], &method), &[], &mut out), Ok(3));
        let mut extra = name_buffer(b"BUF0", &[1,2,3,4,5]);
        extra.extend(name_buffer(b"BUF1", &[1,2,3,4,6]));
        let dsdt = root_with_method(&extra, &conditional_return(b"\x92\x93BUF0BUF1"));
        assert_eq!(evaluate(&fadt(), &dsdt, &[], &mut out), Ok(3));
        let dsdt = root_with_method(&[], &conditional_return(b"\x92\x93\x0dABCDE\x00\x0dABCDF\x00"));
        assert_eq!(evaluate(&fadt(), &dsdt, &[], &mut out), Ok(3));
    }

    #[test]
    fn access_as_selects_scalar_field_width() {
        let mut region = b"\x5b\x80REG0\x01\x0b\x08\x06\x0a\x04".to_vec();
        // AccessAs(DWordAcc, 0) overrides ByteAcc for the next field.
        region.extend(package(&[0x5b, 0x81], b"REG0\x01\x01\x03\x00FLD0\x20"));
        let dsdt = root_with_method(&region, &conditional_return(b"\x93FLD0\x0a\x07"));
        let mut out = [EMPTY; 8];
        assert_eq!(evaluate_with_access(&fadt(), &dsdt, &[], &mut out, Some(&MockReads)), Ok(3));
    }

    #[test]
    fn discovers_roots_without_fixed_power_registers() {
        let mut reduced = fadt();
        reduced[56..92].fill(0);
        reduced[114] |= 0x10; // HW_REDUCED_ACPI
        checksum(&mut reduced);
        let dsdt = root_with_method(&[], b"\xa4RSRC");
        let mut out = [EMPTY; 8];
        assert_eq!(evaluate(&reduced, &dsdt, &[], &mut out), Ok(3));
    }

    #[test]
    fn data_table_region_reads_validated_catalog_and_denies_writes() {
        let mut extra = b"\x5b\x88REG0\x0dTEST\x00\x0dPEAR\x00\x0dDATA\x00".to_vec();
        let mut fields = b"REG0\x01\x00".to_vec();
        fields.extend([0x40, 0x12]); // ReservedField(288 bits): skip SDT header
        fields.extend(b"FLD0\x08");
        extra.extend(package(&[0x5b, 0x81], &fields));
        let dsdt = root_with_method(&extra, &conditional_return(b"\x93FLD0\x0a\x2a"));
        let mut data = table(b"TEST", &[42]);
        data[10..16].copy_from_slice(b"PEAR  ");
        data[16..24].copy_from_slice(b"DATA    ");
        checksum(&mut data);
        let mut out = [EMPTY; 8];
        assert_eq!(evaluate_with_catalog(&fadt(), &dsdt, &[], &[&data], &mut out, None, &mut []), Ok((3, 0)));
        assert!(evaluate(&fadt(), &dsdt, &[], &mut out).is_err());
        let write = root_with_method(&extra, b"\x70\x01FLD0\xa4RSRC");
        assert_eq!(evaluate_with_catalog(&fadt(), &write, &[], &[&data], &mut out, None, &mut []),
            Err("AML requires unsupported hardware access"));
        data[36] ^= 1;
        assert!(evaluate_with_catalog(&fadt(), &dsdt, &[], &[&data], &mut out, None, &mut []).is_err());
    }

    #[test]
    fn match_package_with_raw_operators() {
        let mut predicate = vec![0x93, 0x89]; // LEqual(Match(...), One)
        predicate.extend(package(&[0x12], &[3, 1, 0x0a, 2, 0x0a, 3]));
        predicate.extend([1, 0x0a, 2, 0, 0, 0, 1]);
        let dsdt = root_with_method(&[], &conditional_return(&predicate));
        let mut out = [EMPTY; 8];
        assert_eq!(evaluate(&fadt(), &dsdt, &[], &mut out), Ok(3));
    }

    #[test]
    fn copy_object_and_divide_targets() {
        let mut out = [EMPTY; 8];
        let dsdt = root_with_method(&[], b"\x9dRSRC\x60\xa4\x60");
        assert_eq!(evaluate(&fadt(), &dsdt, &[], &mut out), Ok(3));
        // Divide(7, 3, Local0, Local1): remainder 1, quotient 2.
        let mut method = vec![0x78, 0x0a, 7, 0x0a, 3, 0x60, 0x61];
        method.extend(conditional_return(&[0x90, 0x93, 0x60, 1, 0x93, 0x61, 0x0a, 2]));
        assert_eq!(evaluate(&fadt(), &root_with_method(&[], &method), &[], &mut out), Ok(3));
        let dsdt = root_with_method(&[], &[0x78, 1, 0, 0, 0, 0xa4, 0]);
        assert!(evaluate(&fadt(), &dsdt, &[], &mut out).is_err());
    }

    #[test]
    fn concatenate_resource_templates_removes_intermediate_end_tags() {
        let data = resources();
        let split = 16 + 8 + 26; // bus, consumer IO and DWord descriptors
        let mut left = data[..split].to_vec();
        left.extend([0x79, 0]);
        let mut extra = name_buffer(b"LEFT", &left);
        extra.extend(name_buffer(b"RGHT", &data[split..]));
        let dsdt = root_with_method(&extra, b"\xa4\x84LEFTRGHT\x00");
        let mut out = [EMPTY; 8];
        assert_eq!(evaluate(&fadt(), &dsdt, &[], &mut out), Ok(3));
    }

    #[test]
    fn bounds_infinite_aml_loop_and_rejects_unsupported_opcode() {
        let mut out = [EMPTY; 8];
        let dsdt = root_with_method(&[], &package(&[0xa2], &[1, 0xa3]));
        assert_eq!(evaluate(&fadt(), &dsdt, &[], &mut out), Err("AML execution budget exhausted"));
        let dsdt = root_with_method(&[], &[0x5b, 0x88]); // truncated DataTableRegion
        assert!(evaluate(&fadt(), &dsdt, &[], &mut out).is_err());
    }

    #[test]
    fn forbidden_hardware_access_invalidates_discovery() {
        let handler = ReadOnlyHandler::new(None);
        let copy = handler.clone();
        assert!(handler.check().is_ok());
        copy.write_io_u8(0x1234, 0xff);
        assert!(handler.check().is_err());
    }
}
