use super::*;

pub enum GpeTrigger { Edge, Level }

/// Retain the resolved namespace object rather than a name that may later
/// resolve to a different device after hot removal.
pub struct Notification {
    pub target: WrappedObject,
    pub value: u8,
}

/// The OS owns driver lifetimes. Quiesce must stop DMA and interrupts before
/// firmware can eject the device; rescan reconciles state even on _EJ0 error.
pub trait HotplugHost {
    fn quiesce(&mut self, device: &AmlName) -> Result<(), AmlError>;
    fn rescan(&mut self, device: &AmlName, subtree: bool, status: u32) -> Result<(), AmlError>;
}

impl<H: Handler> Interpreter<H> {
    /// Only the runtime worker opts in. Discovery must never silently consume
    /// a request for an OS action.
    pub fn enable_notifications(&mut self) {
        self.notifications.lock().get_or_insert_with(Vec::new);
    }

    pub(super) fn queue_notification(&self, target: WrappedObject, value: u64) -> Result<(), AmlError> {
        let mut queue = self.notifications.lock();
        let queue = queue.as_mut().ok_or(AmlError::HostAccessDenied)?;
        if !matches!(&*target, Object::Device | Object::Processor { .. } | Object::ThermalZone) {
            return Err(AmlError::InvalidNotification);
        }
        let value = u8::try_from(value).map_err(|_| AmlError::InvalidNotification)?;
        if queue.len() >= 256 { return Err(AmlError::ExecutionLimit); }
        queue.push(Notification { target, value });
        Ok(())
    }

    /// Drain after evaluation, never call OS policy under the interpreter lock.
    pub fn take_notifications(&mut self) -> Vec<Notification> {
        self.notifications.lock().as_mut().map(mem::take).unwrap_or_default()
    }

    /// Handle Bus Check, Device Check and Eject Request. Return false for
    /// notifications owned by another driver. Reject stale queued targets.
    pub fn dispatch_hotplug(&mut self, event: &Notification, host: &mut impl HotplugHost)
        -> Result<bool, AmlError>
    {
        if !matches!(event.value, 0 | 1 | 3) || !matches!(&*event.target, Object::Device) {
            return Ok(false);
        }
        let mut path = None;
        self.namespace.lock().traverse(|scope, level| {
            for (name, (flags, value)) in &level.values {
                if !flags.is_alias() && core::ptr::eq(&**value, &*event.target) {
                    path = Some(AmlName::from_name_seg(*name).resolve(scope)?);
                    break;
                }
            }
            Ok(path.is_none())
        })?;
        let path = path.ok_or(AmlError::InvalidNotification)?;
        let mut eject = Ok(());
        if event.value == 3 {
            let method = AmlName::from_str("_EJ0")?.resolve(&path)?;
            let object = self.namespace.lock().get(method.clone())?;
            if !matches!(&*object, Object::Method { flags, .. } if flags.arg_count() == 1) {
                return Err(AmlError::InvalidEventMethod);
            }
            host.quiesce(&path)?;
            eject = self.evaluate(method, vec![Object::Integer(1).wrap()]).map(|_| ());
        }
        let sta = AmlName::from_str("_STA")?.resolve(&path)?;
        let status = match self.evaluate_if_present(sta, vec![])? {
            Some(value) => u32::try_from(value.as_integer()?).map_err(|_| AmlError::InvalidNotification)?,
            None => 0x0f, // ACPI default when _STA is absent
        };
        host.rescan(&path, event.value != 1, status)?;
        eject?;
        Ok(true)
    }

    /// Called by the deferred SCI worker with the source masked. The host
    /// acknowledges edge sources before evaluation and level sources after it.
    pub fn dispatch_gpe(&mut self, number: u8, trigger: GpeTrigger) -> Result<(), AmlError> {
        let prefix = match trigger { GpeTrigger::Edge => 'E', GpeTrigger::Level => 'L' };
        let path = AmlName::from_str(&alloc::format!("\\_GPE._{prefix}{number:02X}"))?;
        self.dispatch_event_method(path)
    }

    pub fn dispatch_ec_query(&mut self, device: &AmlName, code: u8) -> Result<(), AmlError> {
        if code == 0 { return Ok(()); } // No outstanding query.
        let path = AmlName::from_str(&alloc::format!("_Q{code:02X}"))?.resolve(device)?;
        self.dispatch_event_method(path)
    }

    fn dispatch_event_method(&self, path: AmlName) -> Result<(), AmlError> {
        let method = self.namespace.lock().get(path.clone())?;
        if !matches!(&*method, Object::Method { flags, .. } if flags.arg_count() == 0) {
            return Err(AmlError::InvalidEventMethod);
        }
        self.evaluate(path, vec![]).map(|_| ())
    }
}
