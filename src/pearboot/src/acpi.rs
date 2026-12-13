// SPDX-License-Identifier: MIT

//! Small, bounded ACPI table readers used for early PCI ECAM handoff.

pub const ACPI_HEADER_SIZE: usize = 36;
pub const MCFG_HEADER_SIZE: usize = 44;
pub const MCFG_ALLOCATION_SIZE: usize = 16;
pub const MAX_ACPI_TABLE_SIZE: usize = 1024 * 1024;
pub const ACPI_QWORD_ADDRESS_DESCRIPTOR_SIZE: usize = 46;
pub const MAX_PCI_ROOT_RESOURCES: usize = 64;
pub const PCI_ROOT_RESOURCE_RECORD_SIZE: usize = 48;

/// Address-space window reported by a PCI root bridge resource template.
///
/// `minimum`/`maximum` are in PCI bus address space. `translation` converts a
/// PCI bus address to the corresponding host physical address. Keep these
/// separate: they are not interchangeable on non-identity-mapped systems.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PciRootResource {
    pub segment: u16,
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
        let bytes = ((end_bus as u64) + 1 - start_bus as u64)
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
            if a.segment == b.segment
                && a.start_bus <= b.end_bus
                && b.start_bus <= a.end_bus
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

/// Parse the QWord Address Space descriptors used by UEFI PCI root-bridge
/// `Configuration()` and ACPI `_CRS` resource templates.
///
/// Unknown descriptors are rejected rather than skipped: silently accepting
/// a partial root-bridge resource map could make a later BAR claim unsafe.
pub fn parse_pci_root_resources(
    template: &[u8],
    out: &mut [PciRootResource],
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

            if tag == 0x8A {
                // ACPI QWord Address Space descriptor payload is exactly 43
                // bytes; larger or smaller variants are not this descriptor.
                if payload_len != ACPI_QWORD_ADDRESS_DESCRIPTOR_SIZE - 3 {
                    return Err(Error::InvalidResourceTemplate);
                }
                if count == out.len() {
                    return Err(Error::OutputTooSmall);
                }
                let bytes = &template[offset + 3..end];
                let resource = PciRootResource {
                    segment: 0,
                    kind: bytes[0],
                    general_flags: bytes[1],
                    type_flags: bytes[2],
                    granularity: u64::from_le_bytes(bytes[3..11].try_into().unwrap()),
                    minimum: u64::from_le_bytes(bytes[11..19].try_into().unwrap()),
                    maximum: u64::from_le_bytes(bytes[19..27].try_into().unwrap()),
                    translation: u64::from_le_bytes(bytes[27..35].try_into().unwrap()),
                    length: u64::from_le_bytes(bytes[35..43].try_into().unwrap()),
                };
                if !(0..=2).contains(&resource.kind)
                    || resource.minimum > resource.maximum
                    || resource.length == 0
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
            } else {
                return Err(Error::InvalidResourceTemplate);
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
            return Err(Error::InvalidResourceTemplate);
        }
    }
    if !saw_end_tag || offset != template.len() {
        return Err(Error::InvalidResourceTemplate);
    }
    Ok(count)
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
