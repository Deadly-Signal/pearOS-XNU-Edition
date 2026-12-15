// SPDX-License-Identifier: MIT
//! Opt-in kernel regression for the real IRQ reservation boundary.
use super::{Host, OpRegion, RegionHandler, RegionSpace, log, load_namespace, irq_resource::link_irq};
use acpi::Handler;
use acpi::aml::{AmlError, Interpreter, namespace::AmlName, object::Object,
    pci_routing::{apply_reserved_link_plan, choose_link, plan_links, program_link,
        LinkAssignment, LinkIrqClaim, LinkReservation, LinkTransactionOutcome}};
use alloc::{vec, vec::Vec};

extern "C" {
    fn pear_irq_link_begin(before: *const LinkIrqClaim, old_count: usize,
        after: *const LinkIrqClaim, new_count: usize) -> bool;
    fn pear_irq_link_finish(outcome: u32) -> bool;
    fn pear_aml_ich9_pirq(reg: u8, write: bool, value: *mut u8) -> bool;
    fn pear_aml_q35_rcba(address: u64, write: bool, value: *mut u16) -> bool;
    fn pear_irq_q35_arm() -> bool;
}

// Only Q35's two APIC PIRQ selector words are exposed to this handler.
// XNU and the PCI provider independently gate and validate every access.
struct Q35Rcba;
impl Q35Rcba {
    fn address(region: &OpRegion, offset: usize, width: usize) -> Result<u64, AmlError> {
        if region.parent_device_path.as_string() != "\\_SB_" ||
            region.base != 0xfed1f144 || region.length != 4 ||
            width != 2 || !matches!(offset, 0 | 2) {
            return Err(AmlError::HostAccessDenied);
        }
        Ok(region.base + offset as u64)
    }

    fn access(address: u64, write: bool, mut value: u16) -> Result<u16, AmlError> {
        if unsafe { pear_aml_q35_rcba(address, write, &mut value) } { Ok(value) }
        else { Err(AmlError::HostAccessDenied) }
    }
}

impl RegionHandler for Q35Rcba {
    fn read(&self, region: &OpRegion, offset: usize, width: usize) -> Result<u64, AmlError> {
        Self::access(Self::address(region, offset, width)?, false, 0).map(u64::from)
    }

    fn write(&self, region: &OpRegion, offset: usize, width: usize, value: u64) -> Result<(), AmlError> {
        let value = u16::try_from(value).map_err(|_| AmlError::HostAccessDenied)?;
        let address = Self::address(region, offset, width)?;
        let old = Self::access(address, false, 0)?;
        // Only the INTA selector belongs to this transaction. Other pins in
        // the same word may belong to unrelated devices.
        if (old ^ value) & !7 != 0 { return Err(AmlError::HostAccessDenied); }
        Self::access(address, true, value)?;
        Ok(())
    }
}

#[repr(C)]
pub(crate) struct LinkChange {
    source: [u8; 68],
    before: LinkIrqClaim,
    after: LinkIrqClaim,
}

// The platform already owns the full old/new batch, including unchanged
// sources. This adapter records the interpreter outcome without releasing it.
struct StagedReservation(Option<LinkTransactionOutcome>);
impl LinkReservation for StagedReservation {
    fn begin(&mut self, _: &[LinkIrqClaim], _: &[LinkIrqClaim]) -> Result<(), AmlError> { Ok(()) }
    fn finish(&mut self, outcome: LinkTransactionOutcome) -> Result<(), AmlError> {
        self.0 = Some(outcome);
        Ok(())
    }
}

// Return 0 for verified commit, 1 for verified rollback/no writes, and 2
// when the platform must keep the entire old/new union quarantined.
#[no_mangle]
pub unsafe extern "C" fn pear_vm_q35_update(data: *const u8, len: usize,
    sources: *const u8, count: usize, before: *const LinkIrqClaim,
    after: *const LinkIrqClaim, changes: *const LinkChange, change_count: usize) -> u32
{
    if data.is_null() || sources.is_null() || before.is_null() || after.is_null() ||
        changes.is_null() || len == 0 || len > 16 * 1024 * 1024 ||
        count == 0 || count > 256 || change_count == 0 || change_count > 64 { return 1; }
    let mut outcome = 1;
    let result = (|| -> Result<(), AmlError> {
        let host = Host::default();
        let mut vm = load_namespace(core::slice::from_raw_parts(data, len), &host)?;
        vm.install_region_handler(RegionSpace::SystemMemory, Q35Rcba);
        vm.evaluate_if_present("\\_PIC".parse()?, vec![Object::Integer(1).wrap()])?;
        host.aml_checkpoint()?;
        let sources = core::slice::from_raw_parts(sources, count * 68);
        let before = core::slice::from_raw_parts(before, count);
        let after = core::slice::from_raw_parts(after, count);
        let changes = core::slice::from_raw_parts(changes, change_count);
        let mut verified = vec![0; count];
        verify_claims(&vm, &host, sources, before, &mut verified)?;
        if verified.iter().any(|v| *v != 1) { return Err(AmlError::PrtInvalidGsi); }
        let mut plan = Vec::new();
        for change in changes {
            let record = &change.source;
            let end = record[..64].iter().position(|b| *b == 0).ok_or(AmlError::PrtInvalidSource)?;
            if end == 0 || record[end..64].iter().any(|b| *b != 0) ||
                record[64..] != [0, 0, 0, 0] { return Err(AmlError::PrtInvalidSource); }
            let path = core::str::from_utf8(&record[..end]).map_err(|_| AmlError::PrtInvalidSource)?;
            let link: AmlName = path.parse()?;
            if !link.is_absolute() || !link.is_normal() || link.as_string() != path {
                return Err(AmlError::PrtInvalidSource);
            }
            let old = choose_link(&vm, &link, |irq|
                (LinkIrqClaim::from(irq) == change.before).then_some(0))?;
            let new = choose_link(&vm, &link, |irq|
                (LinkIrqClaim::from(irq) == change.after).then_some(0))?;
            plan.push(LinkAssignment { link, before: old, after: new });
        }
        host.aml_checkpoint()?;
        if !pear_irq_q35_arm() { return Err(AmlError::HostAccessDenied); }
        let mut owner = StagedReservation(None);
        let applied = apply_reserved_link_plan(&mut vm, &plan, &mut owner);
        // Once _SRS can have executed, missing or failed verification is
        // never interpreted as a clean rollback.
        outcome = match owner.0 {
            Some(LinkTransactionOutcome::Committed) => 0,
            Some(LinkTransactionOutcome::RolledBack) => 1,
            _ => 2,
        };
        if outcome == 2 { return Err(AmlError::LinkRestoreFailed); }
        let expected = if outcome == 0 { after } else { before };
        verified.fill(0);
        if verify_claims(&vm, &host, sources, expected, &mut verified).is_err() ||
            verified.iter().any(|v| *v != 1) || host.aml_checkpoint().is_err() {
            // A batch-wide mismatch can be discovered only after the final
            // _SRS. Restore every changed link while the union remains held.
            let mut restored = outcome == 0;
            if restored {
                for item in plan.iter().rev() {
                    restored &= program_link(&mut vm, &item.link, item.before.irq).as_ref()
                        .is_ok_and(|irq| *irq == item.before);
                }
                verified.fill(0);
                restored &= verify_claims(&vm, &host, sources, before, &mut verified).is_ok() &&
                    verified.iter().all(|v| *v == 1) && host.aml_checkpoint().is_ok();
            }
            outcome = if restored { 1 } else { 2 };
            return Err(AmlError::LinkRestoreFailed);
        }
        applied
    })();
    if let Err(e) = result { log(&alloc::format!("Q35 link update: {e:?}")); }
    outcome
}

struct Ich9Pirq(AmlName);
impl Ich9Pirq {
    fn register(&self, region: &OpRegion, offset: usize, width: usize) -> Result<u8, AmlError> {
        if region.parent_device_path != self.0 || region.base != 0x60 ||
            region.length != 12 || width != 1 || !matches!(offset, 8 | 9) {
            log(&alloc::format!("ICH9 PIRQ region denied: {region:?} offset={offset} width={width}"));
            return Err(AmlError::HostAccessDenied);
        }
        Ok(0x60 + offset as u8)
    }

    fn access(reg: u8, write: bool, mut value: u8) -> Result<u8, AmlError> {
        if unsafe { pear_aml_ich9_pirq(reg, write, &mut value) } { Ok(value) }
        else { Err(AmlError::HostAccessDenied) }
    }
}

impl RegionHandler for Ich9Pirq {
    fn read(&self, region: &OpRegion, offset: usize, width: usize) -> Result<u64, AmlError> {
        Self::access(self.register(region, offset, width)?, false, 0).map(u64::from)
    }

    fn write(&self, region: &OpRegion, offset: usize, width: usize, value: u64) -> Result<(), AmlError> {
        if !matches!(value, 5 | 10 | 11) { return Err(AmlError::HostAccessDenied); }
        Self::access(self.register(region, offset, width)?, true, value as u8)?;
        Ok(())
    }
}

fn exercise_ich9(data: &[u8]) -> Result<(), AmlError> {
    let host = Host::default();
    let mut vm = load_namespace(data, &host)?;
    vm.install_region_handler(RegionSpace::PciConfig, Ich9Pirq("\\_SB_.PCI0.SF8_".parse()?));
    let links = ["\\_SB_.LNKE".parse::<AmlName>()?, "\\_SB_.LNKF".parse()?];
    // Q35's fixed APIC inputs for PIRQ E/F are 20/21. These are
    // held throughout, but the writable links only program PIC routing.
    let claims = [LinkIrqClaim { gsi: 20, flags: 7 }, LinkIrqClaim { gsi: 21, flags: 7 }];
    let mut reservation = KernelReservation;
    reservation.begin(&claims, &claims)?;
    let mut restored = true;
    let result = (|| {
        let regs = [0x68, 0x69];
        let original = [Ich9Pirq::access(regs[0], false, 0)?, Ich9Pirq::access(regs[1], false, 0)?];
        let targets = original.map(|byte| if byte & 0xf == 10 { 11 } else { 10 });
        let programmed = (|| {
            for (link, target) in links.iter().zip(targets) {
                program_link(&mut vm, link, target.into())?;
            }
            // Check the entire batch again after the final _SRS, through
            // both firmware _CRS and independent config-space readback.
            for ((link, reg), target) in links.iter().zip(regs).zip(targets) {
                let crs = "_CRS".parse::<AmlName>()?.resolve(link)?;
                if link_irq(&vm.evaluate(crs, vec![])?.as_buffer()?, 0).map(|r| r.0) != Some(target.into())
                    || Ich9Pirq::access(reg, false, 0)? != target {
                    return Err(AmlError::PrtInvalidGsi);
                }
            }
            host.aml_checkpoint()
        })();
        // Save the complete bytes, including the PIC disable bit that _CRS
        // does not describe. Restore even if a firmware method failed.
        for (reg, byte) in regs.into_iter().zip(original).rev() {
            restored &= Ich9Pirq::access(reg, true, byte).is_ok() &&
                Ich9Pirq::access(reg, false, 0) == Ok(byte);
        }
        programmed
    })();
    reservation.finish(if restored { LinkTransactionOutcome::RolledBack }
        else { LinkTransactionOutcome::Quarantine })?;
    if !restored { return Err(AmlError::LinkRestoreFailed); }
    result
}

#[no_mangle]
pub unsafe extern "C" fn pear_vm_ich9_link_fixture(data: *const u8, len: usize) -> bool {
    if data.is_null() || len == 0 || len > 16 * 1024 * 1024 { return false; }
    match exercise_ich9(core::slice::from_raw_parts(data, len)) {
        Ok(()) => { log("ICH9 PIRQ _SRS batch verified by _CRS and PCI readback; original bytes restored"); true }
        Err(e) => { log(&alloc::format!("ICH9 PIRQ _SRS batch failed: {e:?}")); false }
    }
}

struct KernelReservation;
impl LinkReservation for KernelReservation {
    fn begin(&mut self, before: &[LinkIrqClaim], after: &[LinkIrqClaim]) -> Result<(), AmlError> {
        if unsafe { pear_irq_link_begin(before.as_ptr(), before.len(), after.as_ptr(), after.len()) } {
            Ok(())
        } else { Err(AmlError::HostAccessDenied) }
    }
    fn finish(&mut self, outcome: LinkTransactionOutcome) -> Result<(), AmlError> {
        let code = match outcome {
            LinkTransactionOutcome::Committed => 0,
            LinkTransactionOutcome::RolledBack => 1,
            LinkTransactionOutcome::Quarantine => 2,
        };
        if unsafe { pear_irq_link_finish(code) } { Ok(()) }
        else { Err(AmlError::LinkRestoreFailed) }
    }
}

// These small AML definitions have no OperationRegion or external names.
// They exercise the same _PRS/_CRS/_SRS parser as firmware-backed links.
fn package(opcode: &[u8], body: &[u8]) -> Vec<u8> {
    assert!(body.len() < 63);
    let mut result = opcode.to_vec();
    result.push((body.len()+1) as u8);
    result.extend_from_slice(body);
    result
}
fn buffer(name: &[u8;4], bytes: &[u8]) -> Vec<u8> {
    let mut result = vec![0x08];
    result.extend(name);
    let mut data = vec![0x0a, bytes.len() as u8];
    data.extend(bytes);
    result.extend(package(&[0x11], &data));
    result
}

fn exercise() -> Result<(), AmlError> {
    let host = Host::default();
    host.reset();
    let mut vm = Interpreter::new_discovery(host.clone(), 2);
    for (name, other, current) in [(b"LNKA",22,18),(b"LNKB",23,23)] {
        let mut link = name.to_vec();
        link.extend(buffer(b"_PRS", &[0x89,10,0,5,2,18,0,0,0,other,0,0,0,0x79,0]));
        link.extend(buffer(b"_CRS", &[0x89,6,0,5,1,current,0,0,0,0x79,0]));
        link.extend(package(&[0x14], b"_SRS\x01\x9d\x68_CRS"));
        vm.load_table(&package(&[0x5b,0x82], &link))?;
    }
    let a: AmlName = "\\LNKA".parse()?;
    let b: AmlName = "\\LNKB".parse()?;
    let mut sources = [0u8; 4 * 68];
    sources[..5].copy_from_slice(b"\\LNKA");
    sources[68..73].copy_from_slice(b"\\LNKA");
    sources[136..141].copy_from_slice(b"\\LNKB");
    let claims = [LinkIrqClaim { gsi: 18, flags: 3 },
        LinkIrqClaim { gsi: 22, flags: 3 },
        LinkIrqClaim { gsi: 23, flags: 3 }, LinkIrqClaim { gsi: 20, flags: 7 }];
    let mut verified = [0; 4];
    if verify_claims(&vm, &host, &sources, &claims, &mut verified)? != (3,2) ||
        verified != [1,0,1,1] { return Err(AmlError::PrtInvalidGsi); }
    let occupied = choose_link(&vm, &b, |r| (r.irq == 23).then_some(0))?;
    let plan = plan_links(&vm, &[a,b], &[occupied], |_| Some(0))?;
    if plan.len() != 2 { return Err(AmlError::PrtInvalidGsi); }
    // Force the second method to refuse the new assignment. The first
    // assignment must be restored while XNU still holds both sets.
    let last = plan.last().ok_or(AmlError::PrtInvalidSource)?;
    let srs = "_SRS".parse::<AmlName>()?.resolve(&last.link)?;
    let saved = vm.namespace.lock().get(srs.clone())?;
    vm.namespace.lock().insert(srs.clone(),
        Object::native_method(1, |_| Ok(Object::Integer(0).wrap())).wrap())?;
    if apply_reserved_link_plan(&mut vm, &plan, &mut KernelReservation) != Err(AmlError::PrtInvalidGsi) {
        return Err(AmlError::LinkRestoreFailed);
    }
    for item in &plan {
        if choose_link(&vm, &item.link, |_| Some(0))? != item.before {
            return Err(AmlError::LinkRestoreFailed);
        }
    }
    vm.namespace.lock().insert(srs, saved)?;
    apply_reserved_link_plan(&mut vm, &plan, &mut KernelReservation)?;
    for item in &plan {
        if choose_link(&vm, &item.link, |_| Some(0))? != item.after {
            return Err(AmlError::LinkRestoreFailed);
        }
    }
    acpi::Handler::aml_checkpoint(&host)?;
    Ok(())
}

#[no_mangle]
pub extern "C" fn pear_vm_link_fixture() -> bool {
    match exercise() {
        Ok(()) => { log("reserved link fixture: rollback and commit verified"); true }
        Err(e) => { log(&alloc::format!("reserved link fixture failed: {e:?}")); false }
    }
}

// Verify real link resources in a disposable namespace, using the same
// decoder as pearBoot. No writable operation-region owner is installed.
// A readback mismatch cannot be repaired by guessing a different GSI.
fn verify_claims(vm: &Interpreter<Host>, host: &Host, sources: &[u8],
    claims: &[LinkIrqClaim], verified: &mut [u8]) -> Result<(usize,usize), AmlError>
{
    if claims.is_empty() || claims.len() > 256 || sources.len() != claims.len() * 68 ||
        verified.len() != claims.len() { return Err(AmlError::PrtInvalidSource); }
    verified.fill(0);
    // Cache resource readbacks by absolute path and descriptor index.
    // Distinct links can share a GSI, and a single link can feed many pins.
    let mut seen: Vec<(&[u8], Option<(u32,u8)>)> = Vec::new();
    let mut linked = 0;
    let mut matched = 0;
    for (i, record) in sources.chunks_exact(68).enumerate() {
        let len = record[..64].iter().position(|b| *b == 0).ok_or(AmlError::PrtInvalidSource)?;
        if record[len..64].iter().any(|b| *b != 0) { return Err(AmlError::PrtInvalidSource); }
        let index = u32::from_le_bytes(record[64..68].try_into().unwrap()) as usize;
        if len == 0 {
            if index != 0 { return Err(AmlError::PrtInvalidSource); }
            // Fixed direct GSIs have no link object to program.
            verified[i] = u8::from(claims[i].flags == 7);
            continue;
        }
        let path = core::str::from_utf8(&record[..len]).map_err(|_| AmlError::PrtInvalidSource)?;
        let name = path.parse::<AmlName>()?;
        if !name.is_absolute() || !name.is_normal() || name.as_string() != path {
            return Err(AmlError::PrtInvalidSource);
        }
        let actual = if let Some((_, actual)) = seen.iter().find(|(r,_)| *r == record) {
            *actual
        } else {
            let crs = "_CRS".parse::<AmlName>()?.resolve(&name)?;
            let actual = vm.evaluate(crs, vec![]).ok()
                .and_then(|o| o.as_buffer().ok().and_then(|b| link_irq(b, index)));
            // Denied hardware operations or an exhausted budget invalidate
            // the readback instead of fabricating a resource value.
            host.aml_checkpoint()?;
            seen.push((record, actual));
            actual
        };
        linked += 1;
        if actual.is_some_and(|(gsi, flags)| claims[i].gsi == gsi && claims[i].flags == u32::from(flags)) {
            verified[i] = 1;
            matched += 1;
        }
    }
    Ok((linked, matched))
}

#[no_mangle]
pub unsafe extern "C" fn pear_vm_verify_links(data: *const u8, len: usize,
    sources: *const u8, source_len: usize, claims: *const LinkIrqClaim,
    verified: *mut u8, count: usize) -> bool
{
    if data.is_null() || sources.is_null() || claims.is_null() || verified.is_null() ||
        len == 0 || len > 16 * 1024 * 1024 || count == 0 || count > 256 ||
        source_len != count * 68 { return false; }
    let result = (|| {
        let host = Host::default();
        let vm = load_namespace(core::slice::from_raw_parts(data, len), &host)?;
        vm.evaluate_if_present("\\_PIC".parse()?, vec![Object::Integer(1).wrap()])?;
        host.aml_checkpoint()?;
        verify_claims(&vm, &host, core::slice::from_raw_parts(sources, source_len),
            core::slice::from_raw_parts(claims, count), core::slice::from_raw_parts_mut(verified, count))
    })();
    match result {
        Ok((linked, matched)) => {
            log(&alloc::format!("firmware link readback verified {matched}/{linked} linked routes"));
            true
        }
        Err(e) => { log(&alloc::format!("firmware link readback failed: {e:?}")); false }
    }
}
