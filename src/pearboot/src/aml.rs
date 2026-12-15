// SPDX-License-Identifier: MIT
//! Early AML resource discovery. Firmware owns hardware until ExitBootServices:
//! evaluate namespace objects and read validated ACPI NVS and ECAM regions.
//! Never initialize devices, write hardware, or read arbitrary MMIO/ports.
extern crate alloc;

use alloc::{vec, vec::Vec};
use core::{
    alloc::{GlobalAlloc, Layout},
    cell::Cell,
    ptr,
    sync::atomic::{AtomicPtr, Ordering},
};
use pearboot_core::{acpi, aml_resources::{self, FirmwareReads}, devtree::{ConfigTable, ACPI_20_GUID, ACPI_10_GUID}};
use ::acpi::PciAddress;
use r_efi::efi;

// Allocate through UEFI only while evaluating AML. The extra word stores the
// original pool pointer, since AllocatePool guarantees only 8-byte alignment.
struct PoolAllocator;
static SERVICES: AtomicPtr<efi::BootServices> = AtomicPtr::new(ptr::null_mut());

unsafe impl GlobalAlloc for PoolAllocator {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        let bs = SERVICES.load(Ordering::Relaxed);
        if bs.is_null() { return ptr::null_mut(); }
        let align = layout.align().max(core::mem::align_of::<usize>());
        let Some(size) = layout.size().checked_add(align - 1)
            .and_then(|n| n.checked_add(core::mem::size_of::<usize>())) else {
            return ptr::null_mut();
        };
        let mut base = ptr::null_mut();
        if ((*bs).allocate_pool)(efi::LOADER_DATA, size, &mut base) != efi::Status::SUCCESS {
            return ptr::null_mut();
        }
        let start = base as usize + core::mem::size_of::<usize>();
        let aligned = (start + align - 1) & !(align - 1);
        ((aligned as *mut usize).sub(1)).write(base as usize);
        aligned as *mut u8
    }

    unsafe fn dealloc(&self, pointer: *mut u8, _layout: Layout) {
        let bs = SERVICES.load(Ordering::Relaxed);
        if !bs.is_null() {
            let base = (pointer.cast::<usize>().sub(1)).read();
            ((*bs).free_pool)(base as *mut core::ffi::c_void);
        }
    }
}

#[global_allocator]
static ALLOCATOR: PoolAllocator = PoolAllocator;

struct PoolScope;
impl Drop for PoolScope {
    fn drop(&mut self) {
        SERVICES.store(ptr::null_mut(), Ordering::Relaxed);
    }
}

// Validate table pointers against the firmware's memory map before dereference.
// A fresh snapshot covers all ACPI tables; no table memory is mutated.
struct FirmwareMap {
    descriptors: Vec<efi::MemoryDescriptor>,
}
impl FirmwareMap {
    fn new(bs: &efi::BootServices) -> Result<Self, &'static str> {
        let mut buffer = vec![0u64; 512];
        let (size, stride) = loop {
            let mut size = buffer.len() * 8;
            let mut key = 0;
            let mut stride = 0;
            let mut version = 0;
            let status = (bs.get_memory_map)(&mut size, buffer.as_mut_ptr().cast(),
                &mut key, &mut stride, &mut version);
            if status == efi::Status::BUFFER_TOO_SMALL {
                // The allocation itself can add descriptors; allow slack and
                // retry with a bounded, geometrically growing buffer.
                let next = size.div_ceil(8).saturating_add(512).max(buffer.len() * 2);
                if next > 1024 * 1024 / 8 { return Err("EFI memory map exceeds limit"); }
                buffer.resize(next, 0);
                continue;
            }
            if status != efi::Status::SUCCESS || stride < core::mem::size_of::<efi::MemoryDescriptor>()
                || size > buffer.len() * 8 || size % stride != 0 {
                return Err("invalid EFI memory map");
            }
            break (size, stride);
        };
        let descriptors = (0..size).step_by(stride).map(|off| unsafe {
            ptr::read_unaligned(buffer.as_ptr().cast::<u8>().add(off).cast::<efi::MemoryDescriptor>())
        }).collect();
        Ok(Self { descriptors })
    }

    fn bytes(&self, address: u64, length: usize) -> Result<&[u8], &'static str> {
        let end = address.checked_add(length as u64).ok_or("ACPI address overflow")?;
        if address == 0 || length == 0 || !self.descriptors.iter().any(|d| {
            matches!(d.r#type, efi::ACPI_RECLAIM_MEMORY | efi::ACPI_MEMORY_NVS | efi::BOOT_SERVICES_DATA)
                && address >= d.physical_start
                && d.number_of_pages.checked_mul(4096)
                    .and_then(|n| d.physical_start.checked_add(n)).is_some_and(|top| end <= top)
        }) {
            return Err("ACPI table outside firmware memory");
        }
        Ok(unsafe { core::slice::from_raw_parts(address as *const u8, length) })
    }

    fn table(&self, address: u64) -> Result<&[u8], &'static str> {
        let header = self.bytes(address, acpi::ACPI_HEADER_SIZE)?;
        let length = u32::from_le_bytes(header[4..8].try_into().unwrap()) as usize;
        if !(acpi::ACPI_HEADER_SIZE..=acpi::MAX_ACPI_TABLE_SIZE).contains(&length) {
            return Err("ACPI table length invalid");
        }
        let bytes = self.bytes(address, length)?;
        let signature = bytes[..4].try_into().unwrap();
        acpi::validate_sdt(bytes, signature).map_err(|_| "ACPI checksum invalid")?;
        Ok(bytes)
    }
}

struct Access<'a> {
    map: &'a FirmwareMap,
    mcfg: &'a [acpi::McfgAllocation],
    bs: &'a efi::BootServices,
    pm_timer: Option<acpi::PmTimer>,
    tsc_start: u64,
    tsc_hz: u64,
    last_ns: Cell<u64>,
}
impl Access<'_> {
    fn overlaps_ram(&self, start: u64, length: u64) -> bool {
        let Some(end) = start.checked_add(length) else { return true; };
        self.map.descriptors.iter().any(|d| {
            if matches!(d.r#type, efi::RESERVED_MEMORY_TYPE | efi::MEMORY_MAPPED_IO |
                efi::MEMORY_MAPPED_IO_PORT_SPACE) || d.number_of_pages == 0 { return false; }
            let Some(top) = d.number_of_pages.checked_mul(4096)
                .and_then(|n| d.physical_start.checked_add(n)) else { return true; };
            start < top && d.physical_start < end
        })
    }
}
impl FirmwareReads for Access<'_> {
    fn memory(&self, address: usize, width: usize) -> Option<u64> {
        if address == 0 || !matches!(width, 1 | 2 | 4 | 8) { return None; }
        let end = (address as u64).checked_add(width as u64)?;
        if cfg!(feature = "q35-apic-link-test") && width == 2 &&
            matches!(address, 0xfed1f144 | 0xfed1f146) {
            // The dedicated Q35 SSDT reads only D29IR/D28IR. Do not turn
            // AML discovery into a general MMIO reader: prove the chipset,
            // enabled fixed RCBA and non-RAM mapping before each access.
            let host = PciAddress::new(0, 0, 0, 0);
            let lpc = PciAddress::new(0, 0, 31, 0);
            if self.pci(host, 0, 4)? != 0x29c08086 ||
                self.pci(lpc, 0, 4)? != 0x29188086 ||
                self.pci(lpc, 0xf0, 4)? != 0xfed1c001 ||
                self.overlaps_ram(address as u64, 2) {
                return None;
            }
            return Some(unsafe { ptr::read_volatile(address as *const u16) } as u64);
        }
        if width == 4 && self.pm_timer == Some(acpi::PmTimer { memory: true, address: address as u64 }) {
            // Fixed FADT register, not arbitrary device MMIO. Require a
            // dedicated firmware MMIO descriptor before a native access.
            if !self.map.descriptors.iter().any(|d| d.r#type == efi::MEMORY_MAPPED_IO &&
                address as u64 >= d.physical_start && d.number_of_pages.checked_mul(4096)
                    .and_then(|n| d.physical_start.checked_add(n)).is_some_and(|top| end <= top)) {
                return None;
            }
            return Some(unsafe { ptr::read_volatile(address as *const u32) } as u64);
        }
        let allowed = self.map.descriptors.iter().any(|d| {
            matches!(d.r#type, efi::ACPI_MEMORY_NVS | efi::ACPI_RECLAIM_MEMORY)
                && address as u64 >= d.physical_start
                && d.number_of_pages.checked_mul(4096)
                    .and_then(|n| d.physical_start.checked_add(n)).is_some_and(|top| end <= top)
        });
        if !allowed { return None; }
        // ACPI NVS is firmware-owned memory, not arbitrary device MMIO.
        // Byte accesses also support unaligned AML fields.
        let mut bytes = [0u8; 8];
        for (i, byte) in bytes[..width].iter_mut().enumerate() {
            *byte = unsafe { ptr::read_volatile((address + i) as *const u8) };
        }
        Some(u64::from_le_bytes(bytes))
    }

    fn io(&self, port: u16, width: usize) -> Option<u64> {
        if width != 4 || self.pm_timer != Some(acpi::PmTimer { memory: false, address: port as u64 }) {
            return None;
        }
        let value: u32;
        // SAFETY: the validated FADT PM timer is read-only and 32-bit.
        unsafe { core::arch::asm!("in eax, dx", in("dx") port, out("eax") value,
            options(nomem, nostack, preserves_flags)); }
        Some(value as u64)
    }

    fn monotonic_ns(&self) -> Option<u64> {
        if self.tsc_hz == 0 { return None; }
        let ticks = crate::rdtsc().checked_sub(self.tsc_start)?;
        let ns = u64::try_from((ticks as u128) * 1_000_000_000 / self.tsc_hz as u128).ok()?;
        let ns = ns.max(self.last_ns.get());
        self.last_ns.set(ns);
        Some(ns)
    }

    fn delay_us(&self, microseconds: u64) -> bool {
        microseconds <= 100_000 && (self.bs.stall)(microseconds as usize) == efi::Status::SUCCESS
    }

    fn pci(&self, address: PciAddress, offset: u16, width: usize) -> Option<u64> {
        let physical = self.mcfg.iter().find_map(|m| m.register_address(address.segment(),
            address.bus(), address.device(), address.function(), offset, width))?;
        if self.overlaps_ram(physical, width as u64) { return None; }
        // Validated firmware ECAM, naturally aligned; one native read.
        Some(unsafe {
            match width {
                1 => ptr::read_volatile(physical as *const u8) as u64,
                2 => ptr::read_volatile(physical as *const u16) as u64,
                4 => ptr::read_volatile(physical as *const u32) as u64,
                _ => return None,
            }
        })
    }
}

fn root_table<'a>(map: &'a FirmwareMap, config: &[ConfigTable]) -> Result<(&'a [u8], bool), &'static str> {
    let rsdp = config.iter().find(|t| t.guid == ACPI_20_GUID)
        .or_else(|| config.iter().find(|t| t.guid == ACPI_10_GUID)).ok_or("missing ACPI RSDP")?;
    let head = map.bytes(rsdp.table, 20)?;
    let length = if head[15] >= 2 {
        let extended = map.bytes(rsdp.table, 36)?;
        let length = u32::from_le_bytes(extended[20..24].try_into().unwrap()) as usize;
        if !(36..=acpi::MAX_ACPI_TABLE_SIZE).contains(&length) { return Err("invalid RSDP length"); }
        length
    } else { 20 };
    let (address, extended) = acpi::rsdp_root(map.bytes(rsdp.table, length)?)
        .map_err(|_| "invalid RSDP")?;
    Ok((map.table(address)?, extended))
}

fn parse_firmware_mcfg(map: &FirmwareMap, table: &[u8], out: &mut [acpi::McfgAllocation])
    -> Result<usize, &'static str>
{
    let n = acpi::parse_mcfg(table, out).map_err(|_| "invalid MCFG")?;
    for allocation in &out[..n] {
        let (start, end) = allocation.physical_range().ok_or("invalid ECAM range")?;
        if map.descriptors.iter().any(|d| {
            if matches!(d.r#type, efi::RESERVED_MEMORY_TYPE | efi::MEMORY_MAPPED_IO |
                efi::MEMORY_MAPPED_IO_PORT_SPACE) || d.number_of_pages == 0 { return false; }
            let Some(top) = d.number_of_pages.checked_mul(4096)
                .and_then(|n| d.physical_start.checked_add(n)) else { return true; };
            start < top && d.physical_start < end
        }) { return Err("ECAM overlaps firmware RAM"); }
    }
    Ok(n)
}

pub fn collect_mcfg(bs: *mut efi::BootServices, config: &[ConfigTable], out: &mut [acpi::McfgAllocation])
    -> Result<usize, &'static str>
{
    SERVICES.store(bs, Ordering::Relaxed);
    let _scope = PoolScope;
    let map = FirmwareMap::new(unsafe { &*bs })?;
    let (root, extended) = root_table(&map, config)?;
    let count = acpi::root_entry_count(root, extended).map_err(|_| "invalid ACPI root")?;
    if count > 256 { return Err("too many ACPI tables"); }
    let mut mcfg = None;
    for i in 0..count {
        let address = acpi::root_entry(root, extended, i).map_err(|_| "invalid ACPI entry")?;
        let header = map.bytes(address, acpi::ACPI_HEADER_SIZE)?;
        if &header[..4] == b"MCFG" {
            if mcfg.is_some() { return Err("duplicate MCFG"); }
            mcfg = Some(map.table(address)?);
        }
    }
    match mcfg {
        Some(table) => parse_firmware_mcfg(&map, table, out),
        None => Ok(0),
    }
}

struct Catalog<'a> {
    fadt: &'a [u8],
    dsdt: &'a [u8],
    ssdts: Vec<&'a [u8]>,
    mcfg_table: Option<&'a [u8]>,
    extra_tables: Vec<&'a [u8]>,
}

fn catalog<'a>(map: &'a FirmwareMap, config: &[ConfigTable], pci: bool)
    -> Result<Catalog<'a>, &'static str>
{
    let (root, extended) = root_table(map, config)?;
    let entries = acpi::root_entry_count(root, extended).map_err(|_| "invalid ACPI root")?;
    if entries > 256 { return Err("too many ACPI tables"); }
    let mut fadt = None;
    let mut mcfg_table = None;
    let mut ssdts = Vec::new();
    let mut extra_tables = Vec::new();
    for i in 0..entries {
        let address = acpi::root_entry(root, extended, i).map_err(|_| "invalid ACPI root entry")?;
        // Validate only the tables consumed by this interpreter.
        let header = map.bytes(address, acpi::ACPI_HEADER_SIZE)?;
        match &header[..4] {
            b"FACP" => {
                if fadt.is_some() { return Err("duplicate FADT"); }
                fadt = Some(map.table(address)?);
            }
            b"SSDT" => ssdts.push(map.table(address)?),
            _ if !pci => continue,
            b"MCFG" => {
                if mcfg_table.is_some() { return Err("duplicate MCFG"); }
                mcfg_table = Some(map.table(address)?);
                extra_tables.push(mcfg_table.unwrap());
            }
            _ => {
                // Unused optional tables must not prevent PCI discovery.
                if let Ok(table) = map.table(address) { extra_tables.push(table); }
            }
        }
    }
    let fadt = fadt.ok_or("missing FADT")?;
    let dsdt_address = acpi::fadt_dsdt_address(fadt).map_err(|_| "invalid DSDT pointer")?;
    let dsdt = map.table(dsdt_address)?;
    Ok(Catalog { fadt, dsdt, ssdts, mcfg_table, extra_tables })
}

// Fields drop in declaration order: release the bytes before disabling EFI
// allocation. The caller drops the snapshot immediately after building /chosen.
pub struct Snapshot {
    pub bytes: Vec<u8>,
    _scope: PoolScope,
}

pub fn snapshot(bs: *mut efi::BootServices, config: &[ConfigTable]) -> Result<Snapshot, &'static str> {
    SERVICES.store(bs, Ordering::Relaxed);
    let scope = PoolScope;
    let map = FirmwareMap::new(unsafe { &*bs })?;
    let tables = catalog(&map, config, false)?;
    let bytes = aml_resources::snapshot_tables(tables.dsdt, &tables.ssdts)?;
    Ok(Snapshot { bytes, _scope: scope })
}

fn discover(bs: &efi::BootServices, config: &[ConfigTable], out: &mut [acpi::PciRootResource], routes: &mut [acpi::PciIntxRoute], tsc_hz: u64)
    -> Result<(usize, usize, usize), &'static str>
{
    let map = FirmwareMap::new(bs)?;
    let Catalog { fadt, dsdt, ssdts, mcfg_table, extra_tables } = catalog(&map, config, true)?;
    let mut mcfg = vec![acpi::McfgAllocation { base: 0, segment: 0, start_bus: 0, end_bus: 0 }; 256];
    let n = match mcfg_table {
        Some(table) => parse_firmware_mcfg(&map, table, &mut mcfg)?,
        None => 0,
    };
    let access = Access { map: &map, mcfg: &mcfg[..n], bs,
        pm_timer: acpi::fadt_pm_timer(fadt).map_err(|_| "invalid FADT timer")?,
        tsc_start: crate::rdtsc(), tsc_hz, last_ns: Cell::new(0) };
    let (count, route_count, dynamic_count) = aml_resources::evaluate_with_catalog_stats(fadt, dsdt, &ssdts, &extra_tables, out, Some(&access), routes)?;
    // An AML producer aperture must not authorize BARs over actual RAM
    // or ACPI table storage. Gaps and reserved/MMIO regions are allowed.
    for window in &out[..count] {
        if window.kind != 0 { continue; }
        let start = window.minimum + window.translation;
        let end = window.maximum + window.translation;
        for d in &map.descriptors {
            if matches!(d.r#type, efi::RESERVED_MEMORY_TYPE | efi::MEMORY_MAPPED_IO |
                efi::MEMORY_MAPPED_IO_PORT_SPACE) {
                continue;
            }
            if d.number_of_pages == 0 { continue; }
            let top = d.number_of_pages.checked_mul(4096)
                .and_then(|n| d.physical_start.checked_add(n - 1))
                .ok_or("invalid EFI memory descriptor")?;
            if start <= top && d.physical_start <= end {
                return Err("AML MMIO window overlaps firmware RAM");
            }
        }
    }
    Ok((count, route_count, dynamic_count))
}

pub fn collect(bs: *mut efi::BootServices, config: &[ConfigTable], out: &mut [acpi::PciRootResource], routes: &mut [acpi::PciIntxRoute], tsc_hz: u64)
    -> Result<(usize, usize, usize), &'static str>
{
    SERVICES.store(bs, Ordering::Relaxed);
    let _scope = PoolScope;
    // All interpreter allocations and table views die before PoolScope.
    discover(unsafe { &*bs }, config, out, routes, tsc_hz)
}
