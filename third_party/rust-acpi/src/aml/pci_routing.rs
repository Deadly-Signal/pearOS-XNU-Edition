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
pub fn choose_link<H: Handler>(vm: &Interpreter<H>, link: &AmlName,
    mut cost: impl FnMut(&IrqDescriptor) -> Option<u32>) -> Result<IrqDescriptor, AmlError> {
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
    let current = vm.evaluate(child("_CRS")?, vec![])?;
    let current = resource::resource_descriptor_list(current).ok().and_then(|resources| {
        match resources.as_slice() { [Resource::Irq(irq)] => Some(irq.clone()), _ => None }
    });
    let mut best = None;
    for candidate in candidates {
        let resources = resource::resource_descriptor_list(Object::Buffer(candidate).wrap())?;
        let [Resource::Irq(irq)] = resources.as_slice() else { return Err(AmlError::UnexpectedResourceType); };
        if !irq.is_consumer || irq.trigger != InterruptTrigger::Level { continue; }
        if let Some(score) = cost(irq) {
            let key = (current.as_ref() != Some(irq), score, irq.irq);
            if best.as_ref().is_none_or(|(old, _)| key < *old) { best = Some((key, irq.clone())); }
        }
    }
    best.map(|(_, irq)| irq).ok_or(AmlError::PrtInvalidGsi)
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
