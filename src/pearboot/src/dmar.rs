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
    pub host_address_width: u8,
    pub units: Vec<Unit<'a>>,
}

impl<'a> Topology<'a> {
    pub fn parse(table: &'a [u8]) -> Result<Self, &'static str> {
        let size = crate::acpi::validate_sdt(table, b"DMAR").map_err(|_| "invalid DMAR")?;
        if size < 48 || !(31..=63).contains(&table[36]) { return Err("invalid DMAR header"); }
        let mut result = Self {
            interrupt_remapping: table[37] & 1 != 0,
            x2apic_opt_out: table[37] & 2 != 0,
            host_address_width: table[36] + 1,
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

    /// First activation scope: one segment-zero unit and direct IOAPIC
    /// scopes. Preserve direct root-bus endpoint and subtree coverage.
    /// The kernel consumes a small validated byte record, not pointers
    /// into firmware-owned tables. Multi-unit/segment activation
    /// requires an interrupt domain per remapping unit.
    pub fn encode_single_ir_unit(&self, out: &mut [u8]) -> Result<usize, &'static str> {
        let [unit] = self.units.as_slice() else { return Err("multiple remapping units unsupported"); };
        if !self.interrupt_remapping || unit.segment != 0 {
            return Err("unsupported interrupt remapping topology");
        }
        let mut count = 0usize;
        if out.len() < 12 { return Err("short remapping handoff"); }
        out[..12].fill(0);
        out[..8].copy_from_slice(&unit.registers.to_le_bytes());
        for scope in unit.scopes.iter().filter(|s| s.kind == 3) {
            if scope.path.len() != 2 || count == 8 { return Err("unsupported IOAPIC scope"); }
            let sid = self.resolve_source(unit, scope, |_,_,_,_,_| None).ok_or("bad IOAPIC source")?;
            let offset = 12 + count * 4;
            if offset + 4 > out.len() ||
                out[12..offset].chunks_exact(4).any(|s| s[0] == scope.id) {
                return Err("ambiguous IOAPIC scope");
            }
            out[offset..offset+4].copy_from_slice(&[scope.id, 0, sid as u8, (sid >> 8) as u8]);
            count += 1;
        }
        if count == 0 { return Err("no IOAPIC scopes"); }
        out[8] = count as u8;
        out[9] = self.host_address_width;
        out[10] = u8::from(unit.include_all);
        let mut end = 12 + count * 4;
        let start = end;
        // Do not infer coverage for paths needing PCI bridge resolution.
        for scope in unit.scopes.iter().filter(|s| !unit.include_all && matches!(s.kind, 1 | 2) && s.start_bus == 0 && s.path.len() == 2) {
            let sid = self.resolve_source(unit, scope, |_,_,_,_,_| None).ok_or("bad requester scope")?;
            let record = [scope.kind, 0, sid as u8, (sid >> 8) as u8];
            if out[start..end].chunks_exact(4).any(|r| r == record) { continue; }
            if end + 4 > out.len() || (end - start) / 4 == 255 { return Err("too many requester scopes"); }
            out[end..end+4].copy_from_slice(&record);
            end += 4;
        }
        out[11] = ((end - start) / 4) as u8;
        Ok(end)
    }

    /// Resolve a DMAR scope to an exact PCI requester ID using validated
    /// bridge topology. The final hop need not be a readable PCI function
    /// (IOAPIC and HPET requesters are often synthetic).
    pub fn resolve_source(&self, unit: &Unit<'a>, scope: &Scope<'a>,
        mut config: impl FnMut(u16, u8, u8, u8, u16) -> Option<u32>) -> Option<u16> {
        if !self.units.iter().any(|u| core::ptr::eq(u, unit)) ||
            !unit.scopes.iter().any(|s| core::ptr::eq(s, scope)) { return None; }
        let mut bus = scope.start_bus;
        let mut ceiling = u8::MAX;
        let mut hops = scope.path.chunks_exact(2).peekable();
        while let Some(hop) = hops.next() {
            let (device, function) = (hop[0], hop[1]);
            if hops.peek().is_none() { return Some((u16::from(bus) << 8) |
                (u16::from(device) << 3) | u16::from(function)); }
            let id = config(unit.segment, bus, device, function, 0)?;
            let header = config(unit.segment, bus, device, function, 0x0c)?;
            let class = config(unit.segment, bus, device, function, 8)?;
            let buses = config(unit.segment, bus, device, function, 0x18)?;
            let (primary, secondary, subordinate) = (buses as u8, (buses >> 8) as u8, (buses >> 16) as u8);
            if id as u16 == 0xffff || id as u16 == 0 || (header >> 16) & 0x7f != 1 ||
                class >> 16 != 0x0604 || primary != bus || secondary <= bus ||
                secondary > subordinate || subordinate > ceiling { return None; }
            bus = secondary;
            ceiling = subordinate;
        }
        None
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
    fn single_ir_unit_handoff() {
        let mut table = [0u8; 72];
        table[..4].copy_from_slice(b"DMAR");
        table[4] = 72;
        table[36] = 47;
        table[37] = 1;
        table[50] = 24;
        table[52] = 1;
        table[56..64].copy_from_slice(&0xfed90000u64.to_le_bytes());
        table[64..].copy_from_slice(&[3, 8, 0, 0, 9, 64, 2, 1]);
        let seal = |t: &mut [u8]| t[9] = t[9].wrapping_sub(t.iter().fold(0u8, |a, b| a.wrapping_add(*b)));
        seal(&mut table);
        let topology = Topology::parse(&table).unwrap();
        let mut handoff = [0u8; 44];
        assert_eq!(topology.encode_single_ir_unit(&mut handoff), Ok(16));
        assert_eq!(&handoff[..8], &0xfed90000u64.to_le_bytes());
        assert_eq!(&handoff[8..16], &[1, 48, 1, 0, 9, 0, 0x11, 0x40]);
        assert!(topology.encode_single_ir_unit(&mut [0; 15]).is_err());
        for (index, value) in [(37, 0), (54, 1), (64, 4)] {
            let mut unsupported = table;
            unsupported[index] = value;
            seal(&mut unsupported);
            let topology = Topology::parse(&unsupported).unwrap();
            assert!(topology.encode_single_ir_unit(&mut handoff).is_err());
        }
    }

    #[test]
    fn scoped_ir_unit_handoff() {
        let mut table = [0u8; 104];
        table[..4].copy_from_slice(b"DMAR");
        table[4] = 104;
        table[36] = 47;
        table[37] = 1;
        table[50] = 56;
        table[56..64].copy_from_slice(&0xfed90000u64.to_le_bytes());
        table[64..72].copy_from_slice(&[3,8,0,0,0,255,0,0]);
        table[72..80].copy_from_slice(&[1,8,0,0,0,0,2,0]);
        table[80..88].copy_from_slice(&[2,8,0,0,0,0,4,0]);
        // Duplicate and non-root-bus scope must not broaden coverage.
        table[88..96].copy_from_slice(&[1,8,0,0,0,0,2,0]);
        table[96..104].copy_from_slice(&[1,8,0,0,0,1,0,0]);
        table[9] = 0u8.wrapping_sub(table.iter().fold(0u8, |a,b| a.wrapping_add(*b)));
        let topology = Topology::parse(&table).unwrap();
        let mut handoff = [0u8; 24];
        assert_eq!(topology.encode_single_ir_unit(&mut handoff), Ok(24));
        assert_eq!(&handoff[8..], &[1,48,0,2, 0,0,0,255, 1,0,16,0, 2,0,32,0]);
        assert!(topology.encode_single_ir_unit(&mut [0; 20]).is_err());
    }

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
        let bridge = |segment, bus, device, function, reg| {
            assert_eq!((segment, bus, device, function), (7, 64, 1, 0));
            match reg { 0 => Some(0x12348086), 8 => Some(0x06040000),
                0x0c => Some(0x10000), 0x18 => Some(0x504140), _ => None }
        };
        assert_eq!(topology.resolve_source(unit, source, bridge), Some(0x4111));
        assert_eq!(topology.resolve_source(unit, source, |s,b,d,f,r| {
            if r == 0x18 { Some(0x504040) } else { bridge(s,b,d,f,r) }
        }), None);
        assert_eq!(topology.resolve_source(unit, source, |_,_,_,_,_| None), None);
        for (index, value) in [(50, 0), (50, 27), (65, 7), (65, 12), (72, 32), (73, 8)] {
            let mut malformed = table;
            malformed[index] = value;
            seal(&mut malformed);
            assert!(Topology::parse(&malformed).is_err());
        }
    }
}
