// SPDX-License-Identifier: MIT
//! Validate the interrupt-remapping topology against the reserved EFI
//! memory-map snapshot. This runs before ExitBootServices, never touches
//! remapping registers, and hands the kernel only a bounded copied record.
use pearboot_core::{acpi, dmar::Topology, devtree::{ConfigTable, ACPI_20_GUID, ACPI_10_GUID}};
use r_efi::efi;

pub struct FirmwareMap<'a> {
    bytes: &'a [u8],
    stride: usize,
}
impl<'a> FirmwareMap<'a> {
    pub fn new(bytes: &'a [u8], stride: usize) -> Result<Self, &'static str> {
        if stride < core::mem::size_of::<efi::MemoryDescriptor>() || bytes.is_empty() ||
            bytes.len() % stride != 0 { return Err("invalid EFI descriptor map"); }
        Ok(Self { bytes, stride })
    }
    fn descriptors(&self) -> impl Iterator<Item=efi::MemoryDescriptor> + '_ {
        self.bytes.chunks_exact(self.stride).map(|d| unsafe {
            core::ptr::read_unaligned(d.as_ptr().cast())
        })
    }
    fn table_bytes(&self, address: u64, length: usize) -> Result<&[u8], &'static str> {
        let end = address.checked_add(length as u64).ok_or("firmware range overflow")?;
        if address == 0 || length == 0 || !self.descriptors().any(|d| {
            matches!(d.r#type, efi::ACPI_RECLAIM_MEMORY | efi::ACPI_MEMORY_NVS | efi::BOOT_SERVICES_DATA)
                && address >= d.physical_start &&
                d.number_of_pages.checked_mul(4096).and_then(|n| d.physical_start.checked_add(n))
                    .is_some_and(|top| end <= top)
        }) { return Err("ACPI table outside firmware memory"); }
        // EFI identity maps the validated firmware memory until ExitBootServices.
        Ok(unsafe { core::slice::from_raw_parts(address as *const u8, length) })
    }
    fn table(&self, address: u64, signature: &[u8;4]) -> Result<&[u8], &'static str> {
        let header = self.table_bytes(address, acpi::ACPI_HEADER_SIZE)?;
        let length = u32::from_le_bytes(header[4..8].try_into().unwrap()) as usize;
        if !(acpi::ACPI_HEADER_SIZE..=acpi::MAX_ACPI_TABLE_SIZE).contains(&length) {
            return Err("invalid ACPI table length");
        }
        let bytes = self.table_bytes(address, length)?;
        acpi::validate_sdt(bytes, signature).map_err(|_| "invalid ACPI table")?;
        Ok(bytes)
    }
    pub fn collect(&self, config: &[ConfigTable], resources: &[acpi::PciRootResource],
        mcfg: &[acpi::McfgAllocation], out: &mut [u8]) -> Result<usize, &'static str> {
        let rsdp = config.iter().find(|t| t.guid == ACPI_20_GUID)
            .or_else(|| config.iter().find(|t| t.guid == ACPI_10_GUID)).ok_or("missing RSDP")?;
        let header = self.table_bytes(rsdp.table, 20)?;
        let length = if header[15] >= 2 {
            let header = self.table_bytes(rsdp.table, 36)?;
            let length = u32::from_le_bytes(header[20..24].try_into().unwrap()) as usize;
            if !(36..=acpi::MAX_ACPI_TABLE_SIZE).contains(&length) { return Err("bad RSDP length"); }
            length
        } else { 20 };
        let (address, extended) = acpi::rsdp_root(self.table_bytes(rsdp.table, length)?)
            .map_err(|_| "bad RSDP")?;
        let root = self.table(address, if extended { b"XSDT" } else { b"RSDT" })?;
        let count = acpi::root_entry_count(root, extended).map_err(|_| "bad ACPI root")?;
        if count > 256 { return Err("too many ACPI tables"); }
        let mut table = None;
        for i in 0..count {
            let address = acpi::root_entry(root, extended, i).map_err(|_| "bad root entry")?;
            if &self.table_bytes(address, acpi::ACPI_HEADER_SIZE)?[..4] == b"DMAR" {
                if table.is_some() { return Err("duplicate DMAR"); }
                table = Some(self.table(address, b"DMAR")?);
            }
        }
        let topology = Topology::parse(table.ok_or("missing DMAR")?)?;
        for unit in &topology.units {
            let end = unit.registers.checked_add(4096).ok_or("DRHD overflow")?;
            if self.descriptors().any(|d| {
                if d.number_of_pages == 0 ||
                    matches!(d.r#type, efi::RESERVED_MEMORY_TYPE | efi::MEMORY_MAPPED_IO) { return false; }
                let Some(top) = d.number_of_pages.checked_mul(4096)
                    .and_then(|n| d.physical_start.checked_add(n)) else { return true; };
                unit.registers < top && d.physical_start < end
            }) { return Err("DRHD overlaps RAM"); }
            for r in resources.iter().filter(|r| r.kind == 0) {
                let lo = r.minimum.checked_add(r.translation).ok_or("bad aperture")?;
                let hi = r.maximum.checked_add(r.translation).ok_or("bad aperture")?;
                if unit.registers <= hi && lo < end { return Err("DRHD overlaps PCI aperture"); }
            }
        }
        // The PCI provider supplies root-most bridge identity. Reject a
        // subtree whose starting bus is not a validated root bus rather
        // than accidentally assigning its children to an include-all unit.
        for unit in &topology.units {
            for scope in unit.scopes.iter().filter(|s| s.kind == 2) {
                if !resources.iter().any(|r| r.kind == 2 && r.segment == unit.segment &&
                    r.minimum == u64::from(scope.start_bus)) {
                    return Err("subtree does not start on a validated root bus");
                }
            }
        }
        topology.encode_ir_domains(out, |seg,bus,dev,fun,offset| {
            let address = mcfg.iter().find_map(|m| m.register_address(seg,bus,dev,fun,offset,4))?;
            let end = address.checked_add(4)?;
            // The MCFG collector already validated the aperture against RAM.
            // Recheck the final snapshot before touching a config register.
            if self.descriptors().any(|d| {
                if d.number_of_pages == 0 || matches!(d.r#type,
                    efi::RESERVED_MEMORY_TYPE | efi::MEMORY_MAPPED_IO) { return false; }
                let Some(top) = d.number_of_pages.checked_mul(4096)
                    .and_then(|n| d.physical_start.checked_add(n)) else { return true; };
                address < top && d.physical_start < end
            }) { return None; }
            Some(unsafe { core::ptr::read_volatile(address as *const u32) })
        })
    }
}
