// SPDX-License-Identifier: MIT
//! Discover an exclusive byte-wide EC, and provide bounded transactions.
//! The OS must claim the ports and event source before installing the owner.
use super::{AmlError, Handler, Interpreter, namespace::{AmlName, NamespaceLevelKind},
    object::Object, op_region::{OpRegion, RegionHandler}, resource::{self, Resource}};
use alloc::{sync::Arc, vec, vec::Vec};
use core::{str::FromStr, sync::atomic::{AtomicBool, AtomicUsize, Ordering}};

#[derive(Debug, Clone, PartialEq)]
pub struct EcDescription {
    pub path: AmlName,
    pub data: u16,
    pub command: u16,
    pub gpe: u8,
}

/// Discover one active EC with fixed I/O resources and a global GPE number.
/// Firmware-shared controllers (_GLK) and ambiguous devices require further
/// platform arbitration; do not assume conventional port addresses.
pub fn discover_ec<H: Handler>(vm: &Interpreter<H>) -> Result<Option<EcDescription>, AmlError> {
    let mut devices = Vec::new();
    vm.namespace.lock().traverse(|path, level| {
        if level.kind == NamespaceLevelKind::Device { devices.push(path.clone()); }
        Ok(true)
    })?;
    let mut found = None;
    for path in devices {
        let child = |name: &str| AmlName::from_str(name)?.resolve(&path);
        // Do not run arbitrary non-EC device _STA methods.
        // This first owner accepts static identities only; arbitrary _HID
        // methods can depend on devices which have not been initialized.
        let Ok(hid) = vm.namespace.lock().get(child("_HID")?) else { continue; };
        if !matches!(&*hid, Object::Integer(0x090cd041)) &&
            !matches!(&*hid, Object::String(s) if s == "PNP0C09") { continue; }
        if let Some(sta) = vm.evaluate_if_present(child("_STA")?, vec![])? {
            if sta.as_integer()? & 3 != 3 { continue; }
        }
        if vm.evaluate_if_present(child("_GLK")?, vec![])?.map(|v| v.as_integer())
            .transpose()?.unwrap_or(0) != 0 { return Err(AmlError::HostAccessDenied); }
        let resources = resource::resource_descriptor_list(vm.evaluate(child("_CRS")?, vec![])?)?;
        let [Resource::IOPort(data), Resource::IOPort(command)] = resources.as_slice()
            else { return Err(AmlError::UnexpectedResourceType); };
        let port = |r: &resource::IOPortDescriptor| {
            let (lo, hi) = r.memory_range;
            if lo == 0 || lo != hi || r.range_length != 1 ||
                (!r.decodes_full_address && lo > 0x3ff) { return Err(AmlError::InvalidResourceDescriptor); }
            Ok(lo)
        };
        let (data, command) = (port(data)?, port(command)?);
        let gpe = u8::try_from(vm.evaluate(child("_GPE")?, vec![])?.as_integer()?)
            .map_err(|_| AmlError::InvalidEventMethod)?;
        if data == command || found.is_some() { return Err(AmlError::InvalidResourceDescriptor); }
        found = Some(EcDescription { path, data, command, gpe });
    }
    Ok(found)
}

pub trait EcIo: Send + Sync {
    fn read(&self, port: u16) -> Result<u8, AmlError>;
    fn write(&self, port: u16, value: u8) -> Result<(), AmlError>;
    fn pause(&self);
}

pub struct EcController<I> {
    pub description: EcDescription,
    io: I,
    polls: usize,
    owned: AtomicBool,
    offline: AtomicBool,
    remaining_transactions: AtomicUsize,
    reserved: Vec<(u8, u8)>,
}

struct Guard<'a>(&'a AtomicBool);
impl Drop for Guard<'_> {
    fn drop(&mut self) { self.0.store(false, Ordering::Release); }
}

impl<I: EcIo> EcController<I> {
    pub fn new(description: EcDescription, io: I, polls: usize) -> Self {
        Self { description, io, polls, owned: AtomicBool::new(false), offline: AtomicBool::new(false),
            remaining_transactions: AtomicUsize::new(128), reserved: Vec::new() }
    }
    /// Reserve SMBus host registers before publishing the EC region owner.
    pub fn reserve_smbus(mut self, hosts: &[SmbusDescription]) -> Self {
        self.reserved = hosts.iter().map(|h| (h.base, h.base + 39)).collect();
        self
    }
    /// The serialized host worker replenishes the budget at an event boundary.
    pub fn begin_event(&self) { self.remaining_transactions.store(128, Ordering::Release); }

    fn wait(&self, remaining: &mut usize, reply: bool) -> Result<u8, AmlError> {
        while *remaining != 0 {
            *remaining -= 1;
            let status = self.io.read(self.description.command)?;
            if !reply && status & 1 != 0 { return Err(AmlError::EcUnexpectedOutput); }
            if status & 2 == 0 && (!reply || status & 1 != 0) { return Ok(status); }
            if *remaining != 0 { self.io.pause(); }
        }
        Err(AmlError::EcTimeout)
    }
    fn transact(&self, op: u8, address: u8, value: u8) -> Result<u8, AmlError> {
        if self.owned.compare_exchange(false, true, Ordering::Acquire, Ordering::Relaxed).is_err() {
            return Err(AmlError::TableBusy);
        }
        let _guard = Guard(&self.owned);
        self.transact_owned(op, address, value)
    }
    // Only called under the complete EC transaction guard.
    fn transact_owned(&self, op: u8, address: u8, value: u8) -> Result<u8, AmlError> {
        if self.offline.load(Ordering::Acquire) { return Err(AmlError::EcOffline); }
        self.remaining_transactions.fetch_update(Ordering::AcqRel, Ordering::Acquire,
            |n| n.checked_sub(1)).map_err(|_| AmlError::ExecutionLimit)?;
        let mut remaining = self.polls;
        let status = self.wait(&mut remaining, false)?;
        if op == 0x84 && status & 0x20 == 0 { return Ok(0); }
        let result = (|| {
            self.io.write(self.description.command, op)?;
            if op != 0x84 {
                self.wait(&mut remaining, false)?;
                self.io.write(self.description.data, address)?;
            }
            if op == 0x81 {
                self.wait(&mut remaining, false)?;
                self.io.write(self.description.data, value)?;
            }
            self.wait(&mut remaining, op != 0x81)?;
            if op == 0x81 { Ok(0) } else { self.io.read(self.description.data) }
        })();
        // A late EC response cannot be confused with a fresh transaction.
        if result.is_err() { self.offline.store(true, Ordering::Release); }
        result
    }
    pub fn read_byte(&self, address: u8) -> Result<u8, AmlError> { self.transact(0x80, address, 0) }
    pub fn write_byte(&self, address: u8, value: u8) -> Result<(), AmlError> {
        self.transact(0x81, address, value).map(|_| ())
    }
    pub fn query(&self) -> Result<u8, AmlError> { self.transact(0x84, 0, 0) }
    fn address(&self, region: &OpRegion, offset: usize, width: usize) -> Result<u8, AmlError> {
        if region.space != crate::aml::RegionSpace::EmbeddedControl { return Err(AmlError::HostAccessDenied); }
        // This owner does not claim unrelated EmbeddedControl regions.
        let mut scope = region.parent_device_path.clone();
        while scope != self.description.path { scope = scope.parent().map_err(|_| AmlError::HostAccessDenied)?; }
        if width != 1 || offset as u64 >= region.length { return Err(AmlError::InvalidFieldFlags); }
        let address = region.base.checked_add(offset as u64).and_then(|a| u8::try_from(a).ok())
            .ok_or(AmlError::IndexOutOfBounds)?;
        if self.reserved.iter().any(|&(lo, hi)| (lo..=hi).contains(&address)) {
            return Err(AmlError::HostAccessDenied);
        }
        Ok(address)
    }
}

impl<I: EcIo> RegionHandler for EcController<I> {
    fn read(&self, region: &OpRegion, offset: usize, width: usize) -> Result<u64, AmlError> {
        self.read_byte(self.address(region, offset, width)?).map(u64::from)
    }
    fn write(&self, region: &OpRegion, offset: usize, width: usize, value: u64) -> Result<(), AmlError> {
        self.write_byte(self.address(region, offset, width)?, u8::try_from(value).map_err(|_| AmlError::IndexOutOfBounds)?)
    }
}

#[derive(Debug, Clone)]
pub struct SmbusDescription {
    pub path: AmlName,
    base: u8,
    pub query: u8,
}

/// Only EC-nested, exclusive controllers with nonoverlapping register blocks.
pub fn discover_smbus<H: Handler>(vm: &Interpreter<H>, ec: &EcDescription)
    -> Result<Vec<SmbusDescription>, AmlError>
{
    let mut devices = Vec::new();
    vm.namespace.lock().traverse(|path, level| {
        if level.kind == NamespaceLevelKind::Device && path.parent().ok().as_ref() == Some(&ec.path) {
            devices.push(path.clone());
        }
        Ok(true)
    })?;
    let mut hosts: Vec<SmbusDescription> = Vec::new();
    for path in devices {
        let child = |name: &str| AmlName::from_str(name)?.resolve(&path);
        let Ok(hid) = vm.namespace.lock().get(child("_HID")?) else { continue; };
        if !matches!(&*hid, Object::String(s) if s == "ACPI0001" || s == "ACPI0005") { continue; }
        if let Some(sta) = vm.evaluate_if_present(child("_STA")?, vec![])? {
            if sta.as_integer()? & 3 != 3 { continue; }
        }
        if vm.evaluate_if_present(child("_GLK")?, vec![])?.map(|v| v.as_integer())
            .transpose()?.unwrap_or(0) != 0 { return Err(AmlError::HostAccessDenied); }
        let info = u16::try_from(vm.evaluate(child("_EC")?, vec![])?.as_integer()?)
            .map_err(|_| AmlError::InvalidResourceDescriptor)?;
        let (base, query) = ((info >> 8) as u8, info as u8);
        if base > 216 || query == 0 || hosts.iter().any(|h|
            h.query == query || u16::from(base) < u16::from(h.base) + 40 &&
            u16::from(h.base) < u16::from(base) + 40) {
            return Err(AmlError::InvalidResourceDescriptor);
        }
        hosts.push(SmbusDescription { path, base, query });
    }
    Ok(hosts)
}

pub fn valid_smbus_attribute(attribute: u8) -> bool {
    matches!(attribute & 0x7f, 2 | 4 | 6 | 8 | 10 | 12 | 13) &&
        (attribute & 0x80 == 0 || attribute & 0x7f != 2)
}

pub struct SmbusOwner<I> {
    ec: Arc<EcController<I>>,
    hosts: Vec<SmbusDescription>,
    polls: usize,
}

impl<I: EcIo> SmbusOwner<I> {
    pub fn new(ec: Arc<EcController<I>>, hosts: Vec<SmbusDescription>, polls: usize) -> Self {
        Self { ec, hosts, polls }
    }

    fn transfer(&self, host: &SmbusDescription, slave: u8, command: u8,
        attribute: u8, write: bool, input: [u8; 34]) -> Result<[u8; 34], AmlError>
    {
        if !valid_smbus_attribute(attribute) || self.polls == 0 {
            return Err(AmlError::InvalidFieldFlags);
        }
        let kind = attribute & 0x7f;
        // The first two protocols carry no virtual command; process calls
        // are bidirectional stores only. Length applies only to block data.
        let (send, receive, wire) = match (kind, write) {
            (2, w) => (0, 0, if w { 2 } else { 3 }),
            (4, true) => (1, 0, 4),
            (4, false) => (0, 1, 5),
            (6, true) => (1, 0, 6),
            (6, false) => (0, 1, 7),
            (8, true) => (2, 0, 8),
            (8, false) => (0, 2, 9),
            (10, true) if (1..=32).contains(&input[1]) => (input[1] as usize, 0, 10),
            (10, false) => (0, 32, 11),
            (12, true) => (2, 2, 12),
            (13, true) if (1..=31).contains(&input[1]) => (input[1] as usize, 32, 13),
            _ => return Err(AmlError::InvalidFieldFlags),
        };
        if kind <= 4 && command != 0 { return Err(AmlError::InvalidFieldFlags); }
        if self.ec.owned.compare_exchange(false, true, Ordering::Acquire, Ordering::Relaxed).is_err() {
            return Err(AmlError::TableBusy);
        }
        let _guard = Guard(&self.ec.owned);
        let read = |offset: u8| self.ec.transact_owned(0x80, host.base + offset, 0);
        let write_reg = |offset: u8, value: u8| self.ec.transact_owned(0x81, host.base + offset, value);
        if read(0)? != 0 { return Err(AmlError::TableBusy); }
        write_reg(2, slave << 1)?;
        if kind == 4 && write {
            write_reg(3, input[2])?;
        } else if kind >= 6 {
            write_reg(3, command)?;
        }
        if kind >= 6 {
            for (i, byte) in input[2..2 + send].iter().enumerate() {
                write_reg(4 + i as u8, *byte)?;
            }
        }
        if matches!(kind, 10 | 13) && write { write_reg(36, send as u8)?; }
        // Launch last, never replay an ambiguous completed write.
        write_reg(0, wire | (attribute & 0x80))?;
        let mut done = false;
        for _ in 0..self.polls {
            if read(0)? == 0 { done = true; break; }
            self.ec.io.pause();
        }
        if !done { return Err(AmlError::EcTimeout); }
        let status = read(1)?;
        let mut reply = [0; 34];
        reply[0] = status & 0x1f;
        if reply[0] != 0 { return Ok(reply); }
        if status & 0x80 == 0 { return Err(AmlError::InvalidResourceDescriptor); }
        let length = if matches!((kind, write), (10, false) | (13, true)) {
            let n = read(36)? as usize;
            if n == 0 || n + send > 32 { return Err(AmlError::InvalidResourceDescriptor); }
            reply[1] = n as u8;
            n
        } else { receive };
        for i in 0..length {
            reply[2 + i] = read(4 + i as u8)?;
        }
        Ok(reply)
    }
}

impl<I: EcIo> RegionHandler for SmbusOwner<I> {
    fn read(&self, _: &OpRegion, _: usize, _: usize) -> Result<u64, AmlError> {
        Err(AmlError::HostAccessDenied)
    }
    fn write(&self, _: &OpRegion, _: usize, _: usize, _: u64) -> Result<(), AmlError> {
        Err(AmlError::HostAccessDenied)
    }
    fn smbus(&self, region: &OpRegion, offset: usize, attribute: u8,
        write: bool, data: [u8; 34]) -> Result<[u8; 34], AmlError>
    {
        if region.space != crate::aml::RegionSpace::SmBus || region.base > 0x7fff ||
            offset as u64 >= region.length ||
            (region.base & 255).checked_add(region.length).is_none_or(|end| end > 256) {
            return Err(AmlError::IndexOutOfBounds);
        }
        let host = self.hosts.iter().find(|h| h.path == region.parent_device_path)
            .ok_or(AmlError::HostAccessDenied)?;
        let command = u8::try_from((region.base & 255) + offset as u64)
            .map_err(|_| AmlError::IndexOutOfBounds)?;
        self.transfer(host, (region.base >> 8) as u8, command, attribute, write, data)
    }
}
