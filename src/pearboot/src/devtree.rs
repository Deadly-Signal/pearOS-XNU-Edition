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

/// A configuration table copied out of the UEFI system table before
/// `SetVirtualAddressMap` and `ExitBootServices`.
#[derive(Clone, Copy)]
pub struct ConfigTable {
    pub guid: [u8; 16],
    pub table: u64,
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
///   efi/firmware-vendor, firmware-abi = "EFI64", firmware-revision
///   efi/platform/FSBFrequency, BusFrequency, TSCFrequency, InitialTSC
/// ```
///
/// A zero field in `clocks` means pearBoot could not provide it, and the
/// property is omitted so XNU keeps its own fallback. `FSBFrequency` is always
/// written to keep the documented layout stable.
pub fn build(
    out: &mut [u8],
    firmware_vendor: &[u8],
    firmware_revision: u32,
    clocks: Clocks,
    config_tables: &[ConfigTable],
    runtime_services: u64,
) -> Result<usize> {
    let mut b = Builder::new(out);

    // Root: name + model + compatible = 3 properties; children chosen + efi = 2.
    b.begin_node("/", 3, 2)?;
    b.prop("model", b"ACPI\0")?;
    b.prop("compatible", b"ACPI\0")?;

    // /chosen { random-seed = 64 bytes } — used only for early ASLR.
    b.begin_node("chosen", 2, 0)?;
    b.prop("random-seed", &[0x5a; 64])?;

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
    b.begin_node("platform", 2 + measured, 0)?;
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
