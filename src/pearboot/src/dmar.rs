// SPDX-License-Identifier: MIT
//! VT-d interrupt source discovery. DMAR advertises topology only: each
//! unit's ECAP and the OS interrupt table must be checked before activation.
extern crate alloc;
use alloc::vec::Vec;

#[derive(Debug, PartialEq)]
pub struct Unit<'a> {
    pub segment: u16,
    pub registers: u64,
    pub include_all: bool,
    pub scopes: Vec<Scope<'a>>,
}

#[derive(Debug, PartialEq)]
pub struct Scope<'a> {
    pub kind: u8,
    pub id: u8,
    pub start_bus: u8,
    /// Device/function pairs, starting at start_bus. A multi-hop path
    /// requires reading each bridge's secondary bus before forming an SID.
    pub path: &'a [u8],
}

#[derive(Debug, PartialEq)]
pub struct Topology<'a> {
    pub interrupt_remapping: bool,
    pub x2apic_opt_out: bool,
    pub units: Vec<Unit<'a>>,
}

impl<'a> Topology<'a> {
    pub fn parse(table: &'a [u8]) -> Result<Self, &'static str> {
        let size = crate::acpi::validate_sdt(table, b"DMAR").map_err(|_| "invalid DMAR")?;
        if size < 48 || !(31..=63).contains(&table[36]) { return Err("invalid DMAR header"); }
        let mut result = Self {
            interrupt_remapping: table[37] & 1 != 0,
            x2apic_opt_out: table[37] & 2 != 0,
            units: Vec::new(),
        };
        let mut rest = &table[48..size];
        while !rest.is_empty() {
            if rest.len() < 4 { return Err("short DMAR structure"); }
            let length = u16::from_le_bytes([rest[2], rest[3]]) as usize;
            if !(4..=rest.len()).contains(&length) { return Err("bad DMAR length"); }
            let record = &rest[..length];
            rest = &rest[length..];
            if record[..2] != [0, 0] { continue; } // Only DRHD describes remapping units.
            if length < 16 { return Err("short DRHD"); }
            let segment = u16::from_le_bytes([record[6], record[7]]);
            let registers = u64::from_le_bytes(record[8..16].try_into().unwrap());
            let include_all = record[4] & 1 != 0;
            if registers == 0 || registers & 4095 != 0 ||
                result.units.iter().any(|u| u.registers == registers ||
                    (include_all && u.include_all && u.segment == segment)) {
                return Err("invalid or ambiguous DRHD");
            }
            let mut unit = Unit { segment, registers, include_all, scopes: Vec::new() };
            let mut scopes = &record[16..];
            while !scopes.is_empty() {
                let len = *scopes.get(1).ok_or("short device scope")? as usize;
                if !(8..=scopes.len()).contains(&len) || len % 2 != 0 {
                    return Err("bad device scope length");
                }
                let path = &scopes[6..len];
                if path.chunks_exact(2).any(|hop| hop[0] >= 32 || hop[1] >= 8) {
                    return Err("invalid device path");
                }
                unit.scopes.push(Scope { kind: scopes[0], id: scopes[4], start_bus: scopes[5], path });
                scopes = &scopes[len..];
            }
            if !include_all && unit.scopes.is_empty() { return Err("empty DRHD"); }
            result.units.push(unit);
        }
        if result.units.is_empty() { return Err("no DRHD"); }
        Ok(result)
    }

    /// Match the MADT IOAPIC ID, not its GSI base or the PCI catch-all.
    pub fn ioapic(&self, id: u8) -> Option<(&Unit<'a>, &Scope<'a>)> {
        if !self.interrupt_remapping { return None; }
        let mut matches = self.units.iter().flat_map(|u| u.scopes.iter().map(move |s| (u, s)))
            .filter(|(_, s)| s.kind == 3 && s.id == id);
        let first = matches.next()?;
        matches.next().is_none().then_some(first)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn source_path_and_malformed_lengths() {
        let mut table = [0u8; 74];
        table[..4].copy_from_slice(b"DMAR");
        table[4] = 74;
        table[36] = 47;
        table[37] = 1;
        table[50] = 26;
        table[54] = 7;
        table[56..64].copy_from_slice(&0xfed90000u64.to_le_bytes());
        table[64..].copy_from_slice(&[3, 10, 0, 0, 9, 64, 1, 0, 2, 1]);
        let seal = |t: &mut [u8]| t[9] = t[9].wrapping_sub(t.iter().fold(0u8, |a, b| a.wrapping_add(*b)));
        seal(&mut table);
        let topology = Topology::parse(&table).unwrap();
        let (unit, source) = topology.ioapic(9).unwrap();
        assert_eq!((unit.segment, source.start_bus, source.path), (7, 64, &[1, 0, 2, 1][..]));
        assert!(topology.ioapic(0).is_none());
        for (index, value) in [(50, 0), (50, 27), (65, 7), (65, 12), (72, 32), (73, 8)] {
            let mut malformed = table;
            malformed[index] = value;
            seal(&mut malformed);
            assert!(Topology::parse(&malformed).is_err());
        }
    }
}
