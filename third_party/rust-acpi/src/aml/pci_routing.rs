use crate::aml::{
    AmlError,
    Handler,
    Interpreter,
    Operation,
    namespace::AmlName,
    object::Object,
    resource::{self, InterruptPolarity, InterruptTrigger, Resource},
};
use alloc::{vec, vec::Vec};
use bit_field::BitField;
use core::str::FromStr;

pub use crate::aml::resource::IrqDescriptor;

/// Read candidate single-IRQ templates from _PRS, preserving firmware flags.
/// A caller-provided policy rejects reserved GSIs, incompatible sharing,
/// missing controller coverage and any other host-owned restriction.
/// Keep the existing route if it is usable, otherwise choose the lowest
/// policy cost (and GSI as a deterministic tie-breaker). No _SRS runs here.
fn link_candidates<H: Handler>(vm: &Interpreter<H>, link: &AmlName)
    -> Result<Vec<IrqDescriptor>, AmlError> {
    let child = |name: &str| AmlName::from_str(name)?.resolve(link);
    let possible = vm.evaluate(child("_PRS")?, vec![])?;
    let bytes = possible.as_buffer()?;
    let [descriptor @ .., 0x79, checksum] = &bytes[..] else {
        return Err(AmlError::InvalidResourceDescriptor);
    };
    if *checksum != 0 && bytes.iter().fold(0u8, |a, b| a.wrapping_add(*b)) != 0 {
        return Err(AmlError::InvalidResourceDescriptor);
    }
    let candidates: Vec<Vec<u8>> = match descriptor {
        [0x23, lo, hi, flags] if flags & 0xc6 == 0 => {
            let mask = u16::from_le_bytes([*lo, *hi]);
            (0..16).filter(|gsi| mask & (1 << gsi) != 0).map(|gsi| {
                let [lo, hi] = (1u16 << gsi).to_le_bytes();
                vec![0x23, lo, hi, *flags, 0x79, 0]
            }).collect()
        }
        [0x89, lo, hi, flags, count, list @ ..] if flags & 0xe1 == 1 &&
            usize::from(u16::from_le_bytes([*lo, *hi])) == list.len() + 2 &&
            list.len() == usize::from(*count) * 4 => {
            list.chunks_exact(4).map(|irq| {
                let mut result = vec![0x89, 6, 0, *flags, 1];
                result.extend_from_slice(irq);
                result.extend([0x79, 0]);
                result
            }).collect()
        }
        _ => return Err(AmlError::InvalidResourceDescriptor),
    };
    let mut result = Vec::new();
    for candidate in candidates {
        let resources = resource::resource_descriptor_list(Object::Buffer(candidate).wrap())?;
        let [Resource::Irq(irq)] = resources.as_slice() else { return Err(AmlError::UnexpectedResourceType); };
        if irq.is_consumer && irq.trigger == InterruptTrigger::Level && !result.contains(irq) {
            result.push(irq.clone());
        }
    }
    Ok(result)
}

fn current_link<H: Handler>(vm: &Interpreter<H>, link: &AmlName) -> Result<IrqDescriptor, AmlError> {
    let path = AmlName::from_str("_CRS")?.resolve(link)?;
    let resources = resource::resource_descriptor_list(vm.evaluate(path, vec![])?)?;
    match resources.as_slice() {
        [Resource::Irq(irq)] if irq.is_consumer => Ok(irq.clone()),
        _ => Err(AmlError::UnexpectedResourceType),
    }
}

pub fn choose_link<H: Handler>(vm: &Interpreter<H>, link: &AmlName,
    mut cost: impl FnMut(&IrqDescriptor) -> Option<u32>) -> Result<IrqDescriptor, AmlError> {
    let candidates = link_candidates(vm, link)?;
    let current = current_link(vm, link).ok();
    candidates.into_iter().filter_map(|irq| {
        cost(&irq).map(|score| ((current.as_ref() != Some(&irq), score, irq.irq), irq))
    }).min_by_key(|(key, _)| *key).map(|(_, irq)| irq).ok_or(AmlError::PrtInvalidGsi)
}

#[derive(Debug, Clone)]
pub struct LinkAssignment {
    pub link: AmlName,
    pub before: IrqDescriptor,
    pub after: IrqDescriptor,
}

fn compatible(a: &IrqDescriptor, b: &IrqDescriptor) -> bool {
    a.irq != b.irq || (a.is_shared && b.is_shared &&
        a.trigger == InterruptTrigger::Level && b.trigger == a.trigger &&
        a.polarity == b.polarity)
}

/// Plan all distinct links together. The host supplies its occupied GSIs
/// and a policy which rejects unsupported/reserved controller routes.
/// Every current assignment must be advertised so rollback is possible.
/// Most-constrained-first, bounded backtracking avoids greedy starvation.
pub fn plan_links<H: Handler>(vm: &Interpreter<H>, links: &[AmlName],
    occupied: &[IrqDescriptor], mut cost: impl FnMut(&IrqDescriptor) -> Option<u32>)
    -> Result<Vec<LinkAssignment>, AmlError>
{
    if links.len() > 64 || occupied.len() > 1024 { return Err(AmlError::ExecutionLimit); }
    let mut choices = Vec::new();
    for (i, link) in links.iter().enumerate() {
        if links[..i].contains(link) { return Err(AmlError::PrtInvalidSource); }
        let before = current_link(vm, link)?;
        let candidates = link_candidates(vm, link)?;
        if !candidates.contains(&before) { return Err(AmlError::PrtInvalidGsi); }
        let mut allowed: Vec<_> = candidates.into_iter().filter_map(|irq| {
            if !occupied.iter().all(|o| compatible(o, &irq)) { return None; }
            cost(&irq).map(|score| ((irq != before, score, irq.irq), irq))
        }).collect();
        allowed.sort_by_key(|(key, _)| *key);
        if allowed.is_empty() { return Err(AmlError::PrtInvalidGsi); }
        choices.push((link.clone(), before, allowed.into_iter().map(|(_, irq)| irq).collect::<Vec<_>>()));
    }
    choices.sort_by_key(|(_, _, allowed)| allowed.len());
    fn search(choices: &[(AmlName, IrqDescriptor, Vec<IrqDescriptor>)],
        plan: &mut Vec<LinkAssignment>, budget: &mut usize) -> Result<bool, AmlError> {
        let Some((link, before, allowed)) = choices.first() else { return Ok(true); };
        for after in allowed {
            *budget = budget.checked_sub(1).ok_or(AmlError::ExecutionLimit)?;
            if !plan.iter().all(|a| compatible(&a.after, after)) { continue; }
            plan.push(LinkAssignment { link: link.clone(), before: before.clone(), after: after.clone() });
            if search(&choices[1..], plan, budget)? { return Ok(true); }
            plan.pop();
        }
        Ok(false)
    }
    let mut plan = Vec::new();
    if !search(&choices, &mut plan, &mut 100_000)? { return Err(AmlError::PrtInvalidGsi); }
    Ok(plan)
}

/// Apply a previously planned set while the OS owns and masks all old/new
/// routes. No hardware reservation is implied by this API: the caller
/// must keep its allocation transaction exclusive until success or rollback.
/// On failure restore every earlier link in reverse order. Any failed
/// restore is a fatal ownership error; the caller must leave routes masked.
pub fn apply_link_plan<H: Handler>(vm: &mut Interpreter<H>, plan: &[LinkAssignment])
    -> Result<(), AmlError>
{
    if plan.len() > 64 { return Err(AmlError::ExecutionLimit); }
    for (i, item) in plan.iter().enumerate() {
        if plan[..i].iter().any(|p| p.link == item.link || !compatible(&p.after, &item.after)) ||
            current_link(vm, &item.link)? != item.before {
            return Err(AmlError::PrtInvalidGsi);
        }
        let candidates = link_candidates(vm, &item.link)?;
        if !candidates.contains(&item.before) || !candidates.contains(&item.after) {
            return Err(AmlError::PrtInvalidGsi);
        }
    }
    for (i, item) in plan.iter().enumerate() {
        let result = program_link(vm, &item.link, item.after.irq);
        if result.as_ref().is_ok_and(|irq| *irq == item.after) { continue; }
        // program_link restores the failing link on a failed _SRS. If the
        // result differed, explicitly restore it as well. Never claim
        // success if even one of the earlier links cannot be restored.
        let mut restored = result.as_ref().err() != Some(&AmlError::LinkRestoreFailed);
        if result.is_ok() {
            restored &= program_link(vm, &item.link, item.before.irq).as_ref()
                .is_ok_and(|irq| *irq == item.before);
        }
        for previous in plan[..i].iter().rev() {
            restored &= program_link(vm, &previous.link, previous.before.irq).as_ref()
                .is_ok_and(|irq| *irq == previous.before);
        }
        return Err(if restored { result.err().unwrap_or(AmlError::PrtInvalidGsi) }
            else { AmlError::LinkRestoreFailed });
    }
    Ok(())
}

/// Electrical routing metadata shared with the kernel reservation owner.
/// The old/new union must stay masked and exclusively reserved throughout
/// the transaction, including rollback. No AML is evaluated by the owner.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(C)]
pub struct LinkIrqClaim {
    pub gsi: u32,
    pub flags: u32,
}
impl From<&IrqDescriptor> for LinkIrqClaim {
    fn from(irq: &IrqDescriptor) -> Self {
        Self { gsi: irq.irq, flags:
            u32::from(irq.trigger == InterruptTrigger::Level) |
            (u32::from(irq.polarity == InterruptPolarity::ActiveLow) << 1) |
            (u32::from(irq.is_shared) << 2) }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LinkTransactionOutcome {
    Committed,
    RolledBack,
    Quarantine,
}

/// Kernel-facing transaction boundary. The owner must verify every affected
/// source is quiescent, atomically hold the union of old/new GSIs, and keep
/// conflicting allocations blocked until finish. If publication fails or
/// rollback is uncertain it must retain a quarantined reservation.
pub trait LinkReservation {
    fn begin(&mut self, before: &[LinkIrqClaim], after: &[LinkIrqClaim]) -> Result<(), AmlError>;
    fn finish(&mut self, outcome: LinkTransactionOutcome) -> Result<(), AmlError>;
}

pub fn apply_reserved_link_plan<H: Handler>(
    vm: &mut Interpreter<H>, plan: &[LinkAssignment], owner: &mut impl LinkReservation,
) -> Result<(), AmlError> {
    if plan.is_empty() || plan.len() > 64 { return Err(AmlError::ExecutionLimit); }
    let before: Vec<_> = plan.iter().map(|a| LinkIrqClaim::from(&a.before)).collect();
    let after: Vec<_> = plan.iter().map(|a| LinkIrqClaim::from(&a.after)).collect();
    if before.iter().chain(&after).any(|r| r.flags & 1 == 0) {
        return Err(AmlError::PrtInvalidGsi);
    }
    owner.begin(&before, &after)?;
    let mut result = apply_link_plan(vm, plan);
    // Read back the entire group, not just the last link. A later _SRS
    // method can affect an earlier link through shared chipset registers.
    let verify = |vm: &Interpreter<H>, after: bool| {
        plan.iter().all(|a| current_link(vm, &a.link).as_ref().is_ok_and(|irq|
            irq == if after { &a.after } else { &a.before }))
    };
    if result.is_ok() && !verify(vm, true) {
        // All individual calls succeeded but their combined result did
        // not. Keep both sets held and restore in reverse order.
        let mut restored = true;
        for item in plan.iter().rev() {
            restored &= program_link(vm, &item.link, item.before.irq).as_ref()
                .is_ok_and(|irq| *irq == item.before);
        }
        result = Err(if restored { AmlError::PrtInvalidGsi } else { AmlError::LinkRestoreFailed });
    }
    let expected_after = result.is_ok();
    let verified = verify(vm, expected_after);
    let outcome = if !verified || result.as_ref().err() == Some(&AmlError::LinkRestoreFailed) {
        LinkTransactionOutcome::Quarantine
    } else if expected_after { LinkTransactionOutcome::Committed }
    else { LinkTransactionOutcome::RolledBack };
    owner.finish(outcome).map_err(|_| AmlError::LinkRestoreFailed)?;
    if outcome == LinkTransactionOutcome::Quarantine { return Err(AmlError::LinkRestoreFailed); }
    result
}

/// Program a single-resource PCI interrupt link. The caller owns the route,
/// has masked its users and has reserved `gsi` with the interrupt controller.
/// Discovery never calls this OS-side operation.
pub fn program_link<H: Handler>(
    vm: &mut Interpreter<H>, link: &AmlName, gsi: u32,
) -> Result<IrqDescriptor, AmlError> {
    let child = |name: &str| AmlName::from_str(name)?.resolve(link);
    let crs = child("_CRS")?;
    let srs = child("_SRS")?;
    let method = vm.namespace.lock().get(srs.clone())?;
    match &*method {
        Object::Method { flags, .. } | Object::NativeMethod { flags, .. } if flags.arg_count() == 1 => (),
        _ => return Err(AmlError::PrtInvalidSource),
    }
    let previous = vm.evaluate(crs.clone(), vec![])?.as_buffer()?.to_vec();
    let decode = |bytes: &[u8]| {
        let resources = resource::resource_descriptor_list(Object::Buffer(bytes.to_vec()).wrap())?;
        match &resources[..] {
            [Resource::Irq(irq)] if irq.is_consumer => Ok(irq.clone()),
            _ => Err(AmlError::UnexpectedResourceType),
        }
    };
    let old = decode(&previous)?;
    let possible = vm.evaluate(child("_PRS")?, vec![])?;
    let bytes = possible.as_buffer()?;
    let [descriptor @ .., 0x79, checksum] = &bytes[..] else {
        return Err(AmlError::InvalidResourceDescriptor);
    };
    if *checksum != 0 && bytes.iter().fold(0u8, |a, b| a.wrapping_add(*b)) != 0 {
        return Err(AmlError::InvalidResourceDescriptor);
    }
    // Only unambiguous lists are supported. Do not discard dependent
    // functions, vendor resources or an extended resource source.
    let mut selected = match descriptor {
        [0x23, lo, hi, flags] if gsi < 16 && flags & 0xc6 == 0 &&
            u16::from_le_bytes([*lo, *hi]) & (1 << gsi) != 0 => {
            let [lo, hi] = (1u16 << gsi).to_le_bytes();
            vec![0x23, lo, hi, *flags]
        }
        [0x89, lo, hi, flags, count, list @ ..] if flags & 0xe1 == 1 &&
            usize::from(u16::from_le_bytes([*lo, *hi])) == list.len() + 2 &&
            list.len() == usize::from(*count) * 4 &&
            list.chunks_exact(4).any(|irq| irq == gsi.to_le_bytes()) => {
            let mut result = vec![0x89, 6, 0, *flags, 1];
            result.extend(gsi.to_le_bytes());
            result
        }
        _ => return Err(AmlError::PrtInvalidGsi),
    };
    selected.push(0x79);
    selected.push(selected.iter().fold(0u8, |a, b| a.wrapping_sub(*b)));
    let expected = decode(&selected)?;
    if old == expected { return Ok(old); }
    let apply = |template: Vec<u8>, expected: &IrqDescriptor| {
        vm.evaluate(srs.clone(), vec![Object::Buffer(template).wrap()])?;
        let actual = vm.evaluate(crs.clone(), vec![])?;
        if decode(&actual.as_buffer()?)? != *expected {
            return Err(AmlError::PrtInvalidGsi);
        }
        Ok(())
    };
    if let Err(error) = apply(selected, &expected) {
        // A failing method may already have changed the hardware.
        apply(previous, &old).map_err(|_| AmlError::LinkRestoreFailed)?;
        return Err(error);
    }
    Ok(expected)
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Pin {
    IntA,
    IntB,
    IntC,
    IntD,
}

#[derive(Debug)]
pub enum PciRouteType {
    /// The interrupt is hard-coded to a specific GSI
    Gsi(u32),

    /// The interrupt is linked to a link object. This object will have `_PRS`, `_CRS` fields and a `_SRS` method
    /// that can be used to allocate the interrupt. Note that some platforms (e.g. QEMU's q35 chipset) use link
    /// objects but do not support changing the interrupt that it's linked to (i.e. `_SRS` doesn't do anything).
    /*
     * The actual object itself will just be a `Device`, and we need paths to its children objects to do
     * anything useful, so we just store the resolved name here.
     */
    LinkObject(AmlName),
}

#[derive(Debug)]
pub struct PciRoute {
    device: u16,
    function: u16,
    pin: Pin,
    route_type: PciRouteType,
}

/// A `PciRoutingTable` is used to interpret the data in a `_PRT` object, which provides a mapping
/// from PCI interrupt pins to the inputs of the interrupt controller. One of these objects must be
/// present under each PCI root bridge, and consists of a package of packages, each of which describes the
/// mapping of a single PCI interrupt pin.
#[derive(Debug)]
pub struct PciRoutingTable {
    entries: Vec<PciRoute>,
}

impl PciRoutingTable {
    /// Construct a `PciRoutingTable` from a path to a `_PRT` object. Returns
    /// `AmlError::InvalidOperationOnObject` if the value passed is not a package, or if any of the
    /// values within it are not packages. Returns the various `AmlError::Prt*` errors if the
    /// internal structure of the entries is invalid.
    pub fn from_prt_path(
        prt_path: AmlName,
        interpreter: &Interpreter<impl Handler>,
    ) -> Result<PciRoutingTable, AmlError> {
        let mut entries = Vec::new();

        let prt = interpreter.evaluate(prt_path.clone(), vec![])?;

        if let Object::Package(ref inner_values) = *prt {
            for value in inner_values {
                if let Object::Package(ref pin_package) = **value {
                    /*
                     * Each inner package has the following structure:
                     *   | Field      | Type      | Description                                               |
                     *   | -----------|-----------|-----------------------------------------------------------|
                     *   | Address    | Dword     | Address of the device. Same format as _ADR objects (high  |
                     *   |            |           | word = #device, low word = #function)                     |
                     *   | -----------|-----------|-----------------------------------------------------------|
                     *   | Pin        | Byte      | The PCI pin (0 = INTA, 1 = INTB, 2 = INTC, 3 = INTD)      |
                     *   | -----------|-----------|-----------------------------------------------------------|
                     *   | Source     | Byte or   | Name of the device that allocates the interrupt to which  |
                     *   |            | NamePath  | the above pin is connected. Can be fully qualified,       |
                     *   |            |           | relative, or a simple NameSeg that utilizes namespace     |
                     *   |            |           | search rules. Instead, if this is a byte value of 0, the  |
                     *   |            |           | interrupt is allocated out of the GSI pool, and Source    |
                     *   |            |           | Index should be utilised.                                 |
                     *   | -----------|-----------|-----------------------------------------------------------|
                     *   | Source     | Dword     | Index that indicates which resource descriptor in the     |
                     *   | Index      |           | resource template of the device pointed to in the Source  |
                     *   |            |           | field this interrupt is allocated from. If the Source     |
                     *   |            |           | is zero, then this field is the GSI number to which the   |
                     *   |            |           | pin is connected.                                         |
                     *   | -----------|-----------|-----------------------------------------------------------|
                     */
                    if pin_package.len() != 4 { return Err(AmlError::PrtInvalidSource); }
                    let Object::Integer(address) = *pin_package[0] else {
                        return Err(AmlError::PrtInvalidAddress);
                    };
                    let device = address.get_bits(16..32).try_into().map_err(|_| AmlError::PrtInvalidAddress)?;
                    let function = address.get_bits(0..16).try_into().map_err(|_| AmlError::PrtInvalidAddress)?;
                    if address > u32::MAX as u64 || device >= 32 || (function >= 8 && function != 0xffff) {
                        return Err(AmlError::PrtInvalidAddress);
                    }
                    let pin = match *pin_package[1] {
                        Object::Integer(0) => Pin::IntA,
                        Object::Integer(1) => Pin::IntB,
                        Object::Integer(2) => Pin::IntC,
                        Object::Integer(3) => Pin::IntD,
                        _ => return Err(AmlError::PrtInvalidPin),
                    };

                    match *pin_package[2] {
                        Object::Integer(0) => {
                            /*
                             * The Source Index field contains the GSI number that this interrupt is attached
                             * to.
                             */
                            let Object::Integer(gsi) = *pin_package[3] else {
                                return Err(AmlError::PrtInvalidGsi);
                            };
                            entries.push(PciRoute {
                                device,
                                function,
                                pin,
                                route_type: PciRouteType::Gsi(gsi.try_into().map_err(|_| AmlError::PrtInvalidGsi)?),
                            });
                        }
                        Object::String(ref name) => {
                            // route() handles exactly one IRQ resource.
                            if !matches!(*pin_package[3], Object::Integer(0)) {
                                return Err(AmlError::PrtInvalidSource);
                            }
                            let link_object_name = interpreter
                                .namespace
                                .lock()
                                .search_for_level(&AmlName::from_str(name)?, &prt_path.parent()?)?;
                            entries.push(PciRoute {
                                device,
                                function,
                                pin,
                                route_type: PciRouteType::LinkObject(link_object_name),
                            });
                        }
                        _ => return Err(AmlError::PrtInvalidSource),
                    }
                } else {
                    return Err(AmlError::InvalidOperationOnObject { op: Operation::DecodePrt, typ: value.typ() });
                }
            }

            // Duplicate keys are ambiguous, even if one happens to be first.
            for (i, entry) in entries.iter().enumerate() {
                if entries[..i].iter().any(|other| other.device == entry.device &&
                    other.function == entry.function && other.pin == entry.pin) {
                    return Err(AmlError::PrtInvalidSource);
                }
            }
            Ok(PciRoutingTable { entries })
        } else {
            Err(AmlError::InvalidOperationOnObject { op: Operation::DecodePrt, typ: prt.typ() })
        }
    }

    /// Get the interrupt input that a given PCI interrupt pin is wired to. Returns `AmlError::PrtNoEntry` if the
    /// PRT doesn't contain an entry for the given address + pin.
    pub fn route(
        &self,
        device: u16,
        function: u16,
        pin: Pin,
        interpreter: &Interpreter<impl Handler>,
    ) -> Result<IrqDescriptor, AmlError> {
        let entry = self
            .entries
            .iter()
            .filter(|entry| entry.device == device && entry.pin == pin &&
                (entry.function == 0xffff || entry.function == function))
            .min_by_key(|entry| entry.function != function)
            .ok_or(AmlError::PrtNoEntry)?;

        match entry.route_type {
            PciRouteType::Gsi(gsi) => Ok(IrqDescriptor {
                is_consumer: true,
                trigger: InterruptTrigger::Level,
                polarity: InterruptPolarity::ActiveLow,
                is_shared: true,
                is_wake_capable: false,
                irq: gsi,
            }),
            PciRouteType::LinkObject(ref name) => {
                let path = AmlName::from_str("_CRS").unwrap().resolve(name)?;
                let link_crs = interpreter.evaluate(path, vec![])?;

                let resources = resource::resource_descriptor_list(link_crs)?;
                match resources.as_slice() {
                    [Resource::Irq(descriptor)] => Ok(descriptor.clone()),
                    _ => Err(AmlError::UnexpectedResourceType),
                }
            }
        }
    }
}
