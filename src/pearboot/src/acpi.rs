// SPDX-License-Identifier: MIT

//! Small, bounded ACPI table readers used for early PCI ECAM handoff.

pub const ACPI_HEADER_SIZE: usize = 36;
pub const MCFG_HEADER_SIZE: usize = 44;
pub const MCFG_ALLOCATION_SIZE: usize = 16;
pub const MAX_ACPI_TABLE_SIZE: usize = 1024 * 1024;
pub const ACPI_QWORD_ADDRESS_DESCRIPTOR_SIZE: usize = 46;
pub const MAX_PCI_ROOT_RESOURCES: usize = 64;
pub const PCI_ROOT_RESOURCE_RECORD_SIZE: usize = 48;
pub const MAX_INTX_ROUTES: usize = 256;
pub const INTX_ROUTE_RECORD_SIZE: usize = 12;

/// Firmware routing metadata, not an enabled interrupt. Pin is PCI 1..4;
/// function 0xff denotes all functions. Flags encode level/low/shareable.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PciIntxRoute {
    pub segment: u16,
    pub bus: u8,
    pub device: u8,
    pub function: u8,
    pub pin: u8,
    pub flags: u8,
    pub gsi: u32,
}

impl PciIntxRoute {
    pub const EMPTY: Self = Self { segment: 0, bus: 0, device: 0,
        function: 0, pin: 0, flags: 0, gsi: 0 };

    pub fn encode(&self) -> [u8; INTX_ROUTE_RECORD_SIZE] {
        let mut bytes = [0; INTX_ROUTE_RECORD_SIZE];
        bytes[..2].copy_from_slice(&self.segment.to_le_bytes());
        bytes[2..7].copy_from_slice(&[self.bus, self.device, self.function, self.pin, self.flags]);
        bytes[8..12].copy_from_slice(&self.gsi.to_le_bytes());
        bytes
    }
}

/// Decode the IRQ resource at SourceIndex in an interrupt link's _CRS.
/// Reject multi-IRQ selections and unknown electrical semantics.
pub fn link_irq(data: &[u8], index: usize) -> Option<(u32, u8)> {
    let mut pos = 0;
    let mut ordinal = 0;
    let mut selected = None;
    while pos < data.len() {
        let tag = data[pos];
        let (header, len) = if tag & 0x80 != 0 {
            let size = data.get(pos+1..pos+3)?;
            (3, u16::from_le_bytes([size[0], size[1]]) as usize)
        } else { (1, (tag & 7) as usize) };
        let end = pos.checked_add(header + len)?;
        let item = data.get(pos+header..end)?;
        if tag == 0x79 {
            return if len == 1 && end == data.len() &&
                (item[0] == 0 || data.iter().fold(0u8, |a, b| a.wrapping_add(*b)) == 0) {
                selected
            } else { None };
        }
        if ordinal == index {
            selected = match tag {
                0x23 if len == 3 => {
                    let mask = u16::from_le_bytes([item[0], item[1]]);
                    let f = item[2];
                    if mask.count_ones() != 1 { return None; }
                    Some((mask.trailing_zeros(), u8::from(f & 1 == 0) |
                        (u8::from(f & 8 != 0) << 1) | (u8::from(f & 16 != 0) << 2)))
                }
                0x89 if len >= 6 && item[1] == 1 && item[0] & 1 != 0 => {
                    let f = item[0];
                    Some((u32::from_le_bytes(item[2..6].try_into().ok()?),
                        u8::from(f & 2 == 0) | (u8::from(f & 4 != 0) << 1) |
                        (u8::from(f & 8 != 0) << 2)))
                }
                _ => return None,
            };
        }
        ordinal += 1;
        pos = end;
    }
    None
}

/// Address-space window reported by a PCI root bridge resource template.
///
/// `minimum`/`maximum` are in PCI bus address space. `translation` converts a
/// PCI bus address to the corresponding host physical address. Keep these
/// separate: they are not interchangeable on non-identity-mapped systems.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PciRootResource {
    pub segment: u16,
    pub root_start_bus: u8,
    pub root_end_bus: u8,
    pub kind: u8,
    pub general_flags: u8,
    pub type_flags: u8,
    pub granularity: u64,
    pub minimum: u64,
    pub maximum: u64,
    pub translation: u64,
    pub length: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct McfgAllocation {
    pub base: u64,
    pub segment: u16,
    pub start_bus: u8,
    pub end_bus: u8,
}

impl McfgAllocation {
    pub fn physical_range(&self) -> Option<(u64, u64)> {
        if self.start_bus > self.end_bus { return None; }
        Some((self.base.checked_add((self.start_bus as u64) << 20)?,
            self.base.checked_add(((self.end_bus as u64) + 1) << 20)?))
    }

    /// ACPI MCFG base is bus-zero relative. Return the physical register
    /// address only for accesses inside this allocation and function.
    pub fn register_address(&self, segment: u16, bus: u8, device: u8, function: u8,
        offset: u16, width: usize) -> Option<u64> {
        if self.segment != segment || bus < self.start_bus || bus > self.end_bus
            || device > 31 || function > 7 || !matches!(width, 1 | 2 | 4)
            || (offset as usize) % width != 0 || offset as usize + width > 4096 {
            return None;
        }
        self.base.checked_add(((bus as u64) << 20) | ((device as u64) << 15)
            | ((function as u64) << 12) | offset as u64)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Error {
    InvalidSignature,
    InvalidLength,
    InvalidChecksum,
    InvalidAllocation,
    OutputTooSmall,
    InvalidResourceTemplate,
    ResourceRangeOverflow,
}

/// Return an XSDT physical address from a validated ACPI 2.0+ RSDP.
pub fn rsdp_xsdt_address(rsdp: &[u8]) -> Result<u64, Error> {
    if rsdp.len() < 36 || &rsdp[..8] != b"RSD PTR " {
        return Err(Error::InvalidSignature);
    }
    if rsdp[15] < 2 {
        return Err(Error::InvalidLength);
    }
    let length = u32::from_le_bytes(rsdp[20..24].try_into().unwrap()) as usize;
    if !(36..=rsdp.len()).contains(&length) || length > MAX_ACPI_TABLE_SIZE {
        return Err(Error::InvalidLength);
    }
    if checksum(&rsdp[..20]) != 0 || checksum(&rsdp[..length]) != 0 {
        return Err(Error::InvalidChecksum);
    }
    let address = u64::from_le_bytes(rsdp[24..32].try_into().unwrap());
    if address == 0 {
        return Err(Error::InvalidLength);
    }
    Ok(address)
}

/// Resolve the legacy root when ACPI 1.0 is advertised, or when a valid
/// extended RSDP has no XSDT. A bad extended checksum is not a fallback.
pub fn rsdp_root(rsdp: &[u8]) -> Result<(u64, bool), Error> {
    if rsdp.len() < 20 || &rsdp[..8] != b"RSD PTR " {
        return Err(Error::InvalidSignature);
    }
    if checksum(&rsdp[..20]) != 0 { return Err(Error::InvalidChecksum); }
    if rsdp[15] >= 2 {
        if rsdp.len() < 36 { return Err(Error::InvalidLength); }
        let len = u32::from_le_bytes(rsdp[20..24].try_into().unwrap()) as usize;
        if !(36..=rsdp.len()).contains(&len) || len > MAX_ACPI_TABLE_SIZE {
            return Err(Error::InvalidLength);
        }
        if checksum(&rsdp[..len]) != 0 { return Err(Error::InvalidChecksum); }
        let xsdt = u64::from_le_bytes(rsdp[24..32].try_into().unwrap());
        if xsdt != 0 { return Ok((xsdt, true)); }
    }
    let rsdt = u32::from_le_bytes(rsdp[16..20].try_into().unwrap()) as u64;
    if rsdt == 0 { return Err(Error::InvalidLength); }
    Ok((rsdt, false))
}

/// Validate either root-table format and provide an entry count.
pub fn root_entry_count(table: &[u8], extended: bool) -> Result<usize, Error> {
    let width = if extended { 8 } else { 4 };
    let len = validate_sdt(table, if extended { b"XSDT" } else { b"RSDT" })?;
    let payload = len - ACPI_HEADER_SIZE;
    if payload % width != 0 { return Err(Error::InvalidLength); }
    Ok(payload / width)
}

pub fn root_entry(table: &[u8], extended: bool, index: usize) -> Result<u64, Error> {
    if index >= root_entry_count(table, extended)? { return Err(Error::InvalidLength); }
    let width = if extended { 8 } else { 4 };
    let offset = ACPI_HEADER_SIZE + index * width;
    let mut address = [0; 8];
    address[..width].copy_from_slice(&table[offset..offset + width]);
    let address = u64::from_le_bytes(address);
    if address == 0 { return Err(Error::InvalidLength); }
    Ok(address)
}

/// Validate a standard ACPI SDT and return its declared length.
pub fn validate_sdt(table: &[u8], signature: &[u8; 4]) -> Result<usize, Error> {
    if table.len() < ACPI_HEADER_SIZE || &table[..4] != signature {
        return Err(Error::InvalidSignature);
    }
    let length = u32::from_le_bytes(table[4..8].try_into().unwrap()) as usize;
    if !(ACPI_HEADER_SIZE..=table.len()).contains(&length)
        || length > MAX_ACPI_TABLE_SIZE
    {
        return Err(Error::InvalidLength);
    }
    if checksum(&table[..length]) != 0 {
        return Err(Error::InvalidChecksum);
    }
    Ok(length)
}

/// Return the DSDT address from a validated FADT. Prefer X_DSDT when
/// its field is present and nonzero; older firmware uses the 32-bit field.
/// Read-only, naturally aligned FADT PM timer. No arbitrary SystemIO
/// access is inferred from an AML OpRegion declaration.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PmTimer {
    pub memory: bool,
    pub address: u64,
}

pub fn fadt_pm_timer(fadt: &[u8]) -> Result<Option<PmTimer>, Error> {
    let length = validate_sdt(fadt, b"FACP")?;
    let data = &fadt[..length];
    if length < 116 || data[91] != 4 ||
        u32::from_le_bytes(data[112..116].try_into().unwrap()) & (1 << 20) != 0 {
        return Ok(None);
    }
    if length >= 220 && data[8] >= 2 {
        let gas = &data[208..220];
        let address = u64::from_le_bytes(gas[4..12].try_into().unwrap());
        if address != 0 {
            return Ok(if matches!(gas[0], 0 | 1) && gas[1] == 32 &&
                gas[2] == 0 && matches!(gas[3], 0 | 3) && address % 4 == 0 &&
                address.checked_add(4).is_some() && (gas[0] == 0 || address <= 0xfffc) {
                Some(PmTimer { memory: gas[0] == 0, address })
            } else { None });
        }
    }
    let address = u32::from_le_bytes(data[76..80].try_into().unwrap()) as u64;
    Ok((address != 0 && address <= 0xfffc && address % 4 == 0)
        .then_some(PmTimer { memory: false, address }))
}

pub fn fadt_dsdt_address(fadt: &[u8]) -> Result<u64, Error> {
    let length = validate_sdt(fadt, b"FACP")?;
    if length < 116 {
        return Err(Error::InvalidLength);
    }
    let legacy = u32::from_le_bytes(fadt[40..44].try_into().unwrap()) as u64;
    let extended = if fadt[8] >= 2 && length >= 148 {
        u64::from_le_bytes(fadt[140..148].try_into().unwrap())
    } else {
        0
    };
    let address = if extended != 0 { extended } else { legacy };
    if address == 0 {
        return Err(Error::InvalidLength);
    }
    Ok(address)
}

/// Return the XSDT entry count after validating its header and checksum.
pub fn xsdt_entry_count(xsdt: &[u8]) -> Result<usize, Error> {
    let length = validate_sdt(xsdt, b"XSDT")?;
    let payload = length - ACPI_HEADER_SIZE;
    if !payload.is_multiple_of(8) {
        return Err(Error::InvalidLength);
    }
    Ok(payload / 8)
}

pub fn xsdt_entry(xsdt: &[u8], index: usize) -> Result<u64, Error> {
    let count = xsdt_entry_count(xsdt)?;
    if index >= count {
        return Err(Error::InvalidLength);
    }
    let offset = ACPI_HEADER_SIZE + index * 8;
    Ok(u64::from_le_bytes(
        xsdt[offset..offset + 8].try_into().unwrap(),
    ))
}

/// Parse MCFG allocation records; reject malformed or overlapping bus ranges.
pub fn parse_mcfg(table: &[u8], out: &mut [McfgAllocation]) -> Result<usize, Error> {
    let length = validate_sdt(table, b"MCFG")?;
    if length < MCFG_HEADER_SIZE || !(length - MCFG_HEADER_SIZE).is_multiple_of(MCFG_ALLOCATION_SIZE)
    {
        return Err(Error::InvalidLength);
    }
    let count = (length - MCFG_HEADER_SIZE) / MCFG_ALLOCATION_SIZE;
    if count > out.len() {
        return Err(Error::OutputTooSmall);
    }

    for (index, slot) in out.iter_mut().take(count).enumerate() {
        let offset = MCFG_HEADER_SIZE + index * MCFG_ALLOCATION_SIZE;
        let record = &table[offset..offset + MCFG_ALLOCATION_SIZE];
        let base = u64::from_le_bytes(record[0..8].try_into().unwrap());
        let segment = u16::from_le_bytes(record[8..10].try_into().unwrap());
        let start_bus = record[10];
        let end_bus = record[11];
        let reserved = u32::from_le_bytes(record[12..16].try_into().unwrap());
        if start_bus > end_bus {
            return Err(Error::InvalidAllocation);
        }
        // MCFG base corresponds to bus zero, even for nonzero start_bus.
        let bytes = ((end_bus as u64) + 1)
            .checked_mul(1024 * 1024)
            .ok_or(Error::InvalidAllocation)?;
        if base == 0
            || base & ((1024 * 1024) - 1) != 0
            || start_bus > end_bus
            || base.checked_add(bytes).is_none()
            || reserved != 0
        {
            return Err(Error::InvalidAllocation);
        }
        *slot = McfgAllocation {
            base,
            segment,
            start_bus,
            end_bus,
        };
    }

    for i in 0..count {
        for j in 0..i {
            let a = out[i];
            let b = out[j];
            let (a_start, a_end) = a.physical_range().ok_or(Error::InvalidAllocation)?;
            let (b_start, b_end) = b.physical_range().ok_or(Error::InvalidAllocation)?;
            if (a.segment == b.segment && a.start_bus <= b.end_bus
                && b.start_bus <= a.end_bus) || (a_start < b_end && b_start < a_end)
            {
                return Err(Error::InvalidAllocation);
            }
        }
    }
    Ok(count)
}

/// Encoded MCFG allocations for the pearOS device-tree handoff.
pub fn encode_mcfg(allocations: &[McfgAllocation], out: &mut [u8]) -> Result<usize, Error> {
    let bytes = allocations
        .len()
        .checked_mul(MCFG_ALLOCATION_SIZE)
        .ok_or(Error::OutputTooSmall)?;
    if bytes > out.len() {
        return Err(Error::OutputTooSmall);
    }
    for (allocation, record) in allocations
        .iter()
        .zip(out.chunks_exact_mut(MCFG_ALLOCATION_SIZE))
    {
        record.fill(0);
        record[..8].copy_from_slice(&allocation.base.to_le_bytes());
        record[8..10].copy_from_slice(&allocation.segment.to_le_bytes());
        record[10] = allocation.start_bus;
        record[11] = allocation.end_bus;
    }
    Ok(bytes)
}

/// Parse Word, DWord and QWord Address Space descriptors from PCI root
/// resource templates. UEFI Configuration() supplies the QWord form.
///
/// Unknown descriptors are rejected rather than skipped: silently accepting
/// a partial root-bridge resource map could make a later BAR claim unsafe.
pub fn parse_pci_root_resources(
    template: &[u8],
    out: &mut [PciRootResource],
) -> Result<usize, Error> {
    parse_root_resources(template, out, false)
}

/// AML root bridges publish producer windows plus fixed consumer resources
/// (e.g. QEMU's config ports). Never authorize BARs from consumer resources.
pub fn parse_aml_root_resources(
    template: &[u8], out: &mut [PciRootResource],
) -> Result<usize, Error> {
    parse_root_resources(template, out, true)
}

fn parse_root_resources(
    template: &[u8], out: &mut [PciRootResource], aml: bool,
) -> Result<usize, Error> {
    let mut offset = 0usize;
    let mut count = 0usize;
    let mut saw_end_tag = false;

    while offset < template.len() {
        let tag = template[offset];
        if tag & 0x80 != 0 {
            if template.len() - offset < 3 {
                return Err(Error::InvalidResourceTemplate);
            }
            let payload_len =
                u16::from_le_bytes([template[offset + 1], template[offset + 2]]) as usize;
            let descriptor_len = payload_len
                .checked_add(3)
                .ok_or(Error::InvalidResourceTemplate)?;
            let end = offset
                .checked_add(descriptor_len)
                .filter(|end| *end <= template.len())
                .ok_or(Error::InvalidResourceTemplate)?;

            // ACPI AML resource templates may use Word, DWord or QWord
            // address-space descriptors, unlike UEFI Configuration().
            let width = match tag {
                0x88 => 2,
                0x87 => 4,
                0x8A => 8,
                _ => return Err(Error::InvalidResourceTemplate),
            };
            {
                // Reject optional resource-source references until their
                // producer/consumer semantics can be resolved.
                if payload_len != 3 + 5 * width {
                    return Err(Error::InvalidResourceTemplate);
                }
                let bytes = &template[offset + 3..end];
                // Bit 0 distinguishes consumer from producer. Positive,
                // fixed decoding is required for a usable PCI aperture.
                if aml && bytes[1] & 1 != 0 {
                    offset = end;
                    continue;
                }
                if aml && bytes[1] & 0x0e != 0x0c {
                    return Err(Error::InvalidResourceTemplate);
                }
                if count == out.len() {
                    return Err(Error::OutputTooSmall);
                }
                let field = |index: usize| {
                    let start = 3 + index * width;
                    let mut value = [0u8; 8];
                    value[..width].copy_from_slice(&bytes[start..start + width]);
                    u64::from_le_bytes(value)
                };
                let resource = PciRootResource {
                    segment: 0,
                    root_start_bus: 0,
                    root_end_bus: 255,
                    kind: bytes[0],
                    general_flags: bytes[1],
                    type_flags: bytes[2],
                    granularity: field(0),
                    minimum: field(1),
                    maximum: field(2),
                    translation: field(3),
                    length: field(4),
                };
                if !(0..=2).contains(&resource.kind)
                    || resource.minimum > resource.maximum
                    || resource.length == 0
                    || (aml && resource.maximum - resource.minimum != resource.length - 1)
                    || (aml && resource.kind == 2 &&
                        (resource.maximum > 255 || resource.translation != 0))
                    || (aml && resource.kind == 1 &&
                        resource.maximum.checked_add(resource.translation)
                            .is_none_or(|end| end > u16::MAX as u64))
                    || resource
                        .minimum
                        .checked_add(resource.length - 1)
                        .filter(|end| *end <= resource.maximum)
                        .is_none()
                {
                    return Err(Error::InvalidResourceTemplate);
                }
                if resource.minimum.checked_add(resource.translation).is_none()
                    || resource.maximum.checked_add(resource.translation).is_none()
                {
                    return Err(Error::ResourceRangeOverflow);
                }
                out[count] = resource;
                count += 1;
            }
            offset = end;
        } else {
            let small_type = (tag >> 3) & 0x0F;
            let payload_len = (tag & 0x07) as usize;
            let end = offset
                .checked_add(1 + payload_len)
                .filter(|end| *end <= template.len())
                .ok_or(Error::InvalidResourceTemplate)?;
            if small_type == 0x0F {
                if payload_len != 1 || end != template.len() {
                    return Err(Error::InvalidResourceTemplate);
                }
                // UEFI Configuration() returns a resource list with checksum
                // byte zero; ACPI templates may instead carry a real checksum.
                let checksum_byte = template[offset + 1];
                if checksum_byte != 0 && checksum(template) != 0 {
                    return Err(Error::InvalidResourceTemplate);
                }
                saw_end_tag = true;
                offset = end;
                break;
            }
            // Small IO / FixedIO descriptors describe consumed ports, not
            // bridge windows. Validate their sizes, then exclude them.
            if aml && ((small_type == 8 && payload_len == 7)
                || (small_type == 9 && payload_len == 3)) {
                offset = end;
                continue;
            }
            return Err(Error::InvalidResourceTemplate);
        }
    }
    if !saw_end_tag || offset != template.len() {
        return Err(Error::InvalidResourceTemplate);
    }
    Ok(count)
}

/// Associate all descriptors from one root with its bus-number aperture.
pub fn assign_root(resources: &mut [PciRootResource], segment: u16, bbn: Option<u8>)
    -> Result<(), Error> {
    let mut buses = resources.iter().filter(|r| r.kind == 2);
    let bus = buses.next().ok_or(Error::InvalidResourceTemplate)?;
    if buses.next().is_some() || bus.maximum > 255 || bus.translation != 0
        || bus.minimum > bus.maximum || bus.length != bus.maximum - bus.minimum + 1
        || bbn.is_some_and(|b| b as u64 != bus.minimum) {
        return Err(Error::InvalidResourceTemplate);
    }
    let (start, end) = (bus.minimum as u8, bus.maximum as u8);
    for r in resources {
        r.segment = segment;
        r.root_start_bus = start;
        r.root_end_bus = end;
    }
    Ok(())
}

/// Distinct root apertures must not share bus numbers within a segment;
/// translated MMIO and I/O windows must not alias across any roots.
pub fn validate_root_topology(resources: &[PciRootResource]) -> Result<(), Error> {
    for (i, a) in resources.iter().enumerate() {
        for b in &resources[..i] {
            if a.kind != b.kind { continue; }
            let same_root = a.segment == b.segment &&
                a.root_start_bus == b.root_start_bus && a.root_end_bus == b.root_end_bus;
            if a.kind == 2 {
                if a.segment == b.segment && a.minimum <= b.maximum && b.minimum <= a.maximum {
                    return Err(Error::InvalidResourceTemplate);
                }
                continue;
            }
            if same_root && a.minimum <= b.maximum && b.minimum <= a.maximum {
                return Err(Error::InvalidResourceTemplate);
            }
            let a_start = a.minimum.checked_add(a.translation).ok_or(Error::ResourceRangeOverflow)?;
            let a_end = a.maximum.checked_add(a.translation).ok_or(Error::ResourceRangeOverflow)?;
            let b_start = b.minimum.checked_add(b.translation).ok_or(Error::ResourceRangeOverflow)?;
            let b_end = b.maximum.checked_add(b.translation).ok_or(Error::ResourceRangeOverflow)?;
            if a_start <= b_end && b_start <= a_end {
                return Err(Error::InvalidResourceTemplate);
            }
        }
    }
    Ok(())
}

/// Encode resource records for a stable, little-endian XNU device-tree ABI.
pub fn encode_pci_root_resources(
    resources: &[PciRootResource],
    out: &mut [u8],
) -> Result<usize, Error> {
    let bytes = resources
        .len()
        .checked_mul(PCI_ROOT_RESOURCE_RECORD_SIZE)
        .ok_or(Error::OutputTooSmall)?;
    if bytes > out.len() {
        return Err(Error::OutputTooSmall);
    }
    for (resource, record) in resources
        .iter()
        .zip(out.chunks_exact_mut(PCI_ROOT_RESOURCE_RECORD_SIZE))
    {
        record.fill(0);
        record[0..2].copy_from_slice(&resource.segment.to_le_bytes());
        record[2] = resource.kind;
        record[3] = resource.general_flags;
        record[4] = resource.type_flags;
        record[5] = resource.root_start_bus;
        record[6] = resource.root_end_bus;
        record[7] = 1; // explicit root bus range ABI
        record[8..16].copy_from_slice(&resource.granularity.to_le_bytes());
        record[16..24].copy_from_slice(&resource.minimum.to_le_bytes());
        record[24..32].copy_from_slice(&resource.maximum.to_le_bytes());
        record[32..40].copy_from_slice(&resource.translation.to_le_bytes());
        record[40..48].copy_from_slice(&resource.length.to_le_bytes());
    }
    Ok(bytes)
}

fn checksum(bytes: &[u8]) -> u8 {
    bytes.iter().fold(0u8, |sum, byte| sum.wrapping_add(*byte))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn finish_checksum(table: &mut [u8], checksum_offset: usize) {
        table[checksum_offset] = 0;
        let sum = checksum(table);
        table[checksum_offset] = 0u8.wrapping_sub(sum);
    }

    fn sample_mcfg() -> [u8; MCFG_HEADER_SIZE + MCFG_ALLOCATION_SIZE] {
        let mut table = [0u8; MCFG_HEADER_SIZE + MCFG_ALLOCATION_SIZE];
        let length = table.len() as u32;
        table[..4].copy_from_slice(b"MCFG");
        table[4..8].copy_from_slice(&length.to_le_bytes());
        table[44..52].copy_from_slice(&0xB000_0000u64.to_le_bytes());
        table[52..54].copy_from_slice(&0u16.to_le_bytes());
        table[54] = 0;
        table[55] = 63;
        finish_checksum(&mut table, 9);
        table
    }

    fn qword_resource(kind: u8, minimum: u64, maximum: u64, translation: u64, length: u64) -> [u8; ACPI_QWORD_ADDRESS_DESCRIPTOR_SIZE] {
        let mut descriptor = [0u8; ACPI_QWORD_ADDRESS_DESCRIPTOR_SIZE];
        descriptor[0] = 0x8A;
        descriptor[1..3].copy_from_slice(&43u16.to_le_bytes());
        descriptor[3] = kind;
        descriptor[6..14].copy_from_slice(&0u64.to_le_bytes());
        descriptor[14..22].copy_from_slice(&minimum.to_le_bytes());
        descriptor[22..30].copy_from_slice(&maximum.to_le_bytes());
        descriptor[30..38].copy_from_slice(&translation.to_le_bytes());
        descriptor[38..46].copy_from_slice(&length.to_le_bytes());
        descriptor
    }

    #[test]
    fn validates_legacy_and_extended_pm_timer() {
        let mut fadt = [0u8; 244];
        fadt[..4].copy_from_slice(b"FACP");
        fadt[4..8].copy_from_slice(&244u32.to_le_bytes());
        fadt[8] = 6;
        fadt[76..80].copy_from_slice(&0x608u32.to_le_bytes());
        fadt[91] = 4;
        finish_checksum(&mut fadt, 9);
        assert_eq!(fadt_pm_timer(&fadt), Ok(Some(PmTimer { memory: false, address: 0x608 })));
        fadt[208..212].copy_from_slice(&[0, 32, 0, 3]);
        fadt[212..220].copy_from_slice(&0xfed0_0000u64.to_le_bytes());
        finish_checksum(&mut fadt, 9);
        assert_eq!(fadt_pm_timer(&fadt), Ok(Some(PmTimer { memory: true, address: 0xfed0_0000 })));
        fadt[210] = 1; // nonzero bit offset is not a native timer register
        finish_checksum(&mut fadt, 9);
        assert_eq!(fadt_pm_timer(&fadt), Ok(None));
    }

    #[test]
    fn ecam_nonzero_segment_and_bus_are_not_rebased() {
        let a = McfgAllocation { base: 0xe000_0000, segment: 2, start_bus: 64, end_bus: 79 };
        assert_eq!(a.physical_range(), Some((0xe400_0000, 0xe500_0000)));
        assert_eq!(a.register_address(2, 65, 3, 1, 0x60, 4), Some(0xe411_9060));
        assert_eq!(a.register_address(0, 65, 3, 1, 0x60, 4), None);
        assert_eq!(a.register_address(2, 63, 3, 1, 0x60, 4), None);
        assert_eq!(a.register_address(2, 65, 3, 1, 0x61, 4), None);
    }

    #[test]
    fn interrupt_link_source_index_and_flags() {
        let data = [0x47, 1, 0, 0, 0, 0, 1, 1,
            0x89, 6, 0, 0x09, 1, 22, 0, 0, 0, 0x79, 0];
        assert_eq!(link_irq(&data, 1), Some((22, 5)));
        assert_eq!(link_irq(&data, 0), None);
        assert_eq!(link_irq(&data, 2), None);
        assert_eq!(link_irq(&[0x23, 0, 0x08, 0x18, 0x79, 0], 0), Some((11, 7)));
        assert_eq!(link_irq(&[0x23, 0, 0x0c, 0x18, 0x79, 0], 0), None);
        assert_eq!(link_irq(&data[..data.len()-1], 1), None);
    }

    #[test]
    fn validates_and_round_trips_mcfg_allocations() {
        let table = sample_mcfg();
        let mut allocations = [McfgAllocation {
            base: 0,
            segment: 0,
            start_bus: 0,
            end_bus: 0,
        }; 2];
        assert_eq!(parse_mcfg(&table, &mut allocations), Ok(1));
        assert_eq!(
            allocations[0],
            McfgAllocation {
                base: 0xB000_0000,
                segment: 0,
                start_bus: 0,
                end_bus: 63,
            }
        );
        let mut encoded = [0u8; MCFG_ALLOCATION_SIZE];
        assert_eq!(encode_mcfg(&allocations[..1], &mut encoded), Ok(16));
        assert_eq!(&encoded[..8], &0xB000_0000u64.to_le_bytes());
        assert_eq!(&encoded[10..12], &[0, 63]);
    }

    #[test]
    fn rejects_invalid_mcfg_records_and_checksum() {
        let mut table = sample_mcfg();
        table[54] = 64;
        finish_checksum(&mut table, 9);
        let mut allocations = [McfgAllocation {
            base: 0,
            segment: 0,
            start_bus: 0,
            end_bus: 0,
        }; 1];
        assert_eq!(
            parse_mcfg(&table, &mut allocations),
            Err(Error::InvalidAllocation)
        );

        let mut corrupt = sample_mcfg();
        corrupt[44] ^= 1;
        assert_eq!(
            parse_mcfg(&corrupt, &mut allocations),
            Err(Error::InvalidChecksum)
        );
    }

    #[test]
    fn validates_xsdt_and_rsdp_pointers() {
        let mut rsdp = [0u8; 36];
        rsdp[..8].copy_from_slice(b"RSD PTR ");
        rsdp[15] = 2;
        rsdp[20..24].copy_from_slice(&36u32.to_le_bytes());
        rsdp[24..32].copy_from_slice(&0x1234_5000u64.to_le_bytes());
        // RSDP checksums cover disjoint regions; write each explicitly.
        rsdp[8] = 0;
        rsdp[8] = 0u8.wrapping_sub(checksum(&rsdp[..20]));
        rsdp[32] = 0;
        rsdp[32] = 0u8.wrapping_sub(checksum(&rsdp));
        assert_eq!(rsdp_xsdt_address(&rsdp), Ok(0x1234_5000));

        let mut xsdt = [0u8; ACPI_HEADER_SIZE];
        let length = xsdt.len() as u32;
        xsdt[..4].copy_from_slice(b"XSDT");
        xsdt[4..8].copy_from_slice(&length.to_le_bytes());
        finish_checksum(&mut xsdt, 9);
        assert_eq!(xsdt_entry_count(&xsdt), Ok(0));
    }

    #[test]
    fn validates_legacy_rsdt_and_extended_fallback() {
        let mut rsdp = [0u8; 36];
        rsdp[..8].copy_from_slice(b"RSD PTR ");
        rsdp[16..20].copy_from_slice(&0x12345000u32.to_le_bytes());
        rsdp[8] = 0u8.wrapping_sub(checksum(&rsdp[..20]));
        assert_eq!(rsdp_root(&rsdp[..20]), Ok((0x12345000, false)));
        rsdp[15] = 2;
        rsdp[20..24].copy_from_slice(&36u32.to_le_bytes());
        rsdp[8] = 0;
        rsdp[8] = 0u8.wrapping_sub(checksum(&rsdp[..20]));
        rsdp[32] = 0u8.wrapping_sub(checksum(&rsdp));
        assert_eq!(rsdp_root(&rsdp), Ok((0x12345000, false)));
        rsdp[32] ^= 1;
        assert_eq!(rsdp_root(&rsdp), Err(Error::InvalidChecksum));

        let mut rsdt = [0u8; ACPI_HEADER_SIZE + 8];
        rsdt[..4].copy_from_slice(b"RSDT");
        rsdt[4..8].copy_from_slice(&44u32.to_le_bytes());
        rsdt[36..40].copy_from_slice(&0x1000u32.to_le_bytes());
        rsdt[40..44].copy_from_slice(&0x2000u32.to_le_bytes());
        finish_checksum(&mut rsdt, 9);
        assert_eq!(root_entry_count(&rsdt, false), Ok(2));
        assert_eq!(root_entry(&rsdt, false, 1), Ok(0x2000));
        assert!(root_entry(&rsdt, false, 2).is_err());
        assert!(root_entry_count(&rsdt, true).is_err());
    }

    #[test]
    fn parses_pci_root_bridge_resource_windows() {
        let memory = qword_resource(0, 0x8000_0000, 0x8FFF_FFFF, 0, 0x1000_0000);
        let io = qword_resource(1, 0x1000, 0xFFFF, 0, 0xF000);
        let buses = qword_resource(2, 0, 255, 0, 256);
        let mut template = [0u8; ACPI_QWORD_ADDRESS_DESCRIPTOR_SIZE * 3 + 2];
        template[..46].copy_from_slice(&memory);
        template[46..92].copy_from_slice(&io);
        template[92..138].copy_from_slice(&buses);
        template[138] = 0x79;
        template[139] = 0;

        let mut resources = [PciRootResource {
            segment: 0,
            root_start_bus: 0,
            root_end_bus: 255,
            kind: 0,
            general_flags: 0,
            type_flags: 0,
            granularity: 0,
            minimum: 0,
            maximum: 0,
            translation: 0,
            length: 0,
        }; MAX_PCI_ROOT_RESOURCES];
        assert_eq!(parse_pci_root_resources(&template, &mut resources), Ok(3));
        assert_eq!(resources[0].kind, 0);
        assert_eq!(resources[0].minimum, 0x8000_0000);
        assert_eq!(resources[0].length, 0x1000_0000);
        assert_eq!(resources[1].kind, 1);
        assert_eq!(resources[2].kind, 2);
        assert_eq!(resources[2].maximum, 255);
    }

    #[test]
    fn rejects_malformed_or_overflowing_root_resources() {
        let descriptor = qword_resource(0, u64::MAX - 0xFFF, u64::MAX, 0x1000, 0x1000);
        let mut template = [0u8; ACPI_QWORD_ADDRESS_DESCRIPTOR_SIZE + 2];
        template[..46].copy_from_slice(&descriptor);
        template[46] = 0x79;
        let mut resources = [PciRootResource {
            segment: 0,
            root_start_bus: 0,
            root_end_bus: 255,
            kind: 0,
            general_flags: 0,
            type_flags: 0,
            granularity: 0,
            minimum: 0,
            maximum: 0,
            translation: 0,
            length: 0,
        }; 1];
        assert_eq!(
            parse_pci_root_resources(&template, &mut resources),
            Err(Error::ResourceRangeOverflow)
        );

        template[1] = 42;
        assert_eq!(
            parse_pci_root_resources(&template, &mut resources),
            Err(Error::InvalidResourceTemplate)
        );
    }
}
