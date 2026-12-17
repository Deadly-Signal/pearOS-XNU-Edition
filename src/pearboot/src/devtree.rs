// SPDX-License-Identifier: MIT

//! Writer for the flattened XNU device tree ("device-tree binary") format read
//! by `xnu/pexpert/gen/device_tree.c`.
//!
//! A node is `{ nProperties: u32, nChildren: u32 }` followed by its properties
//! and then its children. A property is a 32-byte NUL-padded name, a `u32`
//! length and the value padded to a 4-byte boundary. Every node carries a
//! synthetic `name` property, including the root (named `/`), because
//! `FindChild()` matches children by their `name` property.

use core::fmt::Write;

use crate::clock::Clocks;
use crate::acpi::{
    encode_mcfg, encode_pci_root_resources, McfgAllocation, PciRootResource,
    MCFG_ALLOCATION_SIZE, PCI_ROOT_RESOURCE_RECORD_SIZE, PciIntxRoute, INTX_ROUTE_RECORD_SIZE, MAX_INTX_ROUTES,
};
use crate::video::Framebuffer;

pub const PROP_NAME_LEN: usize = 32;
/// `kDTMaxEntryNameLength` (63) plus the NUL terminator.
pub const MAX_NODE_NAME_LEN: usize = 64;

/// ACPI 2.0 RSDP GUID (`GRUB_EFI_ACPI_20_TABLE_GUID`).
pub const ACPI_20_GUID: [u8; 16] = [
    0x71, 0xe8, 0x68, 0x88, 0xf1, 0xe4, 0xd3, 0x11, 0xbc, 0x22, 0x00, 0x80, 0xc7, 0x3c, 0x88, 0x81,
];
/// ACPI 1.0 RSDP GUID (`GRUB_EFI_ACPI_TABLE_GUID`).
pub const ACPI_10_GUID: [u8; 16] = [
    0xeb, 0x9d, 0x2d, 0x30, 0x0c, 0xb9, 0xd0, 0x11, 0x9a, 0x16, 0x00, 0x90, 0x27, 0x3f, 0xc1, 0x4d,
];
/// UEFI SMBIOS 2.x configuration-table GUID.
pub const SMBIOS_2_GUID: [u8; 16] = *r_efi::system::SMBIOS_TABLE_GUID.as_bytes();
/// UEFI SMBIOS 3.x configuration-table GUID.
pub const SMBIOS_3_GUID: [u8; 16] = *r_efi::system::SMBIOS3_TABLE_GUID.as_bytes();
/// Do not trust a firmware entry point to make the loader scan an unbounded
/// physical-memory range.
pub const MAX_SMBIOS_TABLE_SIZE: usize = 1024 * 1024;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SmbiosVersion {
    V2,
    V3,
}

impl SmbiosVersion {
    pub const fn guid(self) -> &'static [u8; 16] {
        match self {
            Self::V2 => &SMBIOS_2_GUID,
            Self::V3 => &SMBIOS_3_GUID,
        }
    }
}

/// Return the encoded entry-point length after checking its anchor and that
/// the length is within the format's fixed-size bounds. The caller can first
/// pass the eight-byte prefix before reading the complete firmware structure.
pub fn smbios_entrypoint_length(prefix: &[u8], version: SmbiosVersion) -> Option<usize> {
    match version {
        SmbiosVersion::V2 => {
            if prefix.len() < 6 || &prefix[..4] != b"_SM_" {
                return None;
            }
            let length = prefix[5] as usize;
            (31..=32).contains(&length).then_some(length)
        }
        SmbiosVersion::V3 => {
            if prefix.len() < 7 || &prefix[..5] != b"_SM3_" {
                return None;
            }
            let length = prefix[6] as usize;
            (24..=32).contains(&length).then_some(length)
        }
    }
}

/// Decode and checksum-validate an SMBIOS entry point. Its result is suitable
/// for a bounded read of the physical table described by the firmware.
pub fn smbios_table_location(entrypoint: &[u8], version: SmbiosVersion) -> Option<(u64, usize)> {
    let entrypoint_len = smbios_entrypoint_length(entrypoint, version)?;
    if entrypoint.len() < entrypoint_len || checksum(&entrypoint[..entrypoint_len]) != 0 {
        return None;
    }

    let (address, size) = match version {
        SmbiosVersion::V2 => {
            // The SMBIOS 2.x entry point includes a second checksum over the
            // 15-byte DMI anchor and its table metadata.
            if &entrypoint[16..21] != b"_DMI_" || checksum(&entrypoint[16..31]) != 0 {
                return None;
            }
            let size = u16::from_le_bytes([entrypoint[22], entrypoint[23]]) as usize;
            let address = u32::from_le_bytes(entrypoint[24..28].try_into().ok()?) as u64;
            (address, size)
        }
        SmbiosVersion::V3 => {
            let size = u32::from_le_bytes(entrypoint[12..16].try_into().ok()?) as usize;
            let address = u64::from_le_bytes(entrypoint[16..24].try_into().ok()?);
            (address, size)
        }
    };

    if address == 0 || size == 0 || size > MAX_SMBIOS_TABLE_SIZE {
        return None;
    }
    address.checked_add(size as u64)?;
    Some((address, size))
}

/// Find a usable System UUID in an SMBIOS table, as defined by Type 1.
/// Firmware marks an unavailable UUID as all zeroes or all `0xff` bytes.
pub fn smbios_system_uuid(table: &[u8]) -> Option<[u8; 16]> {
    let mut offset = 0usize;
    while offset.checked_add(4)? <= table.len() {
        let structure_type = table[offset];
        let formatted_len = table[offset + 1] as usize;
        if formatted_len < 4 {
            return None;
        }
        let formatted_end = offset.checked_add(formatted_len)?;
        if formatted_end > table.len() {
            return None;
        }

        if structure_type == 1 && formatted_len >= 24 {
            let mut uuid = [0; 16];
            uuid.copy_from_slice(&table[offset + 8..offset + 24]);
            if uuid.iter().any(|&byte| byte != 0) && uuid.iter().any(|&byte| byte != 0xff) {
                return Some(uuid);
            }
        }
        if structure_type == 127 {
            return None;
        }

        // SMBIOS structures end with a double NUL after their formatted data.
        // Searching is bounded by the validated table length.
        let mut strings_end = formatted_end;
        let mut found_terminator = false;
        while strings_end.checked_add(1)? < table.len() {
            if table[strings_end] == 0 && table[strings_end + 1] == 0 {
                offset = strings_end + 2;
                found_terminator = true;
                break;
            }
            strings_end += 1;
        }
        if !found_terminator {
            return None;
        }
    }
    None
}

fn checksum(bytes: &[u8]) -> u8 {
    bytes.iter().fold(0u8, |sum, byte| sum.wrapping_add(*byte))
}

/// A configuration table copied out of the UEFI system table before
/// `SetVirtualAddressMap` and `ExitBootServices`.
#[derive(Clone, Copy)]
pub struct ConfigTable {
    pub guid: [u8; 16],
    pub table: u64,
}

/// One entry of `/chosen/memory-map`.
///
/// XNU reads these properties as raw bytes, but the two consumers disagree on
/// the layout: `libsa/bootstrap.cpp` casts a `Driver-*` property to
/// `_DeviceTreeBuffer { uint32_t paddr; uint32_t length; }` while the RAM-disk
/// path in `IOKitBSDInit.cpp` indexes it as `uintptr_t[2]` (64-bit on LP64).
/// The entry therefore stores pre-encoded bytes rather than assuming a width.
#[derive(Clone, Copy)]
pub struct MemoryMapEntry {
    /// Property name. At most [`PROP_NAME_LEN`] - 1 bytes, NUL added by the
    /// builder.
    pub name: [u8; PROP_NAME_LEN],
    pub name_len: usize,
    /// Encoded `{ paddr, length }` pair; `value_len` is 8 or 16.
    pub value: [u8; 16],
    pub value_len: usize,
}

impl MemoryMapEntry {
    /// A zeroed entry, so a caller can keep a fixed buffer of them.
    pub const EMPTY: Self = Self {
        name: [0; PROP_NAME_LEN],
        name_len: 0,
        value: [0; 16],
        value_len: 0,
    };

    /// Entry with two 32-bit fields, the layout `libsa/bootstrap.cpp` casts to
    /// `_DeviceTreeBuffer`.
    pub fn new(name: &[u8], paddr: u32, length: u32) -> Self {
        let mut entry = Self::with_name(name);
        entry.value[0..4].copy_from_slice(&paddr.to_le_bytes());
        entry.value[4..8].copy_from_slice(&length.to_le_bytes());
        entry.value_len = 8;
        entry
    }

    /// Entry with two 64-bit fields, the layout the RAM-disk path indexes as
    /// `uintptr_t[2]`.
    pub fn new_wide(name: &[u8], paddr: u64, length: u64) -> Self {
        let mut entry = Self::with_name(name);
        entry.value[0..8].copy_from_slice(&paddr.to_le_bytes());
        entry.value[8..16].copy_from_slice(&length.to_le_bytes());
        entry.value_len = 16;
        entry
    }

    fn with_name(name: &[u8]) -> Self {
        let mut entry = Self::EMPTY;
        let n = name.len().min(PROP_NAME_LEN - 1);
        entry.name[..n].copy_from_slice(&name[..n]);
        entry.name_len = n;
        entry
    }

    pub fn name_str(&self) -> &str {
        core::str::from_utf8(&self.name[..self.name_len]).unwrap_or("")
    }

    pub fn value(&self) -> &[u8] {
        &self.value[..self.value_len]
    }
}

/// Prefix the kernel uses to recognise a booter kext entry
/// (`libsa/bootstrap.cpp`, `BOOTER_KEXT_PREFIX`).
pub const BOOTER_KEXT_PREFIX: &str = "Driver-";

/// `_BooterKextFileInfo` from `libkern/c++/OSKext.cpp`.
///
/// The `/chosen/memory-map` `Driver-*` property points at one of these (not at
/// the kext itself); each field is a physical address/length pair the kernel
/// translates with `ml_static_ptovirt()`. Addresses are 32-bit, so all three
/// blobs must sit below 4 GiB. The executable is optional, which makes a
/// codeless kext (Info.plist only) the cheapest way to prove the path.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct BooterKextFileInfo {
    pub info_dict_paddr: u32,
    pub info_dict_length: u32,
    pub executable_paddr: u32,
    pub executable_length: u32,
    pub bundle_path_paddr: u32,
    pub bundle_path_length: u32,
}

impl BooterKextFileInfo {
    pub const SIZE: usize = 24;

    /// Encode as the little-endian, packed struct the kernel casts the
    /// property bytes to.
    pub fn to_bytes(self) -> [u8; Self::SIZE] {
        let mut out = [0u8; Self::SIZE];
        out[0..4].copy_from_slice(&self.info_dict_paddr.to_le_bytes());
        out[4..8].copy_from_slice(&self.info_dict_length.to_le_bytes());
        out[8..12].copy_from_slice(&self.executable_paddr.to_le_bytes());
        out[12..16].copy_from_slice(&self.executable_length.to_le_bytes());
        out[16..20].copy_from_slice(&self.bundle_path_paddr.to_le_bytes());
        out[20..24].copy_from_slice(&self.bundle_path_length.to_le_bytes());
        out
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Error {
    BufferTooSmall,
    PropNameTooLong,
    NodeNameTooLong,
    EmptyPropName,
}

pub type Result<T> = core::result::Result<T, Error>;

pub struct Builder<'a> {
    buf: &'a mut [u8],
    pos: usize,
}

impl<'a> Builder<'a> {
    pub fn new(buf: &'a mut [u8]) -> Self {
        Self { buf, pos: 0 }
    }

    pub fn len(&self) -> usize {
        self.pos
    }

    pub fn is_empty(&self) -> bool {
        self.pos == 0
    }

    pub fn finish(self) -> &'a [u8] {
        &self.buf[..self.pos]
    }

    fn reserve(&mut self, n: usize) -> Result<&mut [u8]> {
        let end = self.pos.checked_add(n).ok_or(Error::BufferTooSmall)?;
        if end > self.buf.len() {
            return Err(Error::BufferTooSmall);
        }
        let start = self.pos;
        self.pos = end;
        Ok(&mut self.buf[start..end])
    }

    fn write_u32(&mut self, v: u32) -> Result<()> {
        self.reserve(4)?.copy_from_slice(&v.to_le_bytes());
        Ok(())
    }

    /// Open a node with the final property and child counts. The `name`
    /// property is written here and counts toward `n_properties`.
    ///
    /// The value is stored NUL-terminated *including* the terminator in the
    /// property length: XNU's `FindChild()` compares it with `strcmp`, and a
    /// four-byte-aligned name (like `platform`) would otherwise run into the
    /// following property header.
    pub fn begin_node(&mut self, name: &str, n_properties: u32, n_children: u32) -> Result<()> {
        if name.len() >= MAX_NODE_NAME_LEN {
            return Err(Error::NodeNameTooLong);
        }
        self.write_u32(n_properties)?;
        self.write_u32(n_children)?;
        let mut buf = [0u8; MAX_NODE_NAME_LEN];
        buf[..name.len()].copy_from_slice(name.as_bytes());
        self.prop("name", &buf[..name.len() + 1])?;
        Ok(())
    }

    /// Add a property value. The value is zero-padded to a 4-byte boundary.
    pub fn prop(&mut self, name: &str, value: &[u8]) -> Result<()> {
        if name.is_empty() {
            return Err(Error::EmptyPropName);
        }
        if name.len() >= PROP_NAME_LEN {
            return Err(Error::PropNameTooLong);
        }
        let header = self.reserve(PROP_NAME_LEN + 4)?;
        header.fill(0);
        header[..name.len()].copy_from_slice(name.as_bytes());
        header[PROP_NAME_LEN..PROP_NAME_LEN + 4]
            .copy_from_slice(&(value.len() as u32).to_le_bytes());
        if !value.is_empty() {
            self.reserve(value.len())?.copy_from_slice(value);
        }
        let pad = (4 - (value.len() % 4)) % 4;
        if pad != 0 {
            self.reserve(pad)?.fill(0);
        }
        Ok(())
    }

    pub fn prop_u32(&mut self, name: &str, v: u32) -> Result<()> {
        self.prop(name, &v.to_le_bytes())
    }

    pub fn prop_u64(&mut self, name: &str, v: u64) -> Result<()> {
        self.prop(name, &v.to_le_bytes())
    }

    /// Format a GUID the way GRUB does (`XXXXXXXX-XXXX-XXXX-XXXX-XXXXXXXXXXXX`,
    /// uppercase, no `0x`). XNU's ACPI glue looks these up by name.
    pub fn guid_string<'b>(guid: &[u8; 16], out: &'b mut [u8; 37]) -> &'b str {
        struct Hex<'b>(&'b mut [u8], usize);
        impl Write for Hex<'_> {
            fn write_str(&mut self, s: &str) -> core::fmt::Result {
                for b in s.bytes() {
                    if self.1 >= self.0.len() {
                        return Err(core::fmt::Error);
                    }
                    self.0[self.1] = b;
                    self.1 += 1;
                }
                Ok(())
            }
        }

        out.fill(0);
        let mut w = Hex(out, 0);
        // The slice starts at 0 and cannot overflow the 37-byte buffer.
        let _ = write!(
            w,
            "{:08X}-{:04X}-{:04X}-{:02X}{:02X}-{:02X}{:02X}{:02X}{:02X}{:02X}{:02X}",
            u32::from_le_bytes([guid[0], guid[1], guid[2], guid[3]]),
            u16::from_le_bytes([guid[4], guid[5]]),
            u16::from_le_bytes([guid[6], guid[7]]),
            guid[8],
            guid[9],
            guid[10],
            guid[11],
            guid[12],
            guid[13],
            guid[14],
            guid[15],
        );
        let len = out.iter().position(|&b| b == 0).unwrap_or(out.len());
        core::str::from_utf8(&out[..len]).unwrap_or("")
    }

    pub fn table_alias(guid: &[u8; 16]) -> Option<&'static str> {
        if guid == &ACPI_20_GUID {
            Some("ACPI_20")
        } else if guid == &ACPI_10_GUID {
            Some("ACPI")
        } else {
            None
        }
    }
}

/// Build the minimal tree XNU needs before its first console byte:
///
/// ```text
/// /
///   model = "ACPI"
///   compatible = "ACPI"
///   chosen/random-seed
///   chosen/memory-map/<name> = { paddr, length } per memory-map entry
///   chosen/pearOS,framebuffer = { base, size, width, height, stride, format }
///   chosen/pearOS,pci-mcfg = one or more 16-byte ACPI MCFG allocations
///   chosen/pearOS,pci-root-resources = validated PCI root-bridge windows
///   efi/firmware-vendor, firmware-abi = "EFI64", firmware-revision
///   efi/platform/FSBFrequency, BusFrequency, TSCFrequency, InitialTSC
/// ```
///
/// A zero field in `clocks` means pearBoot could not provide it, and the
/// property is omitted so XNU keeps its own fallback. `FSBFrequency` is always
/// written to keep the documented layout stable.
///
/// `memory_map` entries become the `/chosen/memory-map` node the kernel reads
/// for the booter RAM disk and for `Driver-*` booter kexts. The node is only
/// created when there is at least one entry.
pub fn build(
    out: &mut [u8],
    firmware_vendor: &[u8],
    firmware_revision: u32,
    clocks: Clocks,
    memory_map: &[MemoryMapEntry],
    config_tables: &[ConfigTable],
    runtime_services: u64,
    framebuffer: Option<Framebuffer>,
    mcfg: &[McfgAllocation],
    pci_resources: &[PciRootResource],
) -> Result<usize> {
    build_with_routes(out, firmware_vendor, firmware_revision, clocks, memory_map,
        config_tables, runtime_services, framebuffer, mcfg, pci_resources, &[], &[])
}

pub fn build_with_routes(
    out: &mut [u8],
    firmware_vendor: &[u8],
    firmware_revision: u32,
    clocks: Clocks,
    memory_map: &[MemoryMapEntry],
    config_tables: &[ConfigTable],
    runtime_services: u64,
    framebuffer: Option<Framebuffer>,
    mcfg: &[McfgAllocation],
    pci_resources: &[PciRootResource],
    routes: &[PciIntxRoute],
    aml_tables: &[u8],
) -> Result<usize> {
    build_with_platform(out, firmware_vendor, firmware_revision, clocks, memory_map,
        config_tables, runtime_services, framebuffer, mcfg, pci_resources, routes, aml_tables, &[])
}

pub fn build_with_platform(
    out: &mut [u8],
    firmware_vendor: &[u8],
    firmware_revision: u32,
    clocks: Clocks,
    memory_map: &[MemoryMapEntry],
    config_tables: &[ConfigTable],
    runtime_services: u64,
    framebuffer: Option<Framebuffer>,
    mcfg: &[McfgAllocation],
    pci_resources: &[PciRootResource],
    routes: &[PciIntxRoute],
    aml_tables: &[u8],
    vtd: &[u8],
) -> Result<usize> {
    build_with_platform_id(
        out,
        firmware_vendor,
        firmware_revision,
        clocks,
        memory_map,
        config_tables,
        runtime_services,
        framebuffer,
        mcfg,
        pci_resources,
        routes,
        aml_tables,
        vtd,
        None,
    )
}

/// Build the XNU device tree, optionally publishing the firmware's 16-byte
/// platform identity under `/efi/platform/system-id`.
pub fn build_with_platform_id(
    out: &mut [u8],
    firmware_vendor: &[u8],
    firmware_revision: u32,
    clocks: Clocks,
    memory_map: &[MemoryMapEntry],
    config_tables: &[ConfigTable],
    runtime_services: u64,
    framebuffer: Option<Framebuffer>,
    mcfg: &[McfgAllocation],
    pci_resources: &[PciRootResource],
    routes: &[PciIntxRoute],
    aml_tables: &[u8],
    vtd: &[u8],
    system_id: Option<&[u8; 16]>,
) -> Result<usize> {
    let mut b = Builder::new(out);

    // Root: name + model + compatible = 3 properties; children chosen + efi.
    b.begin_node("/", 3, 2)?;
    b.prop("model", b"ACPI\0")?;
    b.prop("compatible", b"ACPI\0")?;

    // /chosen { random-seed = 64 bytes } — used only for early ASLR.
    b.begin_node(
        "chosen",
        2 + u32::from(framebuffer.is_some())
            + u32::from(!mcfg.is_empty())
            + u32::from(!pci_resources.is_empty()) + 2 * u32::from(!routes.is_empty())
            + u32::from(!aml_tables.is_empty()) + u32::from(!vtd.is_empty()),
        u32::from(!memory_map.is_empty()),
    )?;
    b.prop("random-seed", &[0x5a; 64])?;
    if !aml_tables.is_empty() {
        b.prop("pearOS,aml-tables", aml_tables)?;
    }
    if !vtd.is_empty() {
        b.prop("pearOS,vtd-ir", vtd)?;
    }
    if let Some(framebuffer) = framebuffer {
        b.prop("pearOS,framebuffer", &framebuffer.to_device_tree_bytes())?;
    }
    if !mcfg.is_empty() {
        let mut encoded = [0u8; MCFG_ALLOCATION_SIZE * 256];
        let size = encode_mcfg(mcfg, &mut encoded)
            .map_err(|_| Error::BufferTooSmall)?;
        b.prop("pearOS,pci-mcfg", &encoded[..size])?;
    }
    if !pci_resources.is_empty() {
        let mut encoded = [0u8; PCI_ROOT_RESOURCE_RECORD_SIZE * 64];
        let size = encode_pci_root_resources(pci_resources, &mut encoded)
            .map_err(|_| Error::BufferTooSmall)?;
        b.prop("pearOS,pci-root-resources", &encoded[..size])?;
    }

    if !routes.is_empty() {
        if routes.len() > MAX_INTX_ROUTES { return Err(Error::BufferTooSmall); }
        let mut encoded = [0u8; INTX_ROUTE_RECORD_SIZE * MAX_INTX_ROUTES];
        for (i, route) in routes.iter().enumerate() {
            encoded[i*INTX_ROUTE_RECORD_SIZE..(i+1)*INTX_ROUTE_RECORD_SIZE].copy_from_slice(&route.encode());
        }
        b.prop("pearOS,pci-intx-routes", &encoded[..routes.len()*INTX_ROUTE_RECORD_SIZE])?;
        // The two arrays are parallel; route order is stable and checked
        // by the scanner before any source identity is exposed.
        let mut sources = [0u8; crate::acpi::INTX_SOURCE_RECORD_SIZE * MAX_INTX_ROUTES];
        for (i, route) in routes.iter().enumerate() {
            let size = crate::acpi::INTX_SOURCE_RECORD_SIZE;
            sources[i*size..(i+1)*size].copy_from_slice(&route.source.encode());
        }
        b.prop("pearOS,pci-intx-source", &sources[..routes.len()*crate::acpi::INTX_SOURCE_RECORD_SIZE])?;
    }
    if !memory_map.is_empty() {
        // /chosen/memory-map/{DeviceTree,RAMDisk,Driver-*}
        // The count includes the synthetic `name` property.
        b.begin_node("memory-map", 1 + memory_map.len() as u32, 0)?;
        for entry in memory_map {
            b.prop(entry.name_str(), entry.value())?;
        }
    }

    // /efi { firmware-vendor, firmware-abi, firmware-revision, platform,
    //        configuration-table, runtime-services }
    b.begin_node("efi", 4, 3)?;
    b.prop("firmware-vendor", firmware_vendor)?;
    b.prop("firmware-abi", b"EFI64\0")?;
    b.prop_u32("firmware-revision", firmware_revision)?;

    // Measured clocks go next to FSBFrequency so tsc_init() can prefer them
    // over CPUID/MSR guesses that virtual firmware does not provide.
    let measured = u32::from(clocks.bus_hz != 0)
        + u32::from(clocks.tsc_hz != 0)
        + u32::from(clocks.initial_tsc != 0);
    b.begin_node("platform", 2 + measured + u32::from(system_id.is_some()), 0)?;
    b.prop_u64("FSBFrequency", clocks.fsb_hz)?;
    if clocks.bus_hz != 0 {
        b.prop_u64("BusFrequency", clocks.bus_hz)?;
    }
    if clocks.tsc_hz != 0 {
        b.prop_u64("TSCFrequency", clocks.tsc_hz)?;
    }
    if clocks.initial_tsc != 0 {
        b.prop_u64("InitialTSC", clocks.initial_tsc)?;
    }
    if let Some(system_id) = system_id {
        b.prop("system-id", system_id)?;
    }

    // configuration-table: each child is <GUID> { guid, table, alias? }.
    b.begin_node("configuration-table", 1, config_tables.len() as u32)?;
    for table in config_tables {
        let mut guid_name = [0u8; 37];
        let name = Builder::guid_string(&table.guid, &mut guid_name);
        let props = 2 + u32::from(Builder::table_alias(&table.guid).is_some());
        b.begin_node(name, 1 + props, 0)?;
        b.prop("guid", &table.guid)?;
        b.prop_u64("table", table.table)?;
        if let Some(alias) = Builder::table_alias(&table.guid) {
            let mut value = [0u8; 16];
            value[..alias.len()].copy_from_slice(alias.as_bytes());
            b.prop("alias", &value[..alias.len() + 1])?;
        }
    }

    b.begin_node("runtime-services", 2, 0)?;
    b.prop_u64("table", runtime_services)?;

    Ok(b.len())
}
