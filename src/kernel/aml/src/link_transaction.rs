// SPDX-License-Identifier: MIT
//! Opt-in kernel regression for the real IRQ reservation boundary.
//! The interpreter owns an isolated namespace containing only synthetic
//! link methods. No physical region handler is installed.
use super::{Host, log, load_namespace, irq_resource::link_irq};
use acpi::Handler;
use acpi::aml::{AmlError, Interpreter, namespace::AmlName, object::Object,
    pci_routing::{apply_reserved_link_plan, choose_link, plan_links,
        LinkIrqClaim, LinkReservation, LinkTransactionOutcome}};
use alloc::{vec, vec::Vec};

extern "C" {
    fn pear_irq_link_begin(before: *const LinkIrqClaim, old_count: usize,
        after: *const LinkIrqClaim, new_count: usize) -> bool;
    fn pear_irq_link_finish(outcome: u32) -> bool;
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
