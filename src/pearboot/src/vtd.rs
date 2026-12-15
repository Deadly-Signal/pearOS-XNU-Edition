// SPDX-License-Identifier: MIT
//! Intel VT-d interrupt-only controller, independent of the XNU ABI.
//! One remapping unit, 256 IRTEs, 128-bit QI. Legacy and extended (x2APIC)
//! destination formats share the same table; the IRTA EIME bit selects how a
//! destination APIC ID is interpreted. No DMA page tables, posted interrupts
//! or source-ID wildcards.
const VER: u32 = 0;
const ECAP: u32 = 0x10;
const GCMD: u32 = 0x18;
const GSTS: u32 = 0x1c;
const FSTS: u32 = 0x34;
const IQH: u32 = 0x80;
const IQT: u32 = 0x88;
const IQA: u32 = 0x90;
const IRTA: u32 = 0xb8;
const TE: u32 = 1 << 31;
const QIE: u32 = 1 << 26;
const IRE: u32 = 1 << 25;
const SIRTP: u32 = 1 << 24;
const CFI: u32 = 1 << 23;
const EIME: u64 = 1 << 11;
// ECAP bit 4 advertises extended interrupt mode (32-bit destination IDs).
const EIM: u32 = 1 << 4;
const QI_ERRORS: u32 = (1 << 4) | (1 << 5) | (1 << 6);
const POLLS: usize = 100_000;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Error { Capability, ActiveFirmware, Address, Timeout, Fault, Queue, Route, Poisoned }

/// Requester identity checked by an IRTE.
///
/// `Sid` verifies all sixteen requester bits. `Bus` verifies only that the
/// bus number is inside the inclusive range, as VT-d requires for a
/// PCIe-to-PCI bridge alias. Keep the range as narrow as the validated
/// topology allows: a wide range would let unrelated functions satisfy the
/// same source check.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Source {
    Sid(u16),
    Bus { start: u8, end: u8 },
}

impl Source {
    fn encoding(self) -> Result<(u16, u8), Error> {
        match self {
            // SVT=01, SQ=00: compare every requester-ID bit.
            Source::Sid(0xffff) => Err(Error::Route),
            Source::Sid(sid) => Ok((sid, 1)),
            // SVT=10: SID[15:8] is the start bus, SID[7:0] the end bus.
            Source::Bus { start, end } if start <= end => {
                Ok((u16::from(start) << 8 | u16::from(end), 2))
            }
            Source::Bus { .. } => Err(Error::Route),
        }
    }
}

/// All DMA-visible stores must reach coherent memory before publishing IQT.
pub trait Hardware {
    // Prepare wired pages and CPU cache maintenance for the device.
    fn prepare(&mut self, coherent: bool) -> bool { coherent }
    fn read32(&mut self, offset: u32) -> u32;
    fn read64(&mut self, offset: u32) -> u64;
    fn write32(&mut self, offset: u32, value: u32);
    fn write64(&mut self, offset: u32, value: u64);
    fn entry(&mut self, index: u8, words: [u64; 2]);
    fn descriptor(&mut self, index: u8, words: [u64; 2]);
    fn completion(&mut self) -> u32;
    fn clear_completion(&mut self);
    fn fence(&mut self);
    fn pause(&mut self) { core::hint::spin_loop(); }
}

/// Encode one 128-bit interrupt-remapping entry.
///
/// `extended` mirrors the IRTA EIME bit. With EIME clear, destination
/// bits 15:8 carry the xAPIC ID; with EIME set, destination bits 63:32 carry
/// the full x2APIC ID. The caller must program IRTA and every entry with the
/// same mode.
pub fn irte(vector: u8, destination: u32, source: Source, extended: bool)
    -> Result<[u64; 2], Error>
{
    if !(32..255).contains(&vector) { return Err(Error::Route); }
    let destination_bits = if extended {
        if destination == u32::MAX { return Err(Error::Route); }
        u64::from(destination) << 32
    } else {
        if destination > u32::from(u8::MAX) { return Err(Error::Route); }
        u64::from(destination) << 40
    };
    let (sid, svt) = source.encoding()?;
    // Edge IRTEs use a directed EOI at the IOAPIC for level inputs.
    Ok([1 | (u64::from(vector) << 16) | destination_bits,
        u64::from(sid) | (u64::from(svt) << 18)])
}

pub fn msi(index: u8) -> (u32, u32) {
    // Remappable, single entry (SHV=0); message data is not the LAPIC vector.
    (0xfee0_0010 | (u32::from(index) << 5), 0)
}

pub fn ioapic(index: u8, pin: u8, flags: u32) -> (u32, u32) {
    let lo = u32::from(pin) | (1 << 16) |
        if flags & 1 != 0 { 1 << 15 } else { 0 } |
        if flags & 2 != 0 { 1 << 13 } else { 0 };
    (lo, (1 << 16) | (u32::from(index) << 17))
}

pub struct Controller {
    command: u32,
    tail: u8,
    completion_pa: u64,
    extended: bool,
    ready: bool,
}
impl Controller {
    fn wait(hw: &mut impl Hardware, mask: u32, value: u32) -> Result<(), Error> {
        for _ in 0..POLLS {
            if hw.read32(FSTS) & QI_ERRORS != 0 { return Err(Error::Fault); }
            if hw.read32(GSTS) & mask == value { return Ok(()); }
            hw.pause();
        }
        Err(Error::Timeout)
    }
    fn valid_page(pa: u64, width: u8) -> bool {
        (32..=64).contains(&width) && pa != 0 && pa & 4095 == 0 &&
            pa.checked_add(4095).is_some_and(|last| width == 64 || last >> width == 0)
    }

    /// The caller has claimed all IOAPICs and masked every source; the three
    /// zeroed pages are wired/coherent for the entire boot. Failure after
    /// programming requires the caller to stop boot, not free these pages.
    pub fn start(hw: &mut impl Hardware, table: u64, queue: u64, completion: u64,
        width: u8, extended: bool) -> Result<Self, Error>
    {
        if ![table, queue, completion].iter().all(|&pa| Self::valid_page(pa, width)) ||
            table == queue || table == completion || queue == completion { return Err(Error::Address); }
        let version = hw.read32(VER);
        // QI and IR are mandatory. Noncoherent units additionally need
        // explicit cache maintenance from the hardware adapter.
        let ecap = hw.read64(ECAP);
        if version == 0 || version == u32::MAX || ecap & 0xa != 0xa || !hw.prepare(ecap & 1 != 0) {
            return Err(Error::Capability);
        }
        // A full x2APIC destination requires EIM. Never silently truncate an
        // APIC ID when the unit cannot represent it.
        if extended && ecap as u32 & EIM == 0 { return Err(Error::Capability); }
        if hw.read32(GSTS) & (TE | QIE | IRE | (1 << 28) | (1 << 29)) != 0 {
            return Err(Error::ActiveFirmware);
        }
        if hw.read32(FSTS) & 0x73 != 0 { return Err(Error::Fault); }
        let mut controller = Self { command: QIE, tail: 0, completion_pa: completion,
            extended, ready: false };
        hw.fence();
        hw.write64(IQT, 0);
        hw.write64(IQA, queue); // QS=0, DW=0: 4KiB of 16-byte descriptors
        hw.write32(GCMD, QIE);
        Self::wait(hw, QIE, QIE)?;
        let eime = if extended { EIME } else { 0 };
        hw.write64(IRTA, table | 7 | eime); // 2^(7+1) entries
        hw.write32(GCMD, QIE | SIRTP);
        Self::wait(hw, SIRTP, SIRTP)?;
        controller.invalidate(hw, None)?;
        controller.command |= IRE;
        hw.write32(GCMD, controller.command);
        Self::wait(hw, IRE | CFI, IRE)?;
        controller.ready = true;
        Ok(controller)
    }

    fn invalidate(&mut self, hw: &mut impl Hardware, index: Option<u8>) -> Result<(), Error> {
        if hw.read64(IQH) != u64::from(self.tail) * 16 { return Err(Error::Queue); }
        hw.clear_completion();
        // Global or one-entry IEC followed by a fenced status-write wait.
        let descriptor = index.map_or(4, |i| 0x14 | (u64::from(i) << 32));
        hw.descriptor(self.tail, [descriptor, 0]);
        self.tail = self.tail.wrapping_add(1);
        hw.descriptor(self.tail, [0x65 | (1u64 << 32), self.completion_pa]);
        self.tail = self.tail.wrapping_add(1);
        hw.fence();
        hw.write64(IQT, u64::from(self.tail) * 16);
        for _ in 0..POLLS {
            if hw.read32(FSTS) & QI_ERRORS != 0 { return Err(Error::Fault); }
            if hw.completion() == 1 && hw.read64(IQH) == u64::from(self.tail) * 16 { return Ok(()); }
            hw.pause();
        }
        Err(Error::Timeout)
    }

    /// Call with the source masked and the OS route lock held. Source
    /// teardown must retire the LAPIC vector until stale delivery is drained.
    pub fn program(&mut self, hw: &mut impl Hardware, index: u8,
        route: Option<(u8, u32, Source)>) -> Result<(), Error> {
        if !self.ready { return Err(Error::Poisoned); }
        let words = match route {
            Some((vector, destination, source)) =>
                irte(vector, destination, source, self.extended)?,
            None => [0; 2],
        };
        hw.entry(index, words);
        hw.fence();
        let result = self.invalidate(hw, Some(index));
        if result.is_err() { self.ready = false; }
        result
    }
}

#[cfg(test)]
mod tests {
    extern crate std;
    use super::*;
    use std::vec::Vec;
    struct Mock {
        status: u32, ecap: u64, fault: u32, head: u64, completion: u32,
        finish: bool, writes: Vec<(u32,u64)>, descriptors: Vec<(u8,[u64;2])>,
        entries: Vec<(u8,[u64;2])>,
    }
    impl Mock {
        fn new() -> Self { Self { status:0, ecap:0xb, fault:0, head:0, completion:0,
            finish:true, writes:Vec::new(), descriptors:Vec::new(), entries:Vec::new() } }
    }
    impl Hardware for Mock {
        fn read32(&mut self, reg:u32)->u32 { match reg { VER=>0x10, GSTS=>self.status, FSTS=>self.fault, _=>0 } }
        fn read64(&mut self, reg:u32)->u64 { match reg { ECAP=>self.ecap, IQH=>self.head, _=>0 } }
        fn write32(&mut self, reg:u32, val:u32) {
            self.writes.push((reg,val.into()));
            if reg==GCMD { self.status = (val & (QIE | IRE | CFI | SIRTP)) | (self.status & SIRTP); }
        }
        fn write64(&mut self, reg:u32,val:u64) {
            self.writes.push((reg,val));
            if reg==IQT && self.finish { self.head=val; if !self.descriptors.is_empty() { self.completion=1; } }
        }
        fn entry(&mut self,index:u8,words:[u64;2]) { self.entries.push((index,words)); }
        fn descriptor(&mut self,index:u8,words:[u64;2]) { self.descriptors.push((index,words)); }
        fn completion(&mut self)->u32 { self.completion }
        fn clear_completion(&mut self) { self.completion=0; }
        fn fence(&mut self) {}
        fn pause(&mut self) {}
    }
    #[test]
    fn activation_and_source_checked_routes() {
        let mut hw=Mock::new();
        let mut unit=Controller::start(&mut hw,0x1000,0x2000,0x3000,48,false).unwrap();
        assert_eq!(hw.writes, [(IQT,0),(IQA,0x2000),(GCMD,QIE.into()),
            (IRTA,0x1007),(GCMD,(QIE|SIRTP).into()),(IQT,32),(GCMD,(QIE|IRE).into())]);
        assert_eq!(hw.descriptors,[(0,[4,0]),(1,[0x1_0000_0065,0x3000])]);
        unit.program(&mut hw,0x90,Some((0x90,2,Source::Sid(0x18)))).unwrap();
        assert_eq!(hw.entries,[(0x90,[0x200_0090_0001,0x40018])]);
        assert_eq!(hw.descriptors[2],(2,[0x90_0000_0014,0]));
        assert_eq!(msi(0x90),(0xfee0_1210,0));
        assert_eq!(ioapic(0x90,17,3),(0x1a011,0x1210000));
        unit.program(&mut hw,0x90,None).unwrap();
        assert_eq!(hw.entries[1],(0x90,[0,0]));
        // Exercise the actual ring wrap, then poison it on a stuck wait.
        for _ in 0..130 { unit.program(&mut hw,0x90,None).unwrap(); }
        hw.finish=false;
        assert_eq!(unit.program(&mut hw,0x90,None),Err(Error::Timeout));
        assert_eq!(unit.program(&mut hw,0x90,None),Err(Error::Poisoned));
    }
    #[test]
    fn rejects_unsupported_and_active_firmware() {
        let mut hw=Mock::new();
        hw.ecap=0x9;
        assert!(matches!(Controller::start(&mut hw,0x1000,0x2000,0x3000,48,false),Err(Error::Capability)));
        hw.ecap=0xb; hw.status=TE;
        assert!(matches!(Controller::start(&mut hw,0x1000,0x2000,0x3000,48,false),Err(Error::ActiveFirmware)));
        hw.status=0;
        assert!(matches!(Controller::start(&mut hw,0x1000,0x1000,0x3000,48,false),Err(Error::Address)));
        assert!(hw.writes.is_empty());
        // Extended destinations need the EIM capability; legacy is 8-bit only.
        hw.ecap=0xb;
        assert!(matches!(Controller::start(&mut hw,0x1000,0x2000,0x3000,48,true),Err(Error::Capability)));
        assert_eq!(irte(0x90,0x1_0000,Source::Sid(0x18),false),Err(Error::Route));
    }
    #[test]
    fn extended_and_bus_range_encoding() {
        let mut hw=Mock::new();
        hw.ecap=0x1b;
        let unit=Controller::start(&mut hw,0x1000,0x2000,0x3000,48,true).unwrap();
        assert!(unit.extended);
        assert_eq!(hw.writes[3],(IRTA,0x1807));
        // x2APIC destination sits unshifted in destination bits 63:32.
        assert_eq!(irte(0x90,0x1_0000,Source::Sid(0x18),true).unwrap(),
            [0x1_0000_0090_0001,0x40018]);
        // SVT=10 stores the inclusive bus range in the SID field.
        assert_eq!(irte(0x90,2,Source::Bus{start:7,end:7},false).unwrap(),
            [0x200_0090_0001,0x80707]);
        assert_eq!(irte(0x90,2,Source::Bus{start:7,end:6},false),Err(Error::Route));
        assert_eq!(irte(0x90,2,Source::Sid(0xffff),false),Err(Error::Route));
    }
}
