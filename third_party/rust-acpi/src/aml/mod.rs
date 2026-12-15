/*
 * TODO:
 *  - Connection descriptors and protocol-specific operation regions
 *  - Run `_REG` on installed region handlers
 *  - Complete DefStore / DefCopyObject conversions and references
 *  - Fuzzing and guarantee panic-free interpretation
 */

pub mod ec;
pub mod namespace;
pub mod object;
pub mod op_region;
pub mod pci_routing;
pub mod resource;
mod events;
mod transaction;
pub use transaction::TableId;
pub use events::{Notification, GpeTrigger, HotplugHost};

use crate::{
    AcpiError,
    AmlTable,
    Handle,
    Handler,
    PhysicalMapping,
    platform::AcpiPlatform,
    registers::{FixedRegisters, Pm1ControlBit},
    sdt::{SdtHeader, facs::Facs, fadt::Fadt},
};
use alloc::{
    collections::btree_map::BTreeMap,
    string::{String, ToString},
    sync::Arc,
    vec,
    vec::Vec,
};
use bit_field::BitField;
use core::{
    mem,
    slice,
    str::FromStr,
    sync::atomic::{AtomicBool, AtomicU64, Ordering},
};
use log::{info, trace, warn};
use namespace::{AmlName, Namespace, NamespaceLevelKind};
use object::{
    DeviceStatus,
    FieldFlags,
    FieldUnit,
    FieldUnitKind,
    FieldUpdateRule,
    MethodFlags,
    Object,
    ObjectToken,
    ObjectType,
    ReferenceKind,
    WrappedObject,
};
use op_region::{OpRegion, RegionHandler, RegionSpace};
use pci_types::PciAddress;
use spinning_top::Spinlock;

/// `Interpreter` implements a virtual machine for the dynamic AML bytecode. It can be used by a
/// host operating system to load tables containing AML bytecode (generally the DSDT and SSDTs) and
/// will then manage the AML namespace and all objects created during the life of the system.
pub struct Interpreter<H>
where
    H: Handler,
{
    handler: H,
    pub namespace: Spinlock<Namespace>,
    pub object_token: Spinlock<ObjectToken>,
    dsdt_revision: u8,
    execution_depth: AtomicU64,
    region_handlers: Spinlock<BTreeMap<RegionSpace, Arc<dyn RegionHandler>>>,
    data_tables: Spinlock<Vec<Vec<u8>>>,
    dynamic_loading: AtomicBool,
    undo: Spinlock<Option<transaction::Undo>>,
    dynamic_tables: Spinlock<Vec<(TableId, Vec<u8>)>>,
    notifications: Spinlock<Option<Vec<Notification>>>,

    global_lock_mutex: Handle,
    field_mutex: Handle,
    global_depth: core::cell::Cell<u32>,
    registers: Option<Arc<FixedRegisters<H>>>,
    facs: Option<PhysicalMapping<H, Facs>>,
}

// WrappedObject contains UnsafeCell and callbacks need not be Send. Keep
// evaluation, table transactions and deferred events on a single OS worker.

/// The value returned by the `Revision` opcode.
const INTERPRETER_REVISION: u64 = 1;

impl<H> Interpreter<H>
where
    H: Handler,
{
    /// Construct a new `Interpreter`. This does not load any tables - if you have an `AcpiTables`
    /// already, use [`Interpreter::new_from_tables`] instead.
    pub fn new(
        handler: H,
        dsdt_revision: u8,
        registers: Arc<FixedRegisters<H>>,
        facs: Option<PhysicalMapping<H, Facs>>,
    ) -> Interpreter<H> {
        Self::new_inner(handler, dsdt_revision, Some(registers), facs)
    }

    /// Early namespace discovery does not require mapping fixed power
    /// registers or FACS, including on hardware-reduced ACPI platforms.
    pub fn new_discovery(handler: H, dsdt_revision: u8) -> Interpreter<H> {
        Self::new_inner(handler, dsdt_revision, None, None)
    }

    fn new_inner(handler: H, dsdt_revision: u8, registers: Option<Arc<FixedRegisters<H>>>,
        facs: Option<PhysicalMapping<H, Facs>>) -> Interpreter<H> {
        info!("Initializing AML interpreter v{}", env!("CARGO_PKG_VERSION"));

        let global_lock_mutex = handler.create_mutex();
        let field_mutex = handler.create_mutex();

        Interpreter {
            handler,
            namespace: Spinlock::new(Namespace::new(global_lock_mutex)),
            object_token: Spinlock::new(unsafe { ObjectToken::create_interpreter_token() }),
            dsdt_revision,
            execution_depth: AtomicU64::new(0),
            region_handlers: Spinlock::new(BTreeMap::new()),
            data_tables: Spinlock::new(Vec::new()),
            dynamic_loading: AtomicBool::new(false),
            undo: Spinlock::new(None),
            dynamic_tables: Spinlock::new(Vec::new()),
            notifications: Spinlock::new(None),
            global_lock_mutex,
            field_mutex,
            global_depth: core::cell::Cell::new(0),
            registers,
            facs,
        }
    }

    /// Construct a new `Interpreter` with the given set of ACPI tables. This will automatically
    /// load the DSDT and any SSDTs in the supplied [`AcpiTables`].
    pub fn new_from_platform(platform: &AcpiPlatform<H>) -> Result<Interpreter<H>, AcpiError> {
        fn load_table(interpreter: &Interpreter<impl Handler>, table: AmlTable) -> Result<(), AcpiError> {
            let mapping = unsafe {
                interpreter.handler.map_physical_region::<SdtHeader>(table.phys_address, table.length as usize)
            };
            let stream = unsafe {
                slice::from_raw_parts(
                    mapping.virtual_start.as_ptr().byte_add(mem::size_of::<SdtHeader>()) as *const u8,
                    table.length as usize - mem::size_of::<SdtHeader>(),
                )
            };
            interpreter.load_table(stream).map_err(AcpiError::Aml)?;
            Ok(())
        }

        let registers = platform.registers.clone();
        let facs = {
            platform.tables.find_table::<Fadt>().and_then(|fadt| fadt.facs_address().ok()).map(
                |facs_address| unsafe {
                    platform.handler.map_physical_region(facs_address, mem::size_of::<Facs>())
                },
            )
        };

        let dsdt = platform.tables.dsdt()?;
        let interpreter = Interpreter::new(platform.handler.clone(), dsdt.revision, registers, facs);
        load_table(&interpreter, dsdt)?;

        for ssdt in platform.tables.ssdts() {
            load_table(&interpreter, ssdt)?;
        }

        Ok(interpreter)
    }

    /// Load the supplied byte stream as an AML table. This should be only the encoded AML stream -
    /// not the header at the start of a table. If you've used [`Interpreter::new_from_tables`],
    /// you'll likely not need to load any tables manually.
    pub fn load_table(&self, stream: &[u8]) -> Result<(), AmlError> {
        let context = unsafe { MethodContext::new_from_table(stream) };
        self.do_execute_method(context)?;
        Ok(())
    }

    /// Evaluate an object at the given path in the namespace. If the object is a method, this
    /// invokes the method with the given set of arguments.
    pub fn evaluate(&self, path: AmlName, args: Vec<WrappedObject>) -> Result<WrappedObject, AmlError> {
        trace!("Invoking AML method: {}", path);

        let object = self.namespace.lock().get(path.clone())?.clone();
        match &*object {
            Object::Method { .. } => {
                let context = MethodContext::new_from_method(object, args, path)?;
                self.do_execute_method(context)
            }
            Object::NativeMethod { f, .. } => f(&args),
            _ => Ok(object),
        }
    }

    pub fn evaluate_if_present(
        &self,
        path: AmlName,
        args: Vec<WrappedObject>,
    ) -> Result<Option<WrappedObject>, AmlError> {
        match self.evaluate(path.clone(), args) {
            Ok(result) => Ok(Some(result)),
            Err(AmlError::ObjectDoesNotExist(not_present)) => {
                if path == not_present {
                    Ok(None)
                } else {
                    Err(AmlError::ObjectDoesNotExist(not_present))
                }
            }
            Err(other) => Err(other),
        }
    }

    pub fn install_region_handler<RH>(&self, space: RegionSpace, handler: RH)
    where
        RH: RegionHandler + 'static,
    {
        let mut handlers = self.region_handlers.lock();
        assert!(handlers.get(&space).is_none(), "Tried to install handler for same space twice!");
        handlers.insert(space, Arc::new(handler));
    }

    /// Initialize the namespace - this should be called after all tables have been loaded and
    /// operation region handlers registered. Specifically, it will call relevant `_STA`, `_INI`,
    /// and `_REG` methods.
    pub fn initialize_namespace(&self) {
        /*
         * This should match the initialization order of ACPICA and uACPI.
         */
        if let Err(err) = self.evaluate_if_present(AmlName::from_str("\\_INI").unwrap(), vec![]) {
            warn!("Invoking \\_INI failed: {:?}", err);
        }
        if let Err(err) = self.evaluate_if_present(AmlName::from_str("\\_SB._INI").unwrap(), vec![]) {
            warn!("Invoking \\_SB._INI failed: {:?}", err);
        }

        // TODO: run all _REGs for globally-installed handlers (this might need more bookkeeping)

        /*
         * We can now initialize each device in the namespace. For each device, we evaluate `_STA`,
         * which indicates if the device is present and functional. If this method does not exist,
         * we assume the device should be initialized.
         *
         * We then evaluate `_INI` for the device. This can dynamically populate objects such as
         * `_ADR`, `_CID`, `_HID`, `_SUN`, and `_UID`, and so is necessary before further
         * operation.
         */
        let mut num_devices_initialized = 0;
        /*
         * TODO
         * We clone a copy of the namespace here to traverse while executing all the `_STA` and
         * `_INI` objects. Avoiding this would be good, but is not easy, as we need
         * potentially-mutable access while executing all of the methods.
         */
        let mut namespace = self.namespace.lock().clone();
        let init_status = namespace.traverse(|path, level| {
            match level.kind {
                NamespaceLevelKind::Device
                | NamespaceLevelKind::Processor
                | NamespaceLevelKind::ThermalZone
                | NamespaceLevelKind::PowerResource => {
                    let should_initialize = match self
                        .evaluate_if_present(AmlName::from_str("_STA").unwrap().resolve(path)?, vec![])
                    {
                        Ok(Some(result)) => {
                            let result = result.as_integer()?;
                            let status = DeviceStatus(result);
                            status.present() && status.functioning()
                        }
                        Ok(None) => true,
                        Err(err) => {
                            warn!("Failed to evaluate _STA for device {}: {:?}", path, err);
                            false
                        }
                    };

                    if should_initialize {
                        num_devices_initialized += 1;
                        if let Err(err) =
                            self.evaluate_if_present(AmlName::from_str("_INI").unwrap().resolve(path)?, vec![])
                        {
                            warn!("Failed to evaluate _INI for device {}: {:?}", path, err);
                        }
                        Ok(true)
                    } else {
                        /*
                         * If this device should not be initialized, don't initialize it's children.
                         */
                        Ok(false)
                    }
                }
                _ => Ok(true),
            }
        });
        if let Err(err) = init_status {
            warn!("Error while traversing namespace for devices: {:?}", err);
        }

        info!("Initialized {} devices", num_devices_initialized);
    }

    pub fn acquire_global_lock(&self, timeout: u16) -> Result<(), AmlError> {
        if self.facs.is_none() && !self.handler.aml_allow_unmapped_global_lock() {
            return Err(AmlError::HostAccessDenied);
        }
        // Nested LockRule access from AML holding _GL must not wait on its
        // own FACS bit. The interpreter is confined to a single worker.
        if self.global_depth.get() != 0 {
            self.global_depth.set(self.global_depth.get().checked_add(1).ok_or(AmlError::ExecutionLimit)?);
            return Ok(());
        }
        self.handler.acquire(self.global_lock_mutex, timeout)?;

        // Retain the OS mutex while waiting: only one OS waiter may race
        // firmware for the FACS owned bit. 0xffff is AML's infinite wait.
        let mut remaining = timeout;
        loop {
            if self.try_do_acquire_firmware_lock() {
                self.global_depth.set(1);
                return Ok(());
            }
            if remaining == 0 {
                self.handler.release(self.global_lock_mutex);
                return Err(AmlError::MutexAcquireTimeout);
            }
            self.handler.sleep(1);
            if timeout != u16::MAX { remaining -= 1; }
        }
    }

    /// Attempt to acquire the firmware lock, setting the owned bit if the lock is free. If the
    /// lock is not free, sets the pending bit to instruct the firmware to alert us when we can
    /// attempt to take ownership of the lock again. Returns `true` if we now have ownership of the
    /// lock, and `false` if we need to wait for firmware to release it.
    fn try_do_acquire_firmware_lock(&self) -> bool {
        let Some(facs) = &self.facs else { return true };
        loop {
            let global_lock = facs.global_lock.load(Ordering::Relaxed);
            let is_owned = global_lock.get_bit(1);

            /*
             * Compute the new value: either the lock is already owned, and we need to set the
             * pending bit and wait, or we can acquire ownership of the lock now. Either way, we
             * unconditionally set the owned bit and set the pending bit if the lock is already
             * owned.
             */
            let mut new_value = global_lock;
            new_value.set_bit(0, is_owned);
            new_value.set_bit(1, true);

            if facs
                .global_lock
                .compare_exchange(global_lock, new_value, Ordering::AcqRel, Ordering::Acquire)
                .is_ok()
            {
                break !is_owned;
            }
        }
    }

    pub fn release_global_lock(&self) -> Result<(), AmlError> {
        let remaining = self.global_depth.get().checked_sub(1).ok_or(AmlError::MutexNotOwned)?;
        self.global_depth.set(remaining);
        if remaining != 0 { return Ok(()); }
        let is_pending = self.do_release_firmware_lock();
        self.handler.release(self.global_lock_mutex);
        if is_pending {
            self.registers.as_ref().ok_or(AmlError::HostAccessDenied)?
                .pm1_control_registers.set_bit(Pm1ControlBit::GlobalLockRelease, true)
                .map_err(|_| AmlError::HostAccessDenied)?;
        }
        Ok(())
    }

    /// Atomically release the owned and pending bits of the global lock. Returns whether the
    /// pending bit was set (this means the firmware is waiting to acquire the lock, and should be
    /// informed we're finished with it).
    fn do_release_firmware_lock(&self) -> bool {
        let Some(facs) = &self.facs else { return false };
        loop {
            let global_lock = facs.global_lock.load(Ordering::Relaxed);
            let is_pending = global_lock.get_bit(0);
            let mut new_value = global_lock;
            new_value.set_bit(0, false);
            new_value.set_bit(1, false);

            if facs
                .global_lock
                .compare_exchange(global_lock, new_value, Ordering::AcqRel, Ordering::Acquire)
                .is_ok()
            {
                break is_pending;
            }
        }
    }

    fn do_execute_method(&self, mut context: MethodContext) -> Result<WrappedObject, AmlError> {
        // Firmware can exit via any interpreter error, including a truncated
        // operand. Never leak acquired host locks into the next evaluation.
        struct Held<'a, H: Handler>(&'a Interpreter<H>, Vec<Handle>);
        impl<H: Handler> Drop for Held<'_, H> {
            fn drop(&mut self) {
                for handle in self.1.drain(..).rev() {
                    if handle == self.0.global_lock_mutex {
                        let _ = self.0.release_global_lock();
                    } else {
                        self.0.handler.release(handle);
                    }
                }
            }
        }
        let mut held = Held(self, Vec::new());
        // Method-local Name objects disappear on errors as well as Return.
        // Do not remove the caller's scope during recursive evaluation.
        struct Scopes<'a>(&'a Spinlock<Namespace>, Vec<AmlName>);
        impl Scopes<'_> {
            fn enter(&mut self, scope: &AmlName) -> Result<(), AmlError> {
                let mut ns = self.0.lock();
                if ns.has_level(scope) { return Err(AmlError::NameCollision(scope.clone())); }
                ns.add_level(scope.clone(), NamespaceLevelKind::MethodLocals)?;
                self.1.push(scope.clone());
                Ok(())
            }
            fn leave(&mut self) -> Result<(), AmlError> {
                let path = self.1.pop().ok_or(AmlError::InvalidNamespace)?;
                self.0.lock().remove_level(path)
            }
        }
        impl Drop for Scopes<'_> {
            fn drop(&mut self) {
                while !self.1.is_empty() { let _ = self.leave(); }
            }
        }
        let mut scopes = Scopes(&self.namespace, Vec::new());
        if let BlockKind::Method { method_scope } = &context.current_block.kind {
            scopes.enter(method_scope)?;
        }
        // Nested host lookups (for example PCI config regions) must not pop
        // the suspended contexts of their caller.
        let mut context_stack: Vec<MethodContext> = Vec::new();
        struct DepthGuard<'a>(&'a AtomicU64);
        impl Drop for DepthGuard<'_> {
            fn drop(&mut self) { self.0.fetch_sub(1, Ordering::Relaxed); }
        }
        let depth = self.execution_depth.fetch_add(1, Ordering::Relaxed);
        let _depth = DepthGuard(&self.execution_depth);
        if depth >= 16 { return Err(AmlError::ExecutionLimit); }
        /*
         * This is the main loop that executes operations. Every op is handled at the top-level of
         * the loop to prevent pathological stack growth from nested operations.
         *
         * The loop has three main stages:
         *   1) Check if any in-flight operations are ready to be executed (i.e. have collected all
         *      their arguments). An operation completing may contribute the last required argument
         *      of the one above, so this is repeated for as many operations as are ready to be
         *      retired.
         *   2) Look at the next opcode in the stream. If we've run out of opcodes in the current
         *      block, run logic to determine where in the stream we should move to next. Special
         *      logic at this level handles things like moving in/out of package definitions, and
         *      performing control flow.
         *   3) When the next opcode is determined, use it to interpret the next portion of the
         *      stream. If that is data, the correct number of bytes can be consumed and
         *      contributed to the current in-flight operation. If it's an opcode, a new in-flight
         *      operation is started, and we go round the loop again.
         *
         * This scheme is what allows the interpreter to use a loop that somewhat resembles a
         * traditional fast bytecode VM, but also provides enough flexibility to handle the
         * quirkier parts of the AML grammar, particularly the left-to-right encoding of operands.
         */
        loop {
            self.handler.aml_checkpoint()?;
            if context.block_stack.len() > 64 || context.in_flight.len() > 256 {
                return Err(AmlError::ExecutionLimit);
            }
            /*
             * First, see if we've gathered enough arguments to complete some in-flight operations.
             */
            while let Some(op) = context.in_flight.pop_if(|op| op.arguments.len() == op.expected_arguments) {
                self.handler.aml_checkpoint()?;
                match op.op {
                    Opcode::Add
                    | Opcode::Subtract
                    | Opcode::Multiply
                    | Opcode::Divide
                    | Opcode::ShiftLeft
                    | Opcode::ShiftRight
                    | Opcode::Mod
                    | Opcode::Nand
                    | Opcode::And
                    | Opcode::Or
                    | Opcode::Nor
                    | Opcode::Xor => {
                        self.do_binary_maths(&mut context, op)?;
                    }
                    Opcode::Not | Opcode::FindSetLeftBit | Opcode::FindSetRightBit => {
                        self.do_unary_maths(&mut context, op)?;
                    }
                    Opcode::Increment | Opcode::Decrement => {
                        let [target @ Argument::Object(operand)] = &op.arguments[..] else { return Err(AmlError::InvalidFieldFlags); };
                        let source = operand.clone().unwrap_transparent_reference();
                        let value = if let Object::FieldUnit(field) = &*source {
                            self.do_field_read(field)?.as_integer()?
                        } else { source.as_integer()? };
                        let new_value = if op.op == Opcode::Increment { value.wrapping_add(1) } else { value.wrapping_sub(1) };
                        let result = self.do_store(target, Object::Integer(new_value & self.integer_mask()).wrap())?;
                        context.contribute_arg(Argument::Object(result));
                        context.retire_op(op);
                    }
                    Opcode::LAnd
                    | Opcode::LOr
                    | Opcode::LNot
                    | Opcode::LNotEqual
                    | Opcode::LLessEqual
                    | Opcode::LGreaterEqual
                    | Opcode::LEqual
                    | Opcode::LGreater
                    | Opcode::LLess => {
                        self.do_logical_op(&mut context, op)?;
                    }
                    Opcode::ToBuffer => self.do_to_buffer(&mut context, op)?,
                    Opcode::ToInteger => self.do_to_integer(&mut context, op)?,
                    Opcode::ToString => self.do_to_string(&mut context, op)?,
                    Opcode::ToDecimalString | Opcode::ToHexString => {
                        self.do_to_dec_hex_string(&mut context, op)?
                    }
                    Opcode::Mid => self.do_mid(&mut context, op)?,
                    Opcode::Concat => self.do_concat(&mut context, op)?,
                    Opcode::Match => self.do_match(&mut context, op)?,
                    Opcode::CopyObject => self.do_copy_object(&mut context, op)?,
                    Opcode::ConcatRes => {
                        let [Argument::Object(source1), Argument::Object(source2), target] = &op.arguments[..]
                        else {
                            panic!()
                        };
                        let source1 = source1.as_buffer()?;
                        let source2 = source2.as_buffer()?;
                        // EndTags terminate each template, not the concatenated
                        // descriptor list. Validate both lists before merging.
                        fn descriptors(data: &[u8]) -> Result<&[u8], AmlError> {
                            if data.is_empty() { return Ok(data); }
                            let mut pos = 0usize;
                            while pos < data.len() {
                                let tag = data[pos];
                                let (head, length) = if tag & 0x80 != 0 {
                                    let b = data.get(pos+1..pos+3).ok_or(AmlError::InvalidResourceDescriptor)?;
                                    (3, u16::from_le_bytes([b[0], b[1]]) as usize)
                                } else { (1, (tag & 7) as usize) };
                                let end = pos.checked_add(head + length).ok_or(AmlError::InvalidResourceDescriptor)?;
                                if end > data.len() { return Err(AmlError::InvalidResourceDescriptor); }
                                if tag == 0x79 {
                                    if end != data.len() || (data[pos+1] != 0 &&
                                        data.iter().fold(0u8, |sum, b| sum.wrapping_add(*b)) != 0) {
                                        return Err(AmlError::InvalidResourceDescriptor);
                                    }
                                    return Ok(&data[..pos]);
                                }
                                pos = end;
                            }
                            Err(AmlError::InvalidResourceDescriptor)
                        }
                        let a = descriptors(source1)?;
                        let b = descriptors(source2)?;
                        if a.len().saturating_add(b.len()) > 1024 * 1024 - 2 {
                            return Err(AmlError::ExecutionLimit);
                        }
                        let mut buffer = Vec::from(a);
                        buffer.extend_from_slice(b);
                        buffer.push(0x79);
                        let checksum = 0u8.wrapping_sub(buffer.iter().fold(0u8, |sum, b| sum.wrapping_add(*b)));
                        buffer.push(checksum);
                        let result = Object::Buffer(buffer).wrap();
                        // TODO: use potentially-updated result for return value here
                        self.do_store(target, result.clone())?;
                        context.contribute_arg(Argument::Object(result));
                        context.retire_op(op);
                    }
                    Opcode::Reset => {
                        let [Argument::Object(sync_object)] = &op.arguments[..] else {
                            panic!();
                        };
                        let sync_object = sync_object.clone().unwrap_reference();

                        if let Object::Event(ref counter) = *sync_object {
                            self.record_change(&sync_object)?;
                            counter.store(0, Ordering::Release);
                        } else {
                            return Err(AmlError::InvalidOperationOnObject {
                                op: Operation::ResetEvent,
                                typ: sync_object.typ(),
                            });
                        }
                        context.retire_op(op);
                    }
                    Opcode::Signal => {
                        let [Argument::Object(sync_object)] = &op.arguments[..] else {
                            panic!();
                        };
                        let sync_object = sync_object.clone().unwrap_reference();

                        if let Object::Event(ref counter) = *sync_object {
                            self.record_change(&sync_object)?;
                            counter.fetch_add(1, Ordering::AcqRel);
                        } else {
                            return Err(AmlError::InvalidOperationOnObject {
                                op: Operation::SignalEvent,
                                typ: sync_object.typ(),
                            });
                        }
                        context.retire_op(op);
                    }
                    Opcode::Wait => {
                        let [Argument::Object(sync_object), Argument::Object(timeout)] = &op.arguments[..] else {
                            panic!();
                        };
                        let sync_object = sync_object.clone().unwrap_reference();
                        let timeout = u64::min(timeout.as_integer()?, 0xffff);

                        if let Object::Event(ref counter) = *sync_object {
                            /*
                             * `Wait` returns a non-zero value if a timeout occurs and the event
                             * was not signaled, and zero if it was. Timeout is specified in
                             * milliseconds, should relinquish processor control (we use
                             * `Handler::sleep` to do so) and a value of `0xffff` specifies that
                             * the operation should wait indefinitely.
                             */
                            self.record_change(&sync_object)?;
                            let mut remaining_sleep = timeout;
                            let mut timed_out = true;

                            // Even a zero-timeout poll must consume a pending signal.
                            'signaled: loop {
                                self.handler.aml_checkpoint()?;
                                loop {
                                    /*
                                     * Try to decrement the counter. If it's zero after a load, we
                                     * haven't been signalled and should wait for a bit. If it's
                                     * non-zero, we were signalled and should stop waiting.
                                     */
                                    let value = counter.load(Ordering::Acquire);
                                    if value == 0 {
                                        break;
                                    }
                                    if counter
                                        .compare_exchange(value, value - 1, Ordering::AcqRel, Ordering::Acquire)
                                        .is_ok()
                                    {
                                        timed_out = false;
                                        break 'signaled;
                                    }
                                }

                                if remaining_sleep == 0 { break; }
                                let to_sleep = u64::min(remaining_sleep, 10);
                                if timeout < 0xffff {
                                    remaining_sleep -= to_sleep
                                }
                                self.handler.sleep(to_sleep);
                            }

                            context.contribute_arg(Argument::Object(
                                Object::Integer(if timed_out { self.integer_mask() } else { 0 }).wrap(),
                            ));
                        } else {
                            return Err(AmlError::InvalidOperationOnObject {
                                op: Operation::WaitEvent,
                                typ: sync_object.typ(),
                            });
                        }
                        context.retire_op(op);
                    }
                    Opcode::FromBCD => self.do_from_bcd(&mut context, op)?,
                    Opcode::ToBCD => self.do_to_bcd(&mut context, op)?,
                    Opcode::Name => {
                        let [Argument::Namestring(name), Argument::Object(object)] = &op.arguments[..] else {
                            panic!()
                        };

                        let name = name.resolve(&context.current_scope)?;
                        self.namespace.lock().insert(name, object.clone())?;
                        context.retire_op(op);
                    }
                    Opcode::Fatal => {
                        let [Argument::ByteData(typ), Argument::DWordData(code), Argument::Object(arg)] =
                            &op.arguments[..]
                        else {
                            panic!()
                        };
                        let arg = arg.as_integer()?;
                        self.handler.handle_fatal_error(*typ, *code, arg);
                        context.retire_op(op);
                    }
                    Opcode::OpRegion => {
                        let [
                            Argument::Namestring(name),
                            Argument::ByteData(region_space),
                            Argument::Object(region_offset),
                            Argument::Object(region_length),
                        ] = &op.arguments[..]
                        else {
                            panic!()
                        };

                        let region_offset = region_offset.clone().unwrap_transparent_reference();
                        let region_length = region_length.clone().unwrap_transparent_reference();

                        let region = Object::OpRegion(OpRegion {
                            space: RegionSpace::from(*region_space),
                            base: region_offset.as_integer()?,
                            length: region_length.as_integer()?,
                            parent_device_path: context.current_scope.clone(),
                        });
                        self.namespace.lock().insert(name.resolve(&context.current_scope)?, region.wrap())?;
                        context.retire_op(op);
                    }
                    Opcode::Load | Opcode::LoadTable => self.do_dynamic_load(&mut context, op)?,
                    Opcode::Notify => {
                        let [Argument::Object(target), Argument::Object(value)] = &op.arguments[..]
                            else { return Err(AmlError::InvalidNotification); };
                        self.queue_notification(target.clone().unwrap_reference(),
                            value.clone().unwrap_transparent_reference().as_integer()?)?;
                        context.retire_op(op);
                    }
                    Opcode::DataRegion => {
                        let [
                            Argument::Namestring(name),
                            Argument::Object(signature),
                            Argument::Object(oem_id),
                            Argument::Object(oem_table_id),
                        ] = &op.arguments[..]
                        else {
                            panic!()
                        };
                        let signature = signature.as_string()?;
                        let oem_id = oem_id.as_string()?;
                        let oem_table_id = oem_table_id.as_string()?;
                        let table = self.handler.aml_data_table(&signature, &oem_id, &oem_table_id)
                            .ok_or(AmlError::DataTableNotFound)?;
                        if table.len() < 36 || table.len() > 1024 * 1024 ||
                            u32::from_le_bytes(table[4..8].try_into().unwrap()) as usize != table.len() ||
                            table.iter().fold(0u8, |sum, b| sum.wrapping_add(*b)) != 0 {
                            return Err(AmlError::InvalidDataTable);
                        }
                        let mut tables = self.data_tables.lock();
                        let index = match tables.iter().position(|t| t.as_slice() == table) {
                            Some(index) => index,
                            None => {
                                if tables.iter().map(Vec::len).sum::<usize>() + table.len() > 8 * 1024 * 1024 {
                                    return Err(AmlError::ExecutionLimit);
                                }
                                tables.push(table.to_vec());
                                tables.len() - 1
                            }
                        };
                        // Never expose an arbitrary physical address or permit
                        // AML to mutate a firmware table during discovery.
                        let region = Object::OpRegion(OpRegion {
                            space: RegionSpace::DataTable(index),
                            base: 0,
                            length: table.len() as u64,
                            parent_device_path: context.current_scope.clone(),
                        });
                        self.namespace.lock().insert(name.resolve(&context.current_scope)?, region.wrap())?;
                        context.retire_op(op);
                    }
                    Opcode::Buffer => {
                        let [
                            Argument::TrackedPc(start_pc),
                            Argument::PkgLength(pkg_length),
                            Argument::Object(buffer_size),
                        ] = &op.arguments[..]
                        else {
                            panic!()
                        };
                        let buffer_size = buffer_size.clone().unwrap_transparent_reference().as_integer()?;

                        let consumed = context.current_block.pc.checked_sub(*start_pc).ok_or(AmlError::IndexOutOfBounds)?;
                        let buffer_len = pkg_length.checked_sub(consumed)
                            .ok_or(AmlError::IndexOutOfBounds)?;
                        if buffer_size > 1024 * 1024 || buffer_len > 1024 * 1024 { return Err(AmlError::ExecutionLimit); }
                        let end = context.current_block.pc.checked_add(buffer_len).ok_or(AmlError::IndexOutOfBounds)?;
                        let data = context.current_block.stream().get(context.current_block.pc..end)
                            .ok_or(AmlError::IndexOutOfBounds)?;
                        // AML Buffer objects are at least as long as their initializer.
                        let mut buffer = vec![0; usize::max(buffer_size as usize, buffer_len)];
                        buffer[..buffer_len].copy_from_slice(data);
                        context.current_block.pc += buffer_len;

                        context.contribute_arg(Argument::Object(Object::Buffer(buffer).wrap()));
                        context.retire_op(op);
                    }
                    Opcode::Package => {
                        let mut elements = Vec::with_capacity(op.expected_arguments);
                        for arg in &op.arguments {
                            let Argument::Object(object) = arg else { panic!() };
                            elements.push(object.clone());
                        }

                        /*
                         * We can end up completing a package's in-flight op in two circumstances:
                         *    - If the correct number of elements are supplied, we end up here
                         *      first, and then later in the block's finishing logic.
                         *    - If less elements are supplied, we end up in the block's finishing
                         *      logic to add some `Uninitialized`s, then go round again to complete
                         *      the in-flight operation.
                         *
                         * To make these consistent, we always remove the block here, making sure
                         * we've finished it as a sanity check.
                         */
                        if context.current_block.kind != BlockKind::Package || context.peek() != Err(AmlError::RunOutOfStream) {
                            return Err(AmlError::InvalidDataTable);
                        }
                        context.current_block = context.block_stack.pop().ok_or(AmlError::InvalidDataTable)?;
                        context.contribute_arg(Argument::Object(Object::Package(elements).wrap()));
                        context.retire_op(op);
                    }
                    Opcode::VarPackage => {
                        let Argument::Object(total_elements) = &op.arguments[0] else { panic!() };
                        let total_elements =
                            total_elements.clone().unwrap_transparent_reference().as_integer()? as usize;

                        if total_elements > 65536 { return Err(AmlError::ExecutionLimit); }
                        let mut elements = Vec::with_capacity(total_elements);
                        for arg in &op.arguments[1..] {
                            let Argument::Object(object) = arg else { panic!() };
                            elements.push(object.clone());
                        }

                        /*
                         * As above, we always remove the block here after the in-flight op has
                         * been retired.
                         */
                        if context.current_block.kind != BlockKind::VarPackage || context.peek() != Err(AmlError::RunOutOfStream) {
                            return Err(AmlError::InvalidDataTable);
                        }
                        context.current_block = context.block_stack.pop().ok_or(AmlError::InvalidDataTable)?;
                        context.contribute_arg(Argument::Object(Object::Package(elements).wrap()));
                        context.retire_op(op);
                    }
                    Opcode::If => {
                        let [
                            Argument::TrackedPc(start_pc),
                            Argument::PkgLength(then_length),
                            Argument::Object(predicate),
                        ] = &op.arguments[..]
                        else {
                            panic!()
                        };
                        let predicate = predicate.as_integer()?;
                        let remaining_then_length = then_length.checked_sub(context.current_block.pc - start_pc)
                            .ok_or(AmlError::IndexOutOfBounds)?;

                        if predicate > 0 {
                            context.start_new_block(BlockKind::IfThenBranch, remaining_then_length)?;
                        } else {
                            context.current_block.pc += remaining_then_length;

                            /*
                             * Skip over the prolog to the else branch if present. Also handle if
                             * there are no more bytes to peek - the `If` op could be the last op
                             * in a block.
                             */
                            const DEF_ELSE_OP: u8 = 0xa1;
                            match context.peek() {
                                Ok(DEF_ELSE_OP) => {
                                    context.next()?;
                                    let start_pc = context.current_block.pc;
                                    let else_length = context.pkglength()?;
                                    let end = start_pc.checked_add(else_length).ok_or(AmlError::IndexOutOfBounds)?;
                                    if end < context.current_block.pc || end > context.current_block.stream().len() {
                                        return Err(AmlError::IndexOutOfBounds);
                                    }
                                    // Execute the Else body on a false predicate.
                                }
                                Ok(_) => (),
                                Err(AmlError::RunOutOfStream) => (),
                                Err(other) => Err(other)?,
                            }
                        }
                        context.retire_op(op);
                    }
                    opcode @ Opcode::CreateBitField
                    | opcode @ Opcode::CreateByteField
                    | opcode @ Opcode::CreateWordField
                    | opcode @ Opcode::CreateDWordField
                    | opcode @ Opcode::CreateQWordField => {
                        let [Argument::Object(buffer), Argument::Object(index)] = &op.arguments[..] else {
                            panic!()
                        };
                        let name = context.namestring()?;
                        let index = index.as_integer()?;
                        let (offset, length) = match opcode {
                            Opcode::CreateBitField => (index, 1),
                            Opcode::CreateByteField => (index * 8, 8),
                            Opcode::CreateWordField => (index * 8, 16),
                            Opcode::CreateDWordField => (index * 8, 32),
                            Opcode::CreateQWordField => (index * 8, 64),
                            _ => unreachable!(),
                        };
                        self.namespace.lock().insert(
                            name.resolve(&context.current_scope)?,
                            Object::BufferField {
                                buffer: buffer.clone().unwrap_transparent_reference(),
                                offset: offset as usize,
                                length,
                            }.wrap(),
                        )?;
                        context.retire_op(op);
                    }
                    Opcode::CreateField => {
                        let [Argument::Object(buffer), Argument::Object(bit_index), Argument::Object(num_bits)] =
                            &op.arguments[..]
                        else {
                            panic!()
                        };
                        let name = context.namestring()?;
                        let bit_index = bit_index.as_integer()?;
                        let num_bits = num_bits.as_integer()?;

                        self.namespace.lock().insert(
                            name.resolve(&context.current_scope)?,
                            Object::BufferField {
                                buffer: buffer.clone().unwrap_transparent_reference(),
                                offset: bit_index as usize,
                                length: num_bits as usize,
                            }
                            .wrap(),
                        )?;
                        context.retire_op(op);
                    }
                    Opcode::Store => {
                        let [Argument::Object(object), target] = &op.arguments[..] else { return Err(AmlError::InvalidDataTable); };
                        let result = self.do_store(target, object.clone())?;
                        context.contribute_arg(Argument::Object(result));
                        context.retire_op(op);
                    }
                    Opcode::RefOf => {
                        let [Argument::Object(object)] = &op.arguments[..] else { panic!() };
                        let reference =
                            Object::Reference { kind: ReferenceKind::RefOf, inner: object.clone() }.wrap();
                        context.contribute_arg(Argument::Object(reference));
                        context.retire_op(op);
                    }
                    Opcode::CondRefOf => {
                        let [Argument::Object(object), target] = &op.arguments[..] else { panic!() };
                        let result = if let Object::Reference { kind: ReferenceKind::Unresolved, .. } = **object {
                            Object::Integer(0)
                        } else {
                            let reference =
                                Object::Reference { kind: ReferenceKind::RefOf, inner: object.clone() }.wrap();
                            self.do_store(target, reference)?;
                            Object::Integer(self.integer_mask())
                        };
                        context.contribute_arg(Argument::Object(result.wrap()));
                        context.retire_op(op);
                    }
                    Opcode::DerefOf => {
                        let [Argument::Object(object)] = &op.arguments[..] else { panic!() };
                        let result = if object.typ() == ObjectType::Reference {
                            object.clone().unwrap_reference()
                        } else if object.typ() == ObjectType::String {
                            let path = AmlName::from_str(&object.as_string().unwrap())?
                                .resolve(&context.current_scope)?;
                            self.namespace.lock().get(path)?.clone()
                        } else {
                            return Err(AmlError::ObjectNotOfExpectedType {
                                expected: ObjectType::Reference,
                                got: object.typ(),
                            });
                        };
                        context.contribute_arg(Argument::Object(result));
                        context.retire_op(op);
                    }
                    Opcode::Sleep => {
                        let [Argument::Object(msec)] = &op.arguments[..] else { panic!() };
                        self.handler.sleep(msec.as_integer()?);
                        context.retire_op(op);
                    }
                    Opcode::Stall => {
                        let [Argument::Object(usec)] = &op.arguments[..] else { panic!() };
                        self.handler.stall(usec.as_integer()?);
                        context.retire_op(op);
                    }
                    Opcode::Acquire => {
                        let [Argument::Object(mutex)] = &op.arguments[..] else { panic!() };
                        let Object::Mutex { mutex, sync_level: _ } = **mutex else {
                            Err(AmlError::InvalidOperationOnObject { op: Operation::Acquire, typ: mutex.typ() })?
                        };
                        let timeout = context.next_u16()?;

                        // TODO: should we do something with the sync level??
                        let acquired = if mutex == self.global_lock_mutex {
                            self.acquire_global_lock(timeout)
                        } else {
                            self.handler.acquire(mutex, timeout)
                        };
                        let result = match acquired {
                            Ok(()) => { held.1.push(mutex); 0 },
                            Err(AmlError::MutexAcquireTimeout) => 1,
                            Err(error) => return Err(error),
                        };
                        context.contribute_arg(Argument::Object(Object::Integer(result).wrap()));

                        context.retire_op(op);
                    }
                    Opcode::Release => {
                        let [Argument::Object(mutex)] = &op.arguments[..] else { panic!() };
                        let Object::Mutex { mutex, sync_level: _ } = **mutex else {
                            Err(AmlError::InvalidOperationOnObject { op: Operation::Release, typ: mutex.typ() })?
                        };

                        let index = held.1.iter().rposition(|m| *m == mutex).ok_or(AmlError::MutexNotOwned)?;
                        held.1.remove(index);
                        if mutex == self.global_lock_mutex {
                            self.release_global_lock()?;
                        } else {
                            self.handler.release(mutex);
                        }

                        context.retire_op(op);
                    }
                    Opcode::InternalMethodCall => {
                        let [Argument::Object(method), Argument::Namestring(method_scope), operands @ ..] = &op.arguments[..]
                            else { return Err(AmlError::MethodArgCountIncorrect); };
                        let args = operands
                            .iter()
                            .map(|arg| {
                                if let Argument::Object(arg) = arg {
                                    Ok(arg.clone())
                                } else {
                                    Err(AmlError::MethodArgCountIncorrect)
                                }
                            })
                            .collect::<Result<Vec<_>, _>>()?;

                        if let Object::Method { .. } = **method {
                            scopes.enter(method_scope)?;

                            let new_context =
                                MethodContext::new_from_method(method.clone(), args, method_scope.clone())?;
                            let old_context = mem::replace(&mut context, new_context);
                            if context_stack.len() >= 64 { return Err(AmlError::ExecutionLimit); }
                            context_stack.push(old_context);
                            context.retire_op(op);
                        } else if let Object::NativeMethod { ref f, .. } = **method {
                            let result = f(&args)?;
                            context.contribute_arg(Argument::Object(result));
                        } else {
                            panic!();
                        }
                    }
                    Opcode::Return => {
                        let [Argument::Object(object)] = &op.arguments[..] else { panic!() };
                        let object = object.clone().unwrap_transparent_reference();
                        let base = context.block_stack.first().unwrap_or(&context.current_block);
                        let BlockKind::Method { .. } = &base.kind else {
                            return Err(AmlError::InvalidNamespace);
                        };
                        scopes.leave()?;

                        if let Some(last) = context_stack.pop() {
                            context = last;
                            context.contribute_arg(Argument::Object(object.clone()));
                            context.retire_op(op);
                        } else {
                            /*
                             * If this is the top-most context, this is a `Return` from the actual
                             * method.
                             */
                            return Ok(object.clone());
                        }
                    }
                    Opcode::ObjectType => {
                        let [Argument::Object(object)] = &op.arguments[..] else { panic!() };
                        // TODO: this should technically support scopes as well - this is less easy
                        // (they should return `0`)
                        let typ = match object.typ() {
                            ObjectType::Uninitialized => 0,
                            ObjectType::Integer => 1,
                            ObjectType::String => 2,
                            ObjectType::Buffer => 3,
                            ObjectType::Package => 4,
                            ObjectType::FieldUnit => 5,
                            ObjectType::Device => 6,
                            ObjectType::Event => 7,
                            ObjectType::Method => 8,
                            ObjectType::Mutex => 9,
                            ObjectType::OpRegion => 10,
                            ObjectType::PowerResource => 11,
                            ObjectType::Processor => 12,
                            ObjectType::ThermalZone => 13,
                            ObjectType::BufferField => 14,
                            // XXX: 15 is reserved
                            ObjectType::Debug => 16,
                            ObjectType::Reference => return Err(AmlError::LibUnimplemented),
                            ObjectType::RawDataBuffer => return Err(AmlError::LibUnimplemented),
                        };

                        context.contribute_arg(Argument::Object(Object::Integer(typ).wrap()));
                        context.retire_op(op);
                    }
                    Opcode::SizeOf => self.do_size_of(&mut context, op)?,
                    Opcode::Index => self.do_index(&mut context, op)?,
                    Opcode::BankField => {
                        let [
                            Argument::TrackedPc(start_pc),
                            Argument::PkgLength(pkg_length),
                            Argument::Namestring(region_name),
                            Argument::Namestring(bank_name),
                            Argument::Object(bank_value),
                        ] = &op.arguments[..]
                        else {
                            panic!()
                        };
                        let bank_value = bank_value.as_integer()?;
                        let field_flags = context.next()?;

                        let (region, bank) = {
                            let namespace = self.namespace.lock();
                            let (_, region) = namespace.search(region_name, &context.current_scope)?;
                            let (_, bank) = namespace.search(bank_name, &context.current_scope)?;
                            (region, bank)
                        };

                        let kind = FieldUnitKind::Bank { region, bank, bank_value };
                        self.parse_field_list(&mut context, kind, *start_pc, *pkg_length, field_flags)?;
                        context.retire_op(op);
                    }
                    Opcode::While => {
                        /*
                         * We've just evaluated the predicate for an iteration of a while loop. If
                         * false, skip over the rest of the loop, otherwise carry on.
                         */
                        let [Argument::Object(predicate)] = &op.arguments[..] else { panic!() };
                        let predicate = predicate.as_integer()?;

                        if predicate == 0 {
                            // Exit from the while loop by skipping out of the current block
                            context.current_block = context.block_stack.pop().ok_or(AmlError::InvalidDataTable)?;
                            context.retire_op(op);
                        }
                    }
                    _ => return Err(AmlError::InvalidDataTable),
                }
            }

            /*
             * Now that we've retired as many in-flight operations as we have arguments for, move
             * forward in the AML stream.
             */
            // Match embeds raw operator bytes between ordinary TermArgs.
            if context.in_flight.last().is_some_and(|op| op.op == Opcode::Match && matches!(op.arguments.len(), 1 | 3)) {
                let byte = context.next()?;
                if byte > 5 { return Err(AmlError::InvalidMatchOperator); }
                context.contribute_arg(Argument::ByteData(byte));
                continue;
            }
            let opcode = match context.opcode() {
                Ok(opcode) => opcode,
                Err(AmlError::RunOutOfStream) => {
                    /*
                     * We've reached the end of the current block. What we should do about this
                     * depends on what type of block it was.
                     */
                    match context.current_block.kind {
                        BlockKind::Table => {
                            if !context.in_flight.is_empty() { return Err(AmlError::RunOutOfStream); }
                            break Ok(Object::Uninitialized.wrap());
                        }
                        BlockKind::Method { .. } => {
                            // Incomplete operands are malformed AML, not an implicit Return.
                            if !context.in_flight.is_empty() { return Err(AmlError::RunOutOfStream); }
                            scopes.leave()?;

                            if let Some(prev_context) = context_stack.pop() {
                                context = prev_context;
                                context.contribute_arg(Argument::Object(Object::Uninitialized.wrap()));
                                continue;
                            } else {
                                /*
                                 * If there is no explicit `Return` op, the result is undefined. We
                                 * just return an uninitialized object.
                                 */
                                return Ok(Object::Uninitialized.wrap());
                            }
                        }
                        BlockKind::Scope { old_scope } => {
                            if context.block_stack.is_empty() { return Err(AmlError::InvalidDataTable); }
                            context.current_block = context.block_stack.pop().ok_or(AmlError::InvalidDataTable)?;
                            context.current_scope = old_scope;
                            // Go round the loop again to get the next opcode for the new block
                            continue;
                        }
                        BlockKind::Package => {
                            /*
                             * We've reached the end of the package. The in-flight op may have
                             * already been completed in the case of the package specifying all of
                             * its elements, or reach the end of the block here if it does not.
                             *
                             * In the latter case, fill in the rest of the package with
                             * *distinct* uninitialized objects, and go round again to complete the
                             * in-flight op.
                             */
                            if context.block_stack.is_empty() { return Err(AmlError::InvalidDataTable); }

                            if let Some(package_op) = context.in_flight.last_mut()
                                && package_op.op == Opcode::Package
                            {
                                let num_elements_left = package_op.expected_arguments.checked_sub(package_op.arguments.len())
                                    .ok_or(AmlError::InvalidDataTable)?;
                                for _ in 0..num_elements_left {
                                    package_op.arguments.push(Argument::Object(Object::Uninitialized.wrap()));
                                }
                            }

                            // XXX: don't remove the package's block. Refer to completion of
                            // package ops for rationale here.
                            continue;
                        }
                        BlockKind::VarPackage => {
                            if context.block_stack.is_empty() { return Err(AmlError::InvalidDataTable); }

                            if let Some(package_op) = context.in_flight.last_mut()
                                && package_op.op == Opcode::VarPackage
                            {
                                let num_elements_left = {
                                    let Some(Argument::Object(total_elements)) = package_op.arguments.first() else {
                                        return Err(AmlError::InvalidDataTable);
                                    };
                                    let total_elements =
                                        total_elements.clone().unwrap_transparent_reference().as_integer()?
                                            as usize;

                                    if total_elements > 65536 { return Err(AmlError::ExecutionLimit); }
                                    let missing = total_elements.checked_sub(package_op.arguments.len() - 1)
                                        .ok_or(AmlError::InvalidDataTable)?;
                                    package_op.expected_arguments = total_elements + 1;
                                    missing
                                };

                                for _ in 0..num_elements_left {
                                    package_op.arguments.push(Argument::Object(Object::Uninitialized.wrap()));
                                }
                            }

                            // As above, leave the package's block.
                            continue;
                        }
                        BlockKind::IfThenBranch => {
                            context.current_block = context.block_stack.pop().ok_or(AmlError::InvalidDataTable)?;

                            /*
                             * Check for an else-branch, and skip over it. We need to handle the
                             * case here where there isn't a next byte - that just means the `If`
                             * is the last op in a block.
                             */
                            const DEF_ELSE_OP: u8 = 0xa1;
                            match context.peek() {
                                Ok(DEF_ELSE_OP) => {
                                    context.next()?;
                                    let start_pc = context.current_block.pc;
                                    let else_length = context.pkglength()?;
                                    let end = start_pc.checked_add(else_length).ok_or(AmlError::IndexOutOfBounds)?;
                                    if end < context.current_block.pc || end > context.current_block.stream().len() {
                                        return Err(AmlError::IndexOutOfBounds);
                                    }
                                    context.current_block.pc = end;
                                }
                                Ok(_) => (),
                                Err(AmlError::RunOutOfStream) => (),
                                Err(other) => Err(other)?,
                            };

                            continue;
                        }
                        BlockKind::While { start_pc } => {
                            /*
                             * Go round again, and create a new in-flight op to have a look at the
                             * predicate.
                             */
                            context.current_block.pc = start_pc;
                            context.start(OpInFlight::new(Opcode::While, &[ResolveBehaviour::TermArg]));
                            continue;
                        }
                    }
                }
                Err(other_err) => return Err(other_err),
            };
            match opcode {
                Opcode::Zero => {
                    /*
                     * This represents a `Zero` operand that should create an `Integer` object in
                     * most places, but could also encode a `NullName` if we are expecting a
                     * `Target`.
                     */
                    if context.last_op()?.resolve_behaviour()? == ResolveBehaviour::Target {
                        context.last_op()?.arguments.push(Argument::Null);
                    } else {
                        context.last_op()?.arguments.push(Argument::Object(Object::Integer(0).wrap()));
                    }
                }
                Opcode::One => {
                    context.last_op()?.arguments.push(Argument::Object(Object::Integer(1).wrap()));
                }
                Opcode::Alias => {
                    let source = context.namestring()?;
                    let alias = context.namestring()?;

                    let mut namespace = self.namespace.lock();
                    let object = namespace.get(source.resolve(&context.current_scope)?)?.clone();
                    let alias = alias.resolve(&context.current_scope)?;
                    namespace.create_alias(alias, object)?;
                }
                Opcode::Name => {
                    let name = context.namestring()?;
                    context.start(OpInFlight::new_with(
                        Opcode::Name,
                        vec![Argument::Namestring(name)],
                        &[ResolveBehaviour::Placeholder, ResolveBehaviour::TermArg],
                    ));
                }
                Opcode::BytePrefix => {
                    let value = context.next()?;
                    context.last_op()?.arguments.push(Argument::Object(Object::Integer(value as u64).wrap()));
                }
                Opcode::WordPrefix => {
                    let value = context.next_u16()?;
                    context.last_op()?.arguments.push(Argument::Object(Object::Integer(value as u64).wrap()));
                }
                Opcode::DWordPrefix => {
                    let value = context.next_u32()?;
                    context.last_op()?.arguments.push(Argument::Object(Object::Integer(value as u64).wrap()));
                }
                Opcode::StringPrefix => {
                    let str_start = context.current_block.pc;
                    while context.next()? != b'\0' {}
                    // TODO: handle err
                    let str = String::from(
                        str::from_utf8(&context.current_block.stream()[str_start..(context.current_block.pc - 1)])
                            .map_err(|_| AmlError::InvalidDataTable)?,
                    );
                    context.last_op()?.arguments.push(Argument::Object(Object::String(str).wrap()));
                }
                Opcode::QWordPrefix => {
                    let value = context.next_u64()? & self.integer_mask();
                    context.last_op()?.arguments.push(Argument::Object(Object::Integer(value).wrap()));
                }
                Opcode::Scope => {
                    let start_pc = context.current_block.pc;
                    let pkg_length = context.pkglength()?;
                    let name = context.namestring()?;

                    let remaining_length = pkg_length.checked_sub(context.current_block.pc - start_pc)
                        .ok_or(AmlError::IndexOutOfBounds)?;

                    let new_scope = name.resolve(&context.current_scope)?;
                    self.namespace.lock().add_level(new_scope.clone(), NamespaceLevelKind::Scope)?;

                    let old_scope = mem::replace(&mut context.current_scope, new_scope);
                    context.start_new_block(BlockKind::Scope { old_scope }, remaining_length)?;
                }
                Opcode::Buffer => {
                    let start_pc = context.current_block.pc;
                    let pkg_length = context.pkglength()?;
                    context.start(OpInFlight::new_with(
                        Opcode::Buffer,
                        vec![Argument::TrackedPc(start_pc), Argument::PkgLength(pkg_length)],
                        &[ResolveBehaviour::Placeholder, ResolveBehaviour::Placeholder, ResolveBehaviour::TermArg],
                    ));
                }
                Opcode::Package => {
                    let start_pc = context.current_block.pc;
                    let pkg_length = context.pkglength()?;
                    let num_elements = context.next()?;

                    let remaining_length = pkg_length.checked_sub(context.current_block.pc - start_pc)
                        .ok_or(AmlError::IndexOutOfBounds)?;

                    /*
                     * We now need to interpret an arbitrary number of package elements, bounded by
                     * the remaining pkglength. This may be less than `num_elements` - the
                     * remaining elements of the package are uninitialized. We utilise a
                     * combination of a block to manage the pkglength, plus an in-flight op to
                     * store interpreted arguments.
                     */
                    context.start(OpInFlight::new_dynamic(
                        Opcode::Package,
                        num_elements as usize,
                        &[ResolveBehaviour::AsPackageElements],
                    ));
                    context.start_new_block(BlockKind::Package, remaining_length)?;
                }
                Opcode::VarPackage => {
                    let start_pc = context.current_block.pc;
                    let pkg_length = context.pkglength()?;
                    let remaining_length = pkg_length.checked_sub(context.current_block.pc - start_pc)
                        .ok_or(AmlError::IndexOutOfBounds)?;

                    /*
                     * For variable packages, we're first going to parse a `TermArg` that encodes,
                     * dynamically, how many elements the package will have. We then accept as many
                     * elements as remain in the block, and we'll sort out how many are supposed to
                     * be in the package later.
                     */
                    context.start(OpInFlight::new_dynamic(
                        Opcode::VarPackage,
                        usize::MAX,
                        &[ResolveBehaviour::TermArg, ResolveBehaviour::AsPackageElements],
                    ));
                    context.start_new_block(BlockKind::VarPackage, remaining_length)?;
                }
                Opcode::Method => {
                    let start_pc = context.current_block.pc;
                    let pkg_length = context.pkglength()?;
                    let name = context.namestring()?;
                    let flags = MethodFlags(context.next()?);

                    let code_len = pkg_length.checked_sub(context.current_block.pc - start_pc)
                        .ok_or(AmlError::IndexOutOfBounds)?;
                    let end = context.current_block.pc.checked_add(code_len).ok_or(AmlError::IndexOutOfBounds)?;
                    let code = context.current_block.stream().get(context.current_block.pc..end)
                        .ok_or(AmlError::IndexOutOfBounds)?.to_vec();
                    context.current_block.pc += code_len;

                    let name = name.resolve(&context.current_scope)?;
                    self.namespace.lock().insert(name, Object::Method { code, flags }.wrap())?;
                }
                Opcode::External => {
                    let _name = context.namestring()?;
                    let _object_type = context.next()?;
                    let _arg_count = context.next()?;
                }
                Opcode::Mutex => {
                    let name = context.namestring()?;
                    let sync_level = context.next()?;

                    let name = name.resolve(&context.current_scope)?;
                    let mutex = self.handler.create_mutex();
                    self.namespace.lock().insert(name, Object::Mutex { mutex, sync_level }.wrap())?;
                }
                Opcode::Event => {
                    let name = context.namestring()?;

                    let name = name.resolve(&context.current_scope)?;
                    self.namespace.lock().insert(name, Object::Event(Arc::new(AtomicU64::new(0))).wrap())?;
                }
                Opcode::LoadTable => context.start(OpInFlight::new(opcode, &[ResolveBehaviour::TermArg; 6])),
                Opcode::Load => context.start(OpInFlight::new(opcode, &[ResolveBehaviour::SuperName, ResolveBehaviour::Target])),
                Opcode::Stall => context.start(OpInFlight::new(Opcode::Stall, &[ResolveBehaviour::TermArg])),
                Opcode::Sleep => context.start(OpInFlight::new(Opcode::Sleep, &[ResolveBehaviour::TermArg])),
                Opcode::Acquire => context.start(OpInFlight::new(opcode, &[ResolveBehaviour::SuperName])),
                Opcode::Release => context.start(OpInFlight::new(opcode, &[ResolveBehaviour::SuperName])),
                Opcode::Signal => context.start(OpInFlight::new(opcode, &[ResolveBehaviour::SuperName])),
                Opcode::Wait => context
                    .start(OpInFlight::new(opcode, &[ResolveBehaviour::SuperName, ResolveBehaviour::TermArg])),
                Opcode::Reset => context.start(OpInFlight::new(opcode, &[ResolveBehaviour::SuperName])),
                Opcode::Notify => context
                    .start(OpInFlight::new(opcode, &[ResolveBehaviour::SuperName, ResolveBehaviour::TermArg])),
                Opcode::FromBCD | Opcode::ToBCD => {
                    context.start(OpInFlight::new(opcode, &[ResolveBehaviour::TermArg, ResolveBehaviour::Target]))
                }
                Opcode::Revision => {
                    context.contribute_arg(Argument::Object(Object::Integer(INTERPRETER_REVISION).wrap()));
                }
                Opcode::Debug => {
                    context.contribute_arg(Argument::Object(Object::Debug.wrap()));
                }
                Opcode::Fatal => {
                    let typ = context.next()?;
                    let code = context.next_u32()?;
                    context.start(OpInFlight::new_with(
                        Opcode::Fatal,
                        vec![Argument::ByteData(typ), Argument::DWordData(code)],
                        &[ResolveBehaviour::Placeholder, ResolveBehaviour::Placeholder, ResolveBehaviour::TermArg],
                    ));
                }
                Opcode::Timer => {
                    // Time has to be monotonically-increasing, in 100ns units
                    let time = self.handler.nanos_since_boot() / 100;
                    context.contribute_arg(Argument::Object(Object::Integer(time).wrap()));
                }
                Opcode::OpRegion => {
                    let name = context.namestring()?;
                    let region_space = context.next()?;
                    context.start(OpInFlight::new_with(
                        Opcode::OpRegion,
                        vec![Argument::Namestring(name), Argument::ByteData(region_space)],
                        &[
                            ResolveBehaviour::Placeholder,
                            ResolveBehaviour::Placeholder,
                            ResolveBehaviour::TermArg,
                            ResolveBehaviour::TermArg,
                        ],
                    ));
                }
                Opcode::DataRegion => {
                    let name = context.namestring()?;
                    context.start(OpInFlight::new_with(
                        Opcode::DataRegion,
                        vec![Argument::Namestring(name)],
                        &[
                            ResolveBehaviour::Placeholder,
                            ResolveBehaviour::TermArg,
                            ResolveBehaviour::TermArg,
                            ResolveBehaviour::TermArg,
                        ],
                    ));
                }
                Opcode::Field => {
                    let start_pc = context.current_block.pc;
                    let pkg_length = context.pkglength()?;
                    let region_name = context.namestring()?;
                    let field_flags = context.next()?;

                    let region = self.namespace.lock().get(region_name.resolve(&context.current_scope)?)?.clone();
                    let kind = FieldUnitKind::Normal { region };
                    self.parse_field_list(&mut context, kind, start_pc, pkg_length, field_flags)?;
                }
                Opcode::BankField => {
                    let start_pc = context.current_block.pc;
                    let pkg_length = context.pkglength()?;
                    let region_name = context.namestring()?;
                    let bank_name = context.namestring()?;

                    context.start(OpInFlight::new_with(
                        Opcode::BankField,
                        vec![
                            Argument::TrackedPc(start_pc),
                            Argument::PkgLength(pkg_length),
                            Argument::Namestring(region_name),
                            Argument::Namestring(bank_name),
                        ],
                        &[
                            ResolveBehaviour::Placeholder,
                            ResolveBehaviour::Placeholder,
                            ResolveBehaviour::Placeholder,
                            ResolveBehaviour::Placeholder,
                            ResolveBehaviour::TermArg,
                        ],
                    ));
                }
                Opcode::IndexField => {
                    let start_pc = context.current_block.pc;
                    let pkg_length = context.pkglength()?;
                    let index_name = context.namestring()?;
                    let data_name = context.namestring()?;
                    let field_flags = context.next()?;

                    let (index, data) = {
                        let namespace = self.namespace.lock();
                        let (_, index) = namespace.search(&index_name, &context.current_scope)?;
                        let (_, data) = namespace.search(&data_name, &context.current_scope)?;
                        (index, data)
                    };
                    let kind = FieldUnitKind::Index { index, data };
                    self.parse_field_list(&mut context, kind, start_pc, pkg_length, field_flags)?;
                }
                Opcode::Device | Opcode::ThermalZone => {
                    let start_pc = context.current_block.pc;
                    let pkg_length = context.pkglength()?;
                    let name = context.namestring()?;

                    let remaining_length = pkg_length.checked_sub(context.current_block.pc - start_pc)
                        .ok_or(AmlError::IndexOutOfBounds)?;

                    let new_scope = name.resolve(&context.current_scope)?;
                    let (kind, object) = match opcode {
                        Opcode::Device => (NamespaceLevelKind::Device, Object::Device),
                        Opcode::ThermalZone => (NamespaceLevelKind::ThermalZone, Object::ThermalZone),
                        _ => unreachable!(),
                    };
                    let mut namespace = self.namespace.lock();
                    namespace.add_level(new_scope.clone(), kind)?;
                    namespace.insert(new_scope.clone(), object.wrap())?;

                    let old_scope = mem::replace(&mut context.current_scope, new_scope);
                    context.start_new_block(BlockKind::Scope { old_scope }, remaining_length)?;
                }
                Opcode::Processor => {
                    let start_pc = context.current_block.pc;
                    let pkg_length = context.pkglength()?;
                    let name = context.namestring()?;
                    let proc_id = context.next()?;
                    let pblk_address = context.next_u32()?;
                    let pblk_length = context.next()?;

                    let remaining_length = pkg_length.checked_sub(context.current_block.pc - start_pc)
                        .ok_or(AmlError::IndexOutOfBounds)?;

                    let new_scope = name.resolve(&context.current_scope)?;
                    let object = Object::Processor { proc_id, pblk_address, pblk_length };
                    let mut namespace = self.namespace.lock();
                    namespace.add_level(new_scope.clone(), NamespaceLevelKind::Processor)?;
                    namespace.insert(new_scope.clone(), object.wrap())?;

                    let old_scope = mem::replace(&mut context.current_scope, new_scope);
                    context.start_new_block(BlockKind::Scope { old_scope }, remaining_length)?;
                }
                Opcode::PowerRes => {
                    let start_pc = context.current_block.pc;
                    let pkg_length = context.pkglength()?;
                    let name = context.namestring()?;
                    let system_level = context.next()?;
                    let resource_order = context.next_u16()?;

                    let remaining_length = pkg_length.checked_sub(context.current_block.pc - start_pc)
                        .ok_or(AmlError::IndexOutOfBounds)?;

                    let new_scope = name.resolve(&context.current_scope)?;
                    let object = Object::PowerResource { system_level, resource_order };
                    let mut namespace = self.namespace.lock();
                    namespace.add_level(new_scope.clone(), NamespaceLevelKind::PowerResource)?;
                    namespace.insert(new_scope.clone(), object.wrap())?;

                    let old_scope = mem::replace(&mut context.current_scope, new_scope);
                    context.start_new_block(BlockKind::Scope { old_scope }, remaining_length)?;
                }
                Opcode::Local(local) => {
                    let local = context.locals[local as usize].clone();
                    context.last_op()?.arguments.push(Argument::Object(
                        Object::Reference { kind: ReferenceKind::LocalOrArg, inner: local }.wrap(),
                    ));
                }
                Opcode::Arg(arg) => {
                    let arg = context.args[arg as usize].clone();
                    context.last_op()?.arguments.push(Argument::Object(
                        Object::Reference { kind: ReferenceKind::LocalOrArg, inner: arg }.wrap(),
                    ));
                }
                Opcode::Store => context.start(OpInFlight::new(
                    Opcode::Store,
                    &[ResolveBehaviour::TermArg, ResolveBehaviour::SuperName],
                )),
                Opcode::RefOf => context.start(OpInFlight::new(Opcode::RefOf, &[ResolveBehaviour::SuperName])),
                Opcode::CondRefOf => context.start(OpInFlight::new(
                    opcode,
                    &[ResolveBehaviour::SuperNameIfExists, ResolveBehaviour::Target],
                )),

                Opcode::DualNamePrefix
                | Opcode::MultiNamePrefix
                | Opcode::Digit(_)
                | Opcode::NameChar(_)
                | Opcode::RootChar
                | Opcode::ParentPrefixChar => {
                    context.current_block.pc -= 1;
                    let name = context.namestring()?;

                    let behaviour = context
                        .in_flight
                        .last()
                        .map(|op| op.resolve_behaviour())
                        .transpose()?.unwrap_or(ResolveBehaviour::TermArg);
                    match behaviour {
                        // XXX: `NullName` is handled separately given its ambiguity with `Zero`
                        ResolveBehaviour::SuperName | ResolveBehaviour::Target => {
                            let object = self.namespace.lock().search(&name, &context.current_scope);
                            match object {
                                Ok((_resolved_name, object)) => {
                                    context.last_op()?.arguments.push(Argument::Object(object));
                                }
                                Err(err) => Err(err)?,
                            }
                        }
                        ResolveBehaviour::SuperNameIfExists => {
                            let object = self.namespace.lock().search(&name, &context.current_scope);
                            match object {
                                Ok((_resolved_name, object)) => {
                                    context.last_op()?.arguments.push(Argument::Object(object));
                                }
                                Err(AmlError::ObjectDoesNotExist(_)) => {
                                    let reference = Object::Reference {
                                        kind: ReferenceKind::Unresolved,
                                        inner: Object::String(name.to_string()).wrap(),
                                    };
                                    context.last_op()?.arguments.push(Argument::Object(reference.wrap()));
                                }
                                Err(err) => Err(err)?,
                            }
                        }
                        ResolveBehaviour::TermArg => {
                            let object = self.namespace.lock().search(&name, &context.current_scope);
                            match object {
                                Ok((resolved_name, object)) => {
                                    if let Object::Method { flags, .. } | Object::NativeMethod { flags, .. } =
                                        *object
                                    {
                                        context.start(OpInFlight::new_with_dynamic(
                                            Opcode::InternalMethodCall,
                                            vec![Argument::Object(object), Argument::Namestring(resolved_name)],
                                            flags.arg_count(),
                                            &[
                                                ResolveBehaviour::Placeholder,
                                                ResolveBehaviour::Placeholder,
                                                ResolveBehaviour::TermArg,
                                                ResolveBehaviour::TermArg,
                                                ResolveBehaviour::TermArg,
                                                ResolveBehaviour::TermArg,
                                                ResolveBehaviour::TermArg,
                                                ResolveBehaviour::TermArg,
                                                ResolveBehaviour::TermArg,
                                                ResolveBehaviour::TermArg,
                                            ],
                                        ))
                                    } else if let Object::FieldUnit(ref field) = *object {
                                        let value = self.do_field_read(field)?;
                                        context.last_op()?.arguments.push(Argument::Object(value));
                                    } else {
                                        context.last_op()?.arguments.push(Argument::Object(object));
                                    }
                                }
                                Err(err) => Err(err)?,
                            }
                        }
                        ResolveBehaviour::AsPackageElements => {
                            context
                                .last_op()?
                                .arguments
                                .push(Argument::Object(Object::String(name.to_string()).wrap()));
                        }
                        ResolveBehaviour::Placeholder => {
                            return Err(AmlError::InvalidDataTable);
                        }
                    }
                }

                Opcode::Add
                | Opcode::Subtract
                | Opcode::Multiply
                | Opcode::ShiftLeft
                | Opcode::ShiftRight
                | Opcode::Mod
                | Opcode::Nand
                | Opcode::And
                | Opcode::Or
                | Opcode::Nor
                | Opcode::Xor
                | Opcode::Concat => {
                    context.start(OpInFlight::new(
                        opcode,
                        &[ResolveBehaviour::TermArg, ResolveBehaviour::TermArg, ResolveBehaviour::Target],
                    ));
                }

                Opcode::Divide => context.start(OpInFlight::new(
                    Opcode::Divide,
                    &[
                        ResolveBehaviour::TermArg,
                        ResolveBehaviour::TermArg,
                        ResolveBehaviour::Target,
                        ResolveBehaviour::Target,
                    ],
                )),
                Opcode::Increment | Opcode::Decrement => {
                    context.start(OpInFlight::new(opcode, &[ResolveBehaviour::SuperName]))
                }
                Opcode::Not => context
                    .start(OpInFlight::new(Opcode::Not, &[ResolveBehaviour::TermArg, ResolveBehaviour::Target])),
                Opcode::FindSetLeftBit | Opcode::FindSetRightBit => {
                    context.start(OpInFlight::new(opcode, &[ResolveBehaviour::TermArg, ResolveBehaviour::Target]))
                }
                Opcode::DerefOf => context.start(OpInFlight::new(opcode, &[ResolveBehaviour::TermArg])),
                Opcode::ConcatRes => context.start(OpInFlight::new(
                    opcode,
                    &[ResolveBehaviour::TermArg, ResolveBehaviour::TermArg, ResolveBehaviour::Target],
                )),
                Opcode::SizeOf => context.start(OpInFlight::new(opcode, &[ResolveBehaviour::SuperName])),
                Opcode::Index => context.start(OpInFlight::new(
                    opcode,
                    &[ResolveBehaviour::TermArg, ResolveBehaviour::TermArg, ResolveBehaviour::Target],
                )),
                Opcode::Match => context.start(OpInFlight::new(opcode, &[
                    ResolveBehaviour::TermArg, ResolveBehaviour::Placeholder,
                    ResolveBehaviour::TermArg, ResolveBehaviour::Placeholder,
                    ResolveBehaviour::TermArg, ResolveBehaviour::TermArg,
                ])),

                Opcode::CreateBitField
                | Opcode::CreateByteField
                | Opcode::CreateWordField
                | Opcode::CreateDWordField
                | Opcode::CreateQWordField => {
                    context.start(OpInFlight::new(opcode, &[ResolveBehaviour::TermArg; 2]))
                }
                Opcode::CreateField => {
                    context.start(OpInFlight::new(Opcode::CreateField, &[ResolveBehaviour::TermArg; 3]))
                }

                Opcode::LNot => context.start(OpInFlight::new(opcode, &[ResolveBehaviour::TermArg])),
                Opcode::LAnd
                | Opcode::LOr
                | Opcode::LNotEqual
                | Opcode::LLessEqual
                | Opcode::LGreaterEqual
                | Opcode::LEqual
                | Opcode::LGreater
                | Opcode::LLess => {
                    context.start(OpInFlight::new(opcode, &[ResolveBehaviour::TermArg; 2]));
                }

                Opcode::ToBuffer | Opcode::ToDecimalString | Opcode::ToHexString | Opcode::ToInteger => {
                    context.start(OpInFlight::new(opcode, &[ResolveBehaviour::TermArg, ResolveBehaviour::Target]))
                }
                Opcode::ToString => context.start(OpInFlight::new(
                    opcode,
                    &[ResolveBehaviour::TermArg, ResolveBehaviour::TermArg, ResolveBehaviour::Target],
                )),

                Opcode::ObjectType => context.start(OpInFlight::new(opcode, &[ResolveBehaviour::SuperName])),
                Opcode::CopyObject => context.start(OpInFlight::new(opcode,
                    &[ResolveBehaviour::TermArg, ResolveBehaviour::SuperName])),
                Opcode::Mid => context.start(OpInFlight::new(
                    Opcode::Mid,
                    &[
                        ResolveBehaviour::TermArg,
                        ResolveBehaviour::TermArg,
                        ResolveBehaviour::TermArg,
                        ResolveBehaviour::Target,
                    ],
                )),
                Opcode::If => {
                    let start_pc = context.current_block.pc;
                    let then_length = context.pkglength()?;
                    context.start(OpInFlight::new_with(
                        Opcode::If,
                        vec![Argument::TrackedPc(start_pc), Argument::PkgLength(then_length)],
                        &[ResolveBehaviour::Placeholder, ResolveBehaviour::Placeholder, ResolveBehaviour::TermArg],
                    ));
                }
                Opcode::Else => return Err(AmlError::ElseFoundWithoutCorrespondingIf),
                Opcode::While => {
                    let start_pc = context.current_block.pc;
                    let pkg_length = context.pkglength()?;
                    let remaining_length = pkg_length - (context.current_block.pc - start_pc);
                    context.start_new_block(
                        BlockKind::While { start_pc: context.current_block.pc },
                        remaining_length,
                    )?;
                    context.start(OpInFlight::new(Opcode::While, &[ResolveBehaviour::TermArg]));
                }
                Opcode::Continue => {
                    if let BlockKind::While { start_pc } = &context.current_block.kind {
                        context.current_block.pc = *start_pc;
                    } else {
                        loop {
                            let Some(block) = context.block_stack.pop() else {
                                Err(AmlError::ContinueOutsideOfWhile)?
                            };
                            if let BlockKind::While { start_pc } = block.kind {
                                context.current_block.pc = start_pc;
                                break;
                            }
                        }
                    }
                    context.start(OpInFlight::new(Opcode::While, &[ResolveBehaviour::TermArg]));
                }
                Opcode::Break => {
                    if let BlockKind::While { .. } = &context.current_block.kind {
                        context.current_block = context.block_stack.pop().ok_or(AmlError::InvalidDataTable)?;
                    } else {
                        loop {
                            let Some(block) = context.block_stack.pop() else {
                                Err(AmlError::BreakOutsideOfWhile)?
                            };
                            if let BlockKind::While { .. } = block.kind {
                                context.current_block = context.block_stack.pop().ok_or(AmlError::InvalidDataTable)?;
                                break;
                            }
                        }
                    }
                }
                Opcode::Return => context.start(OpInFlight::new(Opcode::Return, &[ResolveBehaviour::TermArg])),
                Opcode::Noop => {}
                Opcode::Breakpoint => {
                    self.handler.breakpoint();
                }
                Opcode::Ones => {
                    context.last_op()?.arguments.push(Argument::Object(Object::Integer(self.integer_mask()).wrap()));
                }

                Opcode::InternalMethodCall => return Err(AmlError::InvalidDataTable),
            }
        }
    }

    /// Number of successfully installed dynamic definition blocks.
    pub fn dynamic_table_count(&self) -> usize { self.dynamic_tables.lock().len() }

    /// Commit definitions, parameter assignment and the Load target together.
    fn do_dynamic_load(&self, context: &mut MethodContext, op: OpInFlight) -> Result<(), AmlError> {
        if self.dynamic_loading.load(Ordering::Acquire) {
            return Err(AmlError::LibUnimplemented);
        }
        let mut root = AmlName::root();
        let mut parameter = None;
        let table = if op.op == Opcode::LoadTable {
            let [Argument::Object(signature), Argument::Object(oem), Argument::Object(id),
                Argument::Object(root_path), Argument::Object(parameter_path), Argument::Object(data)] =
                &op.arguments[..] else { return Err(AmlError::InvalidDataTable); };
            let signature = signature.clone().unwrap_transparent_reference();
            let oem = oem.clone().unwrap_transparent_reference();
            let id = id.clone().unwrap_transparent_reference();
            let root_path = root_path.clone().unwrap_transparent_reference();
            let parameter_path = parameter_path.clone().unwrap_transparent_reference();
            let (signature, oem, id) = (signature.as_string()?, oem.as_string()?, id.as_string()?);
            if signature.len() != 4 || oem.len() > 6 || id.len() > 8 ||
                matches!(signature.as_ref(), "DSDT" | "SSDT") {
                return Err(AmlError::InvalidDataTable);
            }
            let Some(table) = self.handler.aml_data_table(&signature, &oem, &id) else {
                context.contribute_arg(Argument::Object(Object::Integer(0).wrap()));
                context.retire_op(op);
                return Ok(());
            };
            let root_path = root_path.as_string()?;
            if !root_path.is_empty() {
                let name = AmlName::from_str(&root_path)?;
                root = self.namespace.lock().search_for_level(&name, &context.current_scope)?
                    .resolve(&context.current_scope)?;
            }
            if !self.namespace.lock().has_level(&root) { return Err(AmlError::LevelDoesNotExist(root)); }
            let parameter_path = parameter_path.as_string()?;
            if !parameter_path.is_empty() {
                let name = AmlName::from_str(&parameter_path)?;
                let scope = if parameter_path.starts_with('^') { &context.current_scope } else { &root };
                parameter = Some((name.resolve(scope)?, data.clone()));
            }
            table.to_vec()
        } else {
            let [Argument::Object(source), _target] = &op.arguments[..] else { return Err(AmlError::InvalidDataTable); };
            let source = source.clone().unwrap_transparent_reference();
            match &*source {
                Object::Buffer(data) => data.clone(),
                Object::FieldUnit(field) => self.do_field_read(field)?.as_buffer()?.to_vec(),
                Object::OpRegion(region) if matches!(region.space, RegionSpace::SystemMemory | RegionSpace::DataTable(_)) => {
                    if region.length < 36 { return Err(AmlError::InvalidDataTable); }
                    let mut data = Vec::new();
                    for offset in 0..36 {
                        data.push(self.do_native_region_read(region, offset, 1)? as u8);
                    }
                    let length = u32::from_le_bytes(data[4..8].try_into().unwrap()) as usize;
                    if !(36..=1024 * 1024).contains(&length) || length as u64 > region.length {
                        return Err(AmlError::InvalidDataTable);
                    }
                    data.reserve(length - 36);
                    for offset in 36..length {
                        data.push(self.do_native_region_read(region, offset, 1)? as u8);
                    }
                    data
                }
                _ => return Err(AmlError::InvalidDataTable),
            }
        };
        if table.len() < 36 { return Err(AmlError::InvalidDataTable); }
        let length = u32::from_le_bytes(table[4..8].try_into().unwrap()) as usize;
        if !(36..=1024 * 1024).contains(&length) || length > table.len() ||
            (op.op == Opcode::Load && &table[..4] != b"SSDT") ||
            table[..length].iter().fold(0u8, |sum, b| sum.wrapping_add(*b)) != 0 {
            return Err(AmlError::InvalidDataTable);
        }
        let mut nested = unsafe { MethodContext::new_from_table(&table[36..length]) };
        nested.current_scope = root;
        let result = Object::Integer(self.integer_mask()).wrap();
        self.namespace_transaction(&table[..length], || {
            self.do_execute_method(nested)?;
            if let Some((path, data)) = parameter {
                let target = self.namespace.lock().get(path)?;
                self.do_store(&Argument::Object(target), data)?;
            }
            if op.op == Opcode::Load {
                self.do_store(&op.arguments[1], result.clone())?;
            }
            Ok(())
        })?;
        context.contribute_arg(Argument::Object(result));
        context.retire_op(op);
        Ok(())
    }

    fn parse_field_list(
        &self,
        context: &mut MethodContext,
        kind: FieldUnitKind,
        start_pc: usize,
        pkg_length: usize,
        flags: u8,
    ) -> Result<(), AmlError> {
        const RESERVED_FIELD: u8 = 0x00;
        const ACCESS_FIELD: u8 = 0x01;
        const CONNECT_FIELD: u8 = 0x02;
        const EXTENDED_ACCESS_FIELD: u8 = 0x03;

        let mut field_offset = 0usize;
        let mut flags = flags;
        let mut access_attribute = 0;
        let smbus = matches!(&kind, FieldUnitKind::Normal { region } if
            matches!(&**region, Object::OpRegion(r) if r.space == RegionSpace::SmBus));
        if flags & 0x80 != 0 || (flags >> 5) & 3 == 3 { return Err(AmlError::InvalidFieldFlags); }
        FieldFlags(flags).access_type()?;
        let end = start_pc.checked_add(pkg_length).ok_or(AmlError::IndexOutOfBounds)?;
        if end > context.current_block.stream().len() || end < context.current_block.pc {
            return Err(AmlError::IndexOutOfBounds);
        }
        while context.current_block.pc < end {
            self.handler.aml_checkpoint()?;
            match context.next()? {
                RESERVED_FIELD => {
                    let length = context.pkglength()?;
                    field_offset = field_offset.checked_add(length).ok_or(AmlError::IndexOutOfBounds)?;
                }
                ACCESS_FIELD => {
                    /*
                     * These aren't actually fields themselves, but are created by `AccessAs` AML
                     * elements. They change the access type and attributes for remaining fields in
                     * the list.
                     */
                    let access_type = context.next()?;
                    let access_attrib = context.next()?;
                    if smbus {
                        if access_type != 5 || !ec::valid_smbus_attribute(access_attrib) {
                            return Err(AmlError::InvalidFieldFlags);
                        }
                    } else if access_type > 4 || access_attrib != 0 {
                        return Err(AmlError::LibUnimplemented);
                    }
                    flags = (flags & 0xf0) | access_type;
                    access_attribute = access_attrib;
                }
                CONNECT_FIELD => {
                    // TODO: either consume a namestring or `BufferData` (it's not
                    // clear what a buffer data acc is lmao)
                    return Err(AmlError::LibUnimplemented);
                }
                EXTENDED_ACCESS_FIELD => {
                    return Err(AmlError::LibUnimplemented);
                }
                _ => {
                    context.current_block.pc -= 1;
                    // TODO: this should only ever be a nameseg really...
                    let field_name = context.namestring()?;
                    let field_length = context.pkglength()?;

                    let field = Object::FieldUnit(FieldUnit {
                        kind: kind.clone(),
                        bit_index: field_offset,
                        bit_length: field_length,
                        flags: FieldFlags(flags),
                        access_attribute,
                    });
                    self.namespace.lock().insert(field_name.resolve(&context.current_scope)?, field.wrap())?;

                    field_offset = field_offset.checked_add(field_length).ok_or(AmlError::IndexOutOfBounds)?;
                }
            }
        }

        if context.current_block.pc != end { return Err(AmlError::IndexOutOfBounds); }
        Ok(())
    }

    fn do_match(&self, context: &mut MethodContext, op: OpInFlight) -> Result<(), AmlError> {
        let [Argument::Object(package), Argument::ByteData(first), Argument::Object(a),
            Argument::ByteData(second), Argument::Object(b), Argument::Object(start)] = &op.arguments[..]
            else { return Err(AmlError::InvalidMatchOperator); };
        let package = package.clone().unwrap_transparent_reference();
        let Object::Package(elements) = &*package else {
            return Err(AmlError::ObjectNotOfExpectedType { expected: ObjectType::Package, got: package.typ() });
        };
        let start = start.clone().unwrap_transparent_reference().as_integer()?;
        let a = a.clone().unwrap_transparent_reference();
        let b = b.clone().unwrap_transparent_reference();
        let compare = |element: &WrappedObject, operator: u8, operand: &WrappedObject| -> bool {
            use core::cmp::Ordering::*;
            if operator == 0 { return true; }
            let element = element.clone().unwrap_transparent_reference();
            let comparison = match (&*element, &**operand) {
                (Object::Integer(x), Object::Integer(y)) => Some(x.cmp(y)),
                (Object::Buffer(x), Object::Buffer(y)) => Some(x.cmp(y)),
                (Object::String(x), Object::String(y)) => Some(x.cmp(y)),
                (Object::Buffer(_) | Object::String(_), Object::Integer(y)) =>
                    element.to_integer(if self.dsdt_revision >= 2 { 8 } else { 4 }).ok().map(|x| x.cmp(y)),
                _ => None,
            };
            match (operator, comparison) {
                (1, Some(Equal)) | (2, Some(Less | Equal)) | (3, Some(Less)) |
                (4, Some(Greater | Equal)) | (5, Some(Greater)) => true,
                _ => false,
            }
        };
        let mut result = if self.dsdt_revision >= 2 { u64::MAX } else { u32::MAX as u64 };
        for (i, element) in elements.iter().enumerate().skip(usize::try_from(start).unwrap_or(usize::MAX)) {
            self.handler.aml_checkpoint()?;
            if compare(element, *first, &a) && compare(element, *second, &b) {
                result = i as u64;
                break;
            }
        }
        context.contribute_arg(Argument::Object(Object::Integer(result).wrap()));
        context.retire_op(op);
        Ok(())
    }

    fn do_copy_object(&self, context: &mut MethodContext, op: OpInFlight) -> Result<(), AmlError> {
        let [Argument::Object(source), Argument::Object(target)] = &op.arguments[..]
            else { return Err(AmlError::LibUnimplemented); };
        // Copy the value, including independent nested package objects; never
        // copy references to mutable package elements by accident.
        fn copy<H: Handler>(interpreter: &Interpreter<H>, value: &WrappedObject, depth: usize)
            -> Result<WrappedObject, AmlError> {
            interpreter.handler.aml_checkpoint()?;
            if depth >= 64 { return Err(AmlError::ExecutionLimit); }
            let value = value.clone().unwrap_transparent_reference();
            Ok(match &*value {
                Object::Package(elements) => Object::Package(elements.iter().map(|e|
                    copy(interpreter, e, depth + 1)).collect::<Result<Vec<_>, _>>()?),
                Object::Integer(_) | Object::String(_) | Object::Buffer(_) |
                Object::Uninitialized => (*value).clone(),
                _ => return Err(AmlError::LibUnimplemented),
            }.wrap())
        }
        let value = copy(self, source, 0)?;
        let token = self.object_token.lock();
        let destination = target.clone().unwrap_transparent_reference();
        if !matches!(&*destination, Object::Integer(_) | Object::String(_) |
            Object::Buffer(_) | Object::Package(_) | Object::Uninitialized) {
            return Err(AmlError::LibUnimplemented);
        }
        self.record_change(&destination)?;
        unsafe { *destination.gain_mut(&token) = (*value).clone(); }
        context.contribute_arg(Argument::Object(value));
        context.retire_op(op);
        Ok(())
    }

    fn integer_mask(&self) -> u64 { if self.dsdt_revision >= 2 { u64::MAX } else { u32::MAX as u64 } }

    fn do_binary_maths(&self, context: &mut MethodContext, op: OpInFlight) -> Result<(), AmlError> {
        let [Argument::Object(left), Argument::Object(right), target] = &op.arguments[0..3] else { panic!() };
        let target2 = if op.op == Opcode::Divide { Some(&op.arguments[3]) } else { None };

        let left = left.clone().unwrap_transparent_reference().as_integer()? & self.integer_mask();
        let right = right.clone().unwrap_transparent_reference().as_integer()? & self.integer_mask();

        if matches!(op.op, Opcode::Divide | Opcode::Mod) && right == 0 {
            return Err(AmlError::DivideByZero);
        }
        let result = match op.op {
            Opcode::Add => left.wrapping_add(right),
            Opcode::Subtract => left.wrapping_sub(right),
            Opcode::Multiply => left.wrapping_mul(right),
            Opcode::Divide => {
                self.do_store(target, Object::Integer(left % right).wrap())?;
                left / right
            }
            Opcode::ShiftLeft => if right >= 64 { 0 } else { left << right },
            Opcode::ShiftRight => if right >= 64 { 0 } else { left >> right },
            Opcode::Mod => left.wrapping_rem(right),
            Opcode::Nand => !(left & right),
            Opcode::And => left & right,
            Opcode::Or => left | right,
            Opcode::Nor => !(left | right),
            Opcode::Xor => left ^ right,
            _ => panic!(),
        };

        let result = Object::Integer(result & self.integer_mask()).wrap();
        let result = self.do_store(target2.unwrap_or(target), result)?;
        context.contribute_arg(Argument::Object(result));
        context.retire_op(op);
        Ok(())
    }

    fn do_unary_maths(&self, context: &mut MethodContext, op: OpInFlight) -> Result<(), AmlError> {
        let [Argument::Object(operand), target] = &op.arguments[..] else { return Err(AmlError::InvalidFieldFlags); };
        let operand = operand.clone().unwrap_transparent_reference().as_integer()?;
        let width = if self.dsdt_revision >= 2 { 64 } else { 32 };
        let operand = if width == 32 { operand & u32::MAX as u64 } else { operand };

        let result = match op.op {
            Opcode::FindSetLeftBit => {
                if operand == 0 {
                    0
                } else {
                    /*
                     * This is a particularly important place to respect the integer width as set
                     * by the DSDT revision.
                     */
                    (64 - operand.leading_zeros()) as u64
                }
            }
            Opcode::FindSetRightBit => {
                if operand == 0 {
                    0
                } else {
                    (operand.trailing_zeros() + 1) as u64
                }
            }
            Opcode::Not => if width == 32 { (!operand) & u32::MAX as u64 } else { !operand },
            _ => panic!(),
        };

        let result = self.do_store(target, Object::Integer(result).wrap())?;
        context.contribute_arg(Argument::Object(result));
        context.retire_op(op);
        Ok(())
    }

    fn do_logical_op(&self, context: &mut MethodContext, op: OpInFlight) -> Result<(), AmlError> {
        if op.op == Opcode::LNot {
            let [Argument::Object(operand)] = &op.arguments[..] else { panic!() };
            let operand = operand.clone().unwrap_transparent_reference().as_integer()?;
            let result = if operand == 0 { self.integer_mask() } else { 0 };

            context.contribute_arg(Argument::Object(Object::Integer(result).wrap()));
            context.retire_op(op);
            return Ok(());
        }

        let [Argument::Object(left), Argument::Object(right)] = &op.arguments[..] else { panic!() };
        let left = left.clone().unwrap_transparent_reference();
        let right = right.clone().unwrap_transparent_reference();

        // Logical comparisons are typed; strings and buffers must not be
        // truncated to four bytes or indexed beyond a fixed temporary.
        let (left, right) = match *left {
            Object::Integer(left) => (left, right.as_integer()?),
            Object::String(ref left) => {
                if matches!(op.op, Opcode::LAnd | Opcode::LOr) {
                    return Err(AmlError::InvalidOperationOnObject { op: Operation::LogicalOp, typ: ObjectType::String });
                }
                let ordering = left.as_str().cmp(right.as_string()?.as_ref());
                ((ordering as i8 + 1) as u64, 1)
            }
            Object::Buffer(ref left) => {
                if matches!(op.op, Opcode::LAnd | Opcode::LOr) {
                    return Err(AmlError::InvalidOperationOnObject { op: Operation::LogicalOp, typ: ObjectType::Buffer });
                }
                let ordering = left.as_slice().cmp(right.as_buffer()?);
                ((ordering as i8 + 1) as u64, 1)
            }
            _ => Err(AmlError::InvalidOperationOnObject { op: Operation::LogicalOp, typ: left.typ() })?,
        };

        let result = match op.op {
            Opcode::LAnd => (left > 0) && (right > 0),
            Opcode::LOr => (left > 0) || (right > 0),
            Opcode::LNotEqual => left != right,
            Opcode::LLessEqual => left <= right,
            Opcode::LGreaterEqual => left >= right,
            Opcode::LEqual => left == right,
            Opcode::LGreater => left > right,
            Opcode::LLess => left < right,
            _ => panic!(),
        };
        let result = if result { Object::Integer(self.integer_mask()) } else { Object::Integer(0) };

        context.contribute_arg(Argument::Object(result.wrap()));
        context.retire_op(op);
        Ok(())
    }

    fn do_to_buffer(&self, context: &mut MethodContext, op: OpInFlight) -> Result<(), AmlError> {
        let [Argument::Object(operand), target] = &op.arguments[..] else { panic!() };
        let operand = operand.clone().unwrap_transparent_reference();

        let result = match *operand {
            Object::Buffer(ref bytes) => Object::Buffer(bytes.clone()),
            Object::Integer(value) => {
                if self.dsdt_revision >= 2 {
                    Object::Buffer(value.to_le_bytes().to_vec())
                } else {
                    Object::Buffer((value as u32).to_le_bytes().to_vec())
                }
            }
            Object::String(ref value) => {
                // XXX: an empty string is converted to an empty buffer, *without* the null-terminator
                if value.is_empty() {
                    Object::Buffer(vec![])
                } else {
                    let mut bytes = value.as_bytes().to_vec();
                    bytes.push(b'\0');
                    Object::Buffer(bytes)
                }
            }
            _ => Err(AmlError::InvalidOperationOnObject { op: Operation::ToBuffer, typ: operand.typ() })?,
        }
        .wrap();

        let result = self.do_store(target, result)?;
        context.contribute_arg(Argument::Object(result));
        context.retire_op(op);
        Ok(())
    }

    fn do_to_integer(&self, context: &mut MethodContext, op: OpInFlight) -> Result<(), AmlError> {
        let [Argument::Object(operand), target] = &op.arguments[..] else { panic!() };
        let operand = operand.clone().unwrap_transparent_reference();

        let result = match *operand {
            Object::Integer(value) => Object::Integer(value),
            Object::Buffer(ref bytes) => {
                /*
                 * The spec says this should respect the revision of the current definition block.
                 * Apparently, the NT interpreter always uses the first 8 bytes of the buffer.
                 */
                let mut to_interpret = [0u8; 8];
                (to_interpret[0..usize::min(bytes.len(), 8)]).copy_from_slice(bytes);
                Object::Integer(u64::from_le_bytes(to_interpret))
            }
            Object::String(ref value) => {
                /*
                 * This is about the same level of effort as ACPICA puts in. The uACPI test suite
                 * has tests that this fails - namely because of support for octal, signs, strings
                 * that won't fit in a `u64` etc. We probably need to write a more robust parser
                 * 'real' parser to handle those cases.
                 */
                if let Some(value) = value.strip_prefix("0x") {
                    let parsed = u64::from_str_radix(value, 16).map_err(|_| {
                        AmlError::InvalidOperationOnObject { op: Operation::ToInteger, typ: ObjectType::String }
                    })?;
                    Object::Integer(parsed)
                } else {
                    let parsed = str::parse::<u64>(value).map_err(|_| AmlError::InvalidOperationOnObject {
                        op: Operation::ToInteger,
                        typ: ObjectType::String,
                    })?;
                    Object::Integer(parsed)
                }
            }
            _ => Err(AmlError::InvalidOperationOnObject { op: Operation::ToBuffer, typ: operand.typ() })?,
        }
        .wrap();

        let result = self.do_store(target, result)?;
        context.contribute_arg(Argument::Object(result));
        context.retire_op(op);
        Ok(())
    }

    fn do_to_string(&self, context: &mut MethodContext, op: OpInFlight) -> Result<(), AmlError> {
        let [Argument::Object(source), Argument::Object(length), target] = &op.arguments[..] else { panic!() };
        let source = source.clone().unwrap_transparent_reference();
        let source = source.as_buffer()?;
        let length = length.clone().unwrap_transparent_reference().as_integer()? as usize;

        let result = if source.is_empty() {
            Object::String(String::new())
        } else {
            let mut buffer = source.split(|b| *b == b'\0').next().unwrap_or(&[]);
            if length < usize::MAX {
                buffer = &buffer[0..usize::min(length, buffer.len())];
            }
            let string = str::from_utf8(buffer).map_err(|_| AmlError::InvalidOperationOnObject {
                op: Operation::ToString,
                typ: ObjectType::Buffer,
            })?;
            Object::String(string.to_string())
        }
        .wrap();

        let result = self.do_store(target, result)?;
        context.contribute_arg(Argument::Object(result));
        context.retire_op(op);
        Ok(())
    }

    /// Perform a `ToDecimalString` or `ToHexString` operation
    fn do_to_dec_hex_string(&self, context: &mut MethodContext, op: OpInFlight) -> Result<(), AmlError> {
        let [Argument::Object(operand), target] = &op.arguments[..] else { panic!() };
        let operand = operand.clone().unwrap_transparent_reference();

        let result = match *operand {
            Object::String(ref value) => Object::String(value.clone()),
            Object::Integer(value) => match op.op {
                Opcode::ToDecimalString => Object::String(value.to_string()),
                Opcode::ToHexString => Object::String(alloc::format!("{value:#x}")),
                _ => panic!(),
            },
            Object::Buffer(ref bytes) => {
                if bytes.is_empty() {
                    Object::String(String::new())
                } else {
                    let mut string = String::new();
                    for byte in bytes {
                        let as_str = match op.op {
                            Opcode::ToDecimalString => alloc::format!("{byte},"),
                            Opcode::ToHexString => alloc::format!("{byte:#04X},"),
                            _ => panic!(),
                        };
                        string.push_str(&as_str);
                    }
                    // Remove last comma, if present
                    if !string.is_empty() {
                        string.pop();
                    }
                    Object::String(string)
                }
            }
            _ => Err(AmlError::InvalidOperationOnObject { op: Operation::ToDecOrHexString, typ: operand.typ() })?,
        }
        .wrap();

        let result = self.do_store(target, result)?;
        context.contribute_arg(Argument::Object(result));
        context.retire_op(op);
        Ok(())
    }

    fn do_mid(&self, context: &mut MethodContext, op: OpInFlight) -> Result<(), AmlError> {
        let [Argument::Object(source), Argument::Object(index), Argument::Object(length), target] =
            &op.arguments[..]
        else {
            panic!()
        };
        let index = index.clone().unwrap_transparent_reference().as_integer()? as usize;
        let length = length.clone().unwrap_transparent_reference().as_integer()? as usize;

        let result = match **source {
            Object::String(ref string) => {
                if index >= string.len() {
                    Object::String(String::new())
                } else {
                    let upper = index.saturating_add(length).min(string.len());
                    let chars = string.get(index..upper).ok_or(AmlError::IndexOutOfBounds)?;
                    Object::String(String::from(chars))
                }
            }
            Object::Buffer(ref buffer) => {
                if index >= buffer.len() {
                    Object::Buffer(vec![])
                } else {
                    let upper = index.saturating_add(length).min(buffer.len());
                    let bytes = &buffer[index..upper];
                    Object::Buffer(bytes.to_vec())
                }
            }
            _ => Err(AmlError::InvalidOperationOnObject { op: Operation::Mid, typ: source.typ() })?,
        }
        .wrap();

        self.do_store(target, result.clone())?;
        context.contribute_arg(Argument::Object(result));
        context.retire_op(op);
        Ok(())
    }

    fn do_concat(&self, context: &mut MethodContext, op: OpInFlight) -> Result<(), AmlError> {
        let [Argument::Object(source1), Argument::Object(source2), target] = &op.arguments[..] else { panic!() };
        let source1 = source1.clone().unwrap_transparent_reference();
        let source2 = source2.clone().unwrap_transparent_reference();

        fn resolve_as_string(obj: &Object) -> String {
            match obj {
                Object::Uninitialized => "[Uninitialized Object]".to_string(),
                Object::Buffer(bytes) => String::from_utf8_lossy(bytes).into_owned(),
                Object::BufferField { .. } => "[Buffer Field]".to_string(),
                Object::Device => "[Device]".to_string(),
                Object::Event(_) => "[Event]".to_string(),
                Object::FieldUnit(_) => "[Field]".to_string(),
                Object::Integer(value) => value.to_string(),
                Object::Method { .. } | Object::NativeMethod { .. } => "[Control Method]".to_string(),
                Object::Mutex { .. } => "[Mutex]".to_string(),
                Object::Reference { inner, .. } => resolve_as_string(&(inner.clone().unwrap_reference())),
                Object::OpRegion(_) => "[Operation Region]".to_string(),
                Object::Package(_) => "[Package]".to_string(),
                Object::PowerResource { .. } => "[Power Resource]".to_string(),
                Object::Processor { .. } => "[Processor]".to_string(),
                // TODO: what even is one of these??
                Object::RawDataBuffer => "[Raw Data Buffer]".to_string(),
                Object::String(value) => value.clone(),
                Object::ThermalZone => "[Thermal Zone]".to_string(),
                Object::Debug => "[Debug Object]".to_string(),
            }
        }

        let result = match source1.typ() {
            ObjectType::Integer => {
                let source1 = source1.as_integer()?;
                let source2 = source2.to_integer(if self.dsdt_revision >= 2 { 8 } else { 4 })?;
                let mut buffer = Vec::new();
                if self.dsdt_revision >= 2 {
                    buffer.extend_from_slice(&source1.to_le_bytes());
                    buffer.extend_from_slice(&source2.to_le_bytes());
                } else {
                    buffer.extend_from_slice(&(source1 as u32).to_le_bytes());
                    buffer.extend_from_slice(&(source2 as u32).to_le_bytes());
                }
                Object::Buffer(buffer).wrap()
            }
            ObjectType::Buffer => {
                let mut buffer = source1.as_buffer()?.to_vec();
                buffer.extend(source2.to_buffer(if self.dsdt_revision >= 2 { 8 } else { 4 })?);
                Object::Buffer(buffer).wrap()
            }
            _ => {
                let source1 = resolve_as_string(&source1);
                let source2 = resolve_as_string(&source2);
                Object::String(source1 + &source2).wrap()
            }
        };

        let result = self.do_store(target, result)?;
        context.contribute_arg(Argument::Object(result));
        context.retire_op(op);
        Ok(())
    }

    fn do_from_bcd(&self, context: &mut MethodContext, op: OpInFlight) -> Result<(), AmlError> {
        let [Argument::Object(value), target] = &op.arguments[..] else { return Err(AmlError::InvalidFieldFlags); };
        let mut value = value.clone().unwrap_transparent_reference().as_integer()? & self.integer_mask();

        let mut result = 0u64;
        let mut i = 1u64;
        while value > 0 {
            let digit = value & 0x0f;
            if digit > 9 { return Err(AmlError::InvalidDataTable); }
            result += digit * i;
            i *= 10;
            value >>= 4;
        }

        let result = self.do_store(target, Object::Integer(result & self.integer_mask()).wrap())?;
        context.contribute_arg(Argument::Object(result));
        context.retire_op(op);
        Ok(())
    }

    fn do_to_bcd(&self, context: &mut MethodContext, op: OpInFlight) -> Result<(), AmlError> {
        let [Argument::Object(value), target] = &op.arguments[..] else { return Err(AmlError::InvalidFieldFlags); };
        let mut value = value.clone().unwrap_transparent_reference().as_integer()? & self.integer_mask();

        let mut result = 0u64;
        let mut i = 0;
        let digits = if self.dsdt_revision >= 2 { 16 } else { 8 };
        while value > 0 {
            if i >= digits { return Err(AmlError::IndexOutOfBounds); }
            result |= (value % 10) << (4 * i);
            value /= 10;
            i += 1;
        }

        let result = self.do_store(target, Object::Integer(result).wrap())?;
        context.contribute_arg(Argument::Object(result));
        context.retire_op(op);
        Ok(())
    }

    fn do_size_of(&self, context: &mut MethodContext, op: OpInFlight) -> Result<(), AmlError> {
        let [Argument::Object(object)] = &op.arguments[..] else { panic!() };
        let object = object.clone().unwrap_transparent_reference();

        let result = match *object {
            Object::Buffer(ref buffer) => buffer.len(),
            Object::String(ref str) => str.len(),
            Object::Package(ref package) => package.len(),
            _ => Err(AmlError::InvalidOperationOnObject { op: Operation::SizeOf, typ: object.typ() })?,
        };

        context.contribute_arg(Argument::Object(Object::Integer(result as u64).wrap()));
        context.retire_op(op);
        Ok(())
    }

    fn do_index(&self, context: &mut MethodContext, op: OpInFlight) -> Result<(), AmlError> {
        let [Argument::Object(object), Argument::Object(index_value), target] = &op.arguments[..] else {
            panic!()
        };
        let object = object.clone().unwrap_transparent_reference();
        let index_value = index_value.clone().unwrap_transparent_reference().as_integer()?;

        let result = match *object {
            Object::Buffer(ref buffer) => {
                if index_value as usize >= buffer.len() {
                    Err(AmlError::IndexOutOfBounds)?
                }

                Object::Reference {
                    kind: ReferenceKind::RefOf,
                    inner: Object::BufferField {
                        buffer: object.clone(),
                        offset: index_value as usize * 8,
                        length: 8,
                    }
                    .wrap(),
                }
            }
            Object::String(ref string) => {
                if index_value as usize >= string.len() {
                    Err(AmlError::IndexOutOfBounds)?
                }

                Object::Reference {
                    kind: ReferenceKind::RefOf,
                    inner: Object::BufferField {
                        buffer: object.clone(),
                        offset: index_value as usize * 8,
                        length: 8,
                    }
                    .wrap(),
                }
            }
            Object::Package(ref package) => {
                let Some(element) = package.get(index_value as usize) else { Err(AmlError::IndexOutOfBounds)? };
                Object::Reference { kind: ReferenceKind::RefOf, inner: element.clone() }
            }
            _ => Err(AmlError::IndexOutOfBounds)?,
        }
        .wrap();

        self.do_store(target, result.clone())?;
        context.contribute_arg(Argument::Object(result));
        context.retire_op(op);
        Ok(())
    }

    fn do_store(&self, target: &Argument, object: WrappedObject) -> Result<WrappedObject, AmlError> {
        let object = object.unwrap_transparent_reference();
        // Hardware field access may evaluate AML (e.g. PCI bridge methods).
        // Never hold the object mutation token across those calls.
        if let Argument::Object(destination) = target {
            if let Object::FieldUnit(field) = &**destination {
                if Self::smbus_region(field).is_some() {
                    let data: [u8; 34] = object.as_buffer()?.try_into()
                        .map_err(|_| AmlError::InvalidFieldFlags)?;
                    return self.smbus_transaction(field, true, data);
                }
                self.do_field_write(field, object.clone())?;
                return Ok(object);
            }
            if core::ptr::eq(&**destination, &*object) { return Ok(object); }
            self.record_change(destination)?;
        }
        let token = self.object_token.lock();

        /*
         * TODO: stores should do more implicit conversion to the type of the destination in some
         * cases, in line with section 19.3.5 of the spec. It's not clear what existing
         * interpreters do - NT may just be memcpying objects over each other...
         *
         * TODO: stores to fields with `BufferAcc` can actually return a value of the store that
         * differs from what was written into the field. This is used for complex field types with
         * a write-then-read pattern. The return value is then used as the 'result' of the storing
         * expression.
         */
        let to_return = object.clone();

        match target {
            Argument::Null => {}
            Argument::Object(target) => match unsafe { target.gain_mut(&token) } {
                Object::Integer(target) => match unsafe { object.gain_mut(&token) } {
                    Object::Integer(value) => {
                        *target = *value;
                    }
                    Object::BufferField { .. } => {
                        let mut buffer = [0u8; 8];
                        unsafe { object.gain_mut(&token) }.read_buffer_field(&mut buffer)?;
                        let value = u64::from_le_bytes(buffer);
                        *target = value;
                    }
                    Object::FieldUnit(field) => {
                        // TODO: not sure if we should convert buffers to integers if needed here?
                        *target = self.do_field_read(field)?.as_integer()?;
                    }
                    _ => {
                        let as_integer = object.to_integer(if self.dsdt_revision >= 2 { 8 } else { 4 })?;
                        *target = as_integer;
                    }
                },
                Object::Buffer(target) => {
                    let source = object.to_buffer(if self.dsdt_revision >= 2 { 8 } else { 4 })?;
                    let len = target.len().min(source.len());
                    target[..len].copy_from_slice(&source[..len]);
                    target[len..].fill(0);
                }
                Object::BufferField { .. } => match unsafe { object.gain_mut(&token) } {
                    Object::Integer(value) => {
                        unsafe { target.gain_mut(&token) }.write_buffer_field(&value.to_le_bytes(), &token)?;
                    }
                    Object::Buffer(value) => {
                        unsafe { target.gain_mut(&token) }.write_buffer_field(value.as_slice(), &token)?;
                    }
                    _ => return Err(AmlError::LibUnimplemented),
                },
                Object::FieldUnit(_) => return Err(AmlError::LibUnimplemented),
                Object::Reference { kind, inner } => {
                    match kind {
                        ReferenceKind::RefOf => return Err(AmlError::LibUnimplemented),
                        ReferenceKind::LocalOrArg => {
                            if let Object::Reference { kind: _inner_kind, inner: inner_inner } = &**inner {
                                // TODO: this should store into the reference, potentially doing an
                                // implicit cast
                                unsafe {
                                    *inner_inner.gain_mut(&token) = object.gain_mut(&token).clone();
                                }
                            } else {
                                // Overwrite the value
                                unsafe {
                                    *inner.gain_mut(&token) = object.gain_mut(&token).clone();
                                }
                            }
                        }
                        ReferenceKind::Unresolved => return Err(AmlError::LibUnimplemented),
                    }
                }
                Object::Debug => {
                    self.handler.handle_debug(&object);
                }
                _ => return Err(AmlError::LibUnimplemented),
            },

            Argument::Namestring(_) => return Err(AmlError::LibUnimplemented),
            Argument::ByteData(_) | Argument::DWordData(_) | Argument::TrackedPc(_) | Argument::PkgLength(_) => {
                panic!()
            }
        }

        Ok(to_return)
    }

    /// Do a read from a field by performing one or more well-formed accesses to the underlying
    /// operation regions, and then shifting and masking the resulting value as appropriate. Will
    /// return either an `Integer` or `Buffer` as appropriate, guided by the size of the field
    /// and expected integer size (as per the DSDT revision).
    // Resolve LockRule before touching any selector. An index or bank access
    // must not drop either lock between selecting and accessing the datum.
    fn requires_lock(field: &FieldUnit, depth: usize) -> Result<bool, AmlError> {
        if depth >= 16 { return Err(AmlError::ExecutionLimit); }
        let nested = |object: &WrappedObject| match &**object {
            Object::FieldUnit(inner) => Self::requires_lock(inner, depth + 1),
            _ => Err(AmlError::InvalidFieldFlags),
        };
        Ok(field.flags.lock_rule() || match &field.kind {
            FieldUnitKind::Normal { .. } => false,
            FieldUnitKind::Bank { bank, .. } => nested(bank)?,
            FieldUnitKind::Index { index, data } => nested(index)? || nested(data)?,
        })
    }

    fn field_transaction<T>(&self, field: &FieldUnit, access: impl FnOnce() -> Result<T, AmlError>)
        -> Result<T, AmlError>
    {
        let global = Self::requires_lock(field, 0)?;
        if global { self.acquire_global_lock(1000)?; }
        // Use a sleeping host mutex: EC and other region handlers can block.
        let result = self.handler.acquire(self.field_mutex, 1000).and_then(|()| {
            let result = access();
            self.handler.release(self.field_mutex);
            result
        });
        if global { self.release_global_lock()?; }
        result
    }

    fn smbus_region(field: &FieldUnit) -> Option<&OpRegion> {
        match &field.kind {
            FieldUnitKind::Normal { region } => match &**region {
                Object::OpRegion(r) if r.space == RegionSpace::SmBus => Some(r),
                _ => None,
            },
            _ => None,
        }
    }

    fn smbus_transaction(&self, field: &FieldUnit, write: bool, data: [u8; 34])
        -> Result<WrappedObject, AmlError>
    {
        self.handler.aml_checkpoint()?;
        // Reads are transactions too, potentially with device side effects.
        if self.dynamic_loading.load(Ordering::Acquire) { return Err(AmlError::HostAccessDenied); }
        let region = Self::smbus_region(field).ok_or(AmlError::InvalidFieldFlags)?;
        if !matches!(field.flags.access_type()?, object::FieldAccessType::Buffer) ||
            field.bit_length != 8 || field.bit_index % 8 != 0 ||
            !ec::valid_smbus_attribute(field.access_attribute) {
            return Err(AmlError::InvalidFieldFlags);
        }
        let offset = field.bit_index / 8;
        if offset as u64 >= region.length || region.base > 0x7fff ||
            (region.base & 255).checked_add(region.length).is_none_or(|end| end > 256) {
            return Err(AmlError::IndexOutOfBounds);
        }
        let owner = self.region_handlers.lock().get(&RegionSpace::SmBus).cloned()
            .ok_or(AmlError::NoHandlerForRegionAccess(RegionSpace::SmBus))?;
        self.field_transaction(field, || {
            let reply = owner.smbus(region, offset, field.access_attribute, write, data)?;
            Ok(Object::Buffer(reply.to_vec()).wrap())
        })
    }

    fn do_field_read(&self, field: &FieldUnit) -> Result<WrappedObject, AmlError> {
        if Self::smbus_region(field).is_some() {
            return self.smbus_transaction(field, false, [0; 34]);
        }
        self.field_transaction(field, || self.read_field(field, 0))
    }

    fn read_field(&self, field: &FieldUnit, depth: usize) -> Result<WrappedObject, AmlError> {
        self.handler.aml_checkpoint()?;
        if Self::smbus_region(field).is_some() { return Err(AmlError::InvalidFieldFlags); }
        if depth >= 16 || field.bit_length > 8 * 1024 * 1024 { return Err(AmlError::ExecutionLimit); }
        if field.bit_length == 0 { return Ok(Object::Integer(0).wrap()); }
        let needs_buffer = if self.dsdt_revision >= 2 { field.bit_length > 64 } else { field.bit_length > 32 };
        let access_width_bits = field.flags.access_type_bytes()? * 8;

        trace!("AML field read. Field = {:?}", field);


        enum Output {
            Integer([u8; 8]),
            Buffer(Vec<u8>),
        }
        let mut output = if needs_buffer {
            if field.bit_length > 8 * 1024 * 1024 { return Err(AmlError::ExecutionLimit); }
            Output::Buffer(vec![0; field.bit_length.div_ceil(8)])
        } else {
            Output::Integer([0; 8])
        };
        let output_bytes = match &mut output {
            Output::Buffer(bytes) => bytes.as_mut_slice(),
            Output::Integer(value) => value,
        };

        // Select the bank/index immediately before each scalar transaction.
        // The host backend owns hardware serialization; discovery has no
        // writable region backend and therefore cannot program selectors.

        /*
         * TODO: it might be worth having a fast path here for reads that don't do weird
         * unaligned accesses, which I'm guessing might be relatively common on real
         * hardware? Eg. single native read + mask
         */

        /*
         * Break the field read into native reads that respect the region's access width.
         * Copy each potentially-unaligned part into the destination's bit range.
         */
        let native_accesses_needed = (field.bit_length + (field.bit_index % access_width_bits))
            .next_multiple_of(access_width_bits)
            / access_width_bits;
        let mut read_so_far = 0;
        for i in 0..native_accesses_needed {
            let aligned_offset = object::align_down(field.bit_index + i * access_width_bits, access_width_bits);
            let raw = self.read_field_datum(field, aligned_offset / 8, access_width_bits / 8, depth)?;
            let src_index = if i == 0 { field.bit_index % access_width_bits } else { 0 };
            let remaining_length = field.bit_length - read_so_far;
            let length = if i == 0 {
                usize::min(remaining_length, access_width_bits - (field.bit_index % access_width_bits))
            } else {
                usize::min(remaining_length, access_width_bits)
            };

            object::copy_bits(&raw.to_le_bytes(), src_index, output_bytes, read_so_far, length);
            read_so_far += length;
        }

        match output {
            Output::Buffer(bytes) => Ok(Object::Buffer(bytes).wrap()),
            Output::Integer(value) => Ok(Object::Integer(u64::from_le_bytes(value)).wrap()),
        }
    }

    fn do_field_write(&self, field: &FieldUnit, value: WrappedObject) -> Result<(), AmlError> {
        // External side effects cannot be rolled back with namespace data.
        if self.dynamic_loading.load(Ordering::Acquire) { return Err(AmlError::HostAccessDenied); }
        self.field_transaction(field, || self.write_field(field, value, 0))
    }

    fn write_field(&self, field: &FieldUnit, value: WrappedObject, depth: usize) -> Result<(), AmlError> {
        self.handler.aml_checkpoint()?;
        if depth >= 16 || field.bit_length > 8 * 1024 * 1024 { return Err(AmlError::ExecutionLimit); }
        if field.bit_length == 0 { return Ok(()); }
        trace!("AML field write. Field = {:?}. Value = {}", field, value);

        let buffer_field;
        let value_bytes = match &*value {
            Object::Integer(value) => &value.to_le_bytes() as &[u8],
            Object::Buffer(bytes) => bytes,
            Object::BufferField { length, .. } => {
                // Firmware _SRS commonly copies a resource BufferField
                // directly into a chipset field. Read its value, not the
                // Buffer object to which the field refers.
                if *length > 8 * 1024 * 1024 { return Err(AmlError::ExecutionLimit); }
                let mut bytes = vec![0; length.div_ceil(8)];
                value.read_buffer_field(&mut bytes)?;
                buffer_field = bytes;
                &buffer_field
            }
            _ => Err(AmlError::ObjectNotOfExpectedType { expected: ObjectType::Integer, got: value.typ() })?,
        };
        let access_width_bits = field.flags.access_type_bytes()? * 8;

        if (field.flags.0 >> 5) & 3 == 3 { return Err(AmlError::InvalidFieldFlags); }


        // TODO: maybe also a fast path for writes

        let native_accesses_needed = (field.bit_length + (field.bit_index % access_width_bits))
            .next_multiple_of(access_width_bits)
            / access_width_bits;
        let mut written_so_far = 0;

        for i in 0..native_accesses_needed {
            let aligned_offset = object::align_down(field.bit_index + i * access_width_bits, access_width_bits);
            let dst_index = if i == 0 { field.bit_index % access_width_bits } else { 0 };

            /*
             * If we're not going to write a whole native access, respect the field's
             * update rule. If we're meant to preserve the surrounding bits, we need to do
             * a read first.
             */
            let mut bytes = if dst_index > 0 || (field.bit_length - written_so_far) < access_width_bits {
                match field.flags.update_rule() {
                    FieldUpdateRule::Preserve => self
                        .read_field_datum(field, aligned_offset / 8, access_width_bits / 8, depth)?
                        .to_le_bytes(),
                    FieldUpdateRule::WriteAsOnes => [0xff; 8],
                    FieldUpdateRule::WriteAsZeros => [0; 8],
                }
            } else {
                [0; 8]
            };

            let remaining_length = field.bit_length - written_so_far;
            let length = if i == 0 {
                usize::min(remaining_length, access_width_bits - (field.bit_index % access_width_bits))
            } else {
                usize::min(remaining_length, access_width_bits)
            };

            object::copy_bits(value_bytes, written_so_far, &mut bytes, dst_index, length);
            self.write_field_datum(field, aligned_offset / 8, access_width_bits / 8,
                u64::from_le_bytes(bytes), depth)?;
            written_so_far += length;
        }

        Ok(())
    }

    fn write_selector(&self, selector: &WrappedObject, value: u64, depth: usize) -> Result<(), AmlError> {
        let Object::FieldUnit(field) = &**selector else { return Err(AmlError::InvalidFieldFlags); };
        if field.bit_length == 0 || field.bit_length > 64 ||
            (field.bit_length < 64 && value >= 1u64 << field.bit_length) {
            return Err(AmlError::IndexOutOfBounds);
        }
        self.write_field(field, Object::Integer(value).wrap(), depth + 1)?;
        self.handler.aml_checkpoint()
    }

    fn read_field_datum(&self, field: &FieldUnit, offset: usize, width: usize, depth: usize)
        -> Result<u64, AmlError>
    {
        match &field.kind {
            FieldUnitKind::Normal { region } | FieldUnitKind::Bank { region, .. } => {
                let Object::OpRegion(region) = &**region else { return Err(AmlError::InvalidFieldFlags); };
                if let FieldUnitKind::Bank { bank, bank_value, .. } = &field.kind {
                    self.write_selector(bank, *bank_value, depth)?;
                }
                self.do_native_region_read(region, offset, width)
            }
            FieldUnitKind::Index { index, data } => {
                let Object::FieldUnit(data_field) = &**data else { return Err(AmlError::InvalidFieldFlags); };
                if data_field.bit_length != width * 8 { return Err(AmlError::InvalidFieldFlags); }
                self.write_selector(index, offset as u64, depth)?;
                self.read_field(data_field, depth + 1)?.as_integer()
            }
        }
    }

    fn write_field_datum(&self, field: &FieldUnit, offset: usize, width: usize, value: u64, depth: usize)
        -> Result<(), AmlError>
    {
        match &field.kind {
            FieldUnitKind::Normal { region } | FieldUnitKind::Bank { region, .. } => {
                let Object::OpRegion(region) = &**region else { return Err(AmlError::InvalidFieldFlags); };
                if let FieldUnitKind::Bank { bank, bank_value, .. } = &field.kind {
                    self.write_selector(bank, *bank_value, depth)?;
                }
                self.do_native_region_write(region, offset, width, value)
            }
            FieldUnitKind::Index { index, data } => {
                let Object::FieldUnit(data_field) = &**data else { return Err(AmlError::InvalidFieldFlags); };
                if data_field.bit_length != width * 8 { return Err(AmlError::InvalidFieldFlags); }
                self.write_selector(index, offset as u64, depth)?;
                self.write_field(data_field, Object::Integer(value).wrap(), depth + 1)
            }
        }
    }

    /// Validate the complete transaction before consulting an OS handler.
    /// A registered owner is authoritative: a denied access must never fall
    /// through to the raw platform functions. Table snapshots stay immutable.
    fn region_owner(&self, region: &OpRegion, offset: usize, length: usize)
        -> Result<(u64, Option<Arc<dyn RegionHandler>>), AmlError>
    {
        self.handler.aml_checkpoint()?;
        if !matches!(length, 1 | 2 | 4 | 8) { return Err(AmlError::InvalidFieldFlags); }
        if region.space == RegionSpace::SmBus { return Err(AmlError::InvalidFieldFlags); }
        if (offset as u64).checked_add(length as u64).is_none_or(|end| end > region.length) {
            return Err(AmlError::IndexOutOfBounds);
        }
        let native = region.base.checked_add(offset as u64).ok_or(AmlError::IndexOutOfBounds)?;
        let last = native.checked_add(length as u64 - 1).ok_or(AmlError::IndexOutOfBounds)?;
        match region.space {
            RegionSpace::DataTable(_) => return Ok((native, None)),
            RegionSpace::SystemIO if last > u16::MAX as u64 || length > 4 => return Err(AmlError::IndexOutOfBounds),
            RegionSpace::PciConfig if last >= 4096 || length > 4 => return Err(AmlError::IndexOutOfBounds),
            _ => (),
        }
        let owner = self.region_handlers.lock().get(&region.space).cloned();
        Ok((native, owner))
    }

    /// Performs an actual read from an operation region. `offset` and `length` must respect the
    /// access requirements of the field being read, and are supplied in **bytes**. This may call
    /// AML methods if required, and may invoke user-supplied handlers.
    fn do_native_region_read(&self, region: &OpRegion, offset: usize, length: usize) -> Result<u64, AmlError> {
        trace!("Native field read. Region = {:?}, offset = {:#x}, length={:#x}", region, offset, length);
        let (native, owner) = self.region_owner(region, offset, length)?;
        if let Some(handler) = owner {
            let value = handler.read(region, offset, length)?;
            return Ok(value & (u64::MAX >> (64 - length * 8)));
        }

        match region.space {
            RegionSpace::DataTable(index) => {
                if !matches!(length, 1 | 2 | 4 | 8) { return Err(AmlError::InvalidFieldFlags); }
                let tables = self.data_tables.lock();
                let table = tables.get(index).ok_or(AmlError::DataTableNotFound)?;
                let end = offset.checked_add(length).ok_or(AmlError::IndexOutOfBounds)?;
                let mut bytes = [0u8; 8];
                bytes[..length].copy_from_slice(table.get(offset..end).ok_or(AmlError::IndexOutOfBounds)?);
                Ok(u64::from_le_bytes(bytes))
            }
            RegionSpace::SystemMemory => Ok({
                let address = usize::try_from(native).map_err(|_| AmlError::IndexOutOfBounds)?;
                match length {
                    1 => self.handler.read_u8(address) as u64,
                    2 => self.handler.read_u16(address) as u64,
                    4 => self.handler.read_u32(address) as u64,
                    8 => self.handler.read_u64(address),
                    _ => return Err(AmlError::InvalidFieldFlags),
                }
            }),
            RegionSpace::SystemIO => Ok({
                let address = u16::try_from(native).map_err(|_| AmlError::IndexOutOfBounds)?;
                if native.checked_add(length as u64).is_none_or(|end| end > 65536) {
                    return Err(AmlError::IndexOutOfBounds);
                }
                match length {
                    1 => self.handler.read_io_u8(address) as u64,
                    2 => self.handler.read_io_u16(address) as u64,
                    4 => self.handler.read_io_u32(address) as u64,
                    _ => return Err(AmlError::InvalidFieldFlags),
                }
            }),
            RegionSpace::PciConfig => {
                let address = self.pci_address_for_device(&region.parent_device_path)?;
                if native.checked_add(length as u64).is_none_or(|end| end > 4096) {
                    return Err(AmlError::IndexOutOfBounds);
                }
                let offset = native as u16;
                match length {
                    1 => Ok(self.handler.read_pci_u8(address, offset as u16) as u64),
                    2 => Ok(self.handler.read_pci_u16(address, offset as u16) as u64),
                    4 => Ok(self.handler.read_pci_u32(address, offset as u16) as u64),
                    _ => Err(AmlError::InvalidFieldFlags),
                }
            }

            RegionSpace::EmbeddedControl
            | RegionSpace::SmBus
            | RegionSpace::SystemCmos
            | RegionSpace::PciBarTarget
            | RegionSpace::Ipmi
            | RegionSpace::GeneralPurposeIo
            | RegionSpace::GenericSerialBus
            | RegionSpace::Pcc
            | RegionSpace::Oem(_) => Err(AmlError::NoHandlerForRegionAccess(region.space)),
        }
    }

    /// Performs an actual write to an operation region. `offset` and `length` must respect the
    /// access requirements of the field being read, and are supplied in **bytes**. This may call
    /// AML methods if required, and may invoke user-supplied handlers.
    fn do_native_region_write(
        &self,
        region: &OpRegion,
        offset: usize,
        length: usize,
        value: u64,
    ) -> Result<(), AmlError> {
        trace!(
            "Native field write. Region = {:?}, offset = {:#x}, length={:#x}, value={:#x}",
            region, offset, length, value
        );
        let (native, owner) = self.region_owner(region, offset, length)?;
        if let Some(handler) = owner {
            return handler.write(region, offset, length, value & (u64::MAX >> (64 - length * 8)));
        }

        match region.space {
            RegionSpace::DataTable(_) => Err(AmlError::HostAccessDenied),
            RegionSpace::SystemMemory => {
                let address = usize::try_from(native).map_err(|_| AmlError::IndexOutOfBounds)?;
                match length {
                    1 => self.handler.write_u8(address, value as u8),
                    2 => self.handler.write_u16(address, value as u16),
                    4 => self.handler.write_u32(address, value as u32),
                    8 => self.handler.write_u64(address, value),
                    _ => return Err(AmlError::InvalidFieldFlags),
                }
                self.handler.aml_checkpoint()
            }
            RegionSpace::SystemIO => {
                let address = u16::try_from(native).map_err(|_| AmlError::IndexOutOfBounds)?;
                if native.checked_add(length as u64).is_none_or(|end| end > 65536) {
                    return Err(AmlError::IndexOutOfBounds);
                }
                match length {
                    1 => self.handler.write_io_u8(address, value as u8),
                    2 => self.handler.write_io_u16(address, value as u16),
                    4 => self.handler.write_io_u32(address, value as u32),
                    _ => return Err(AmlError::InvalidFieldFlags),
                }
                self.handler.aml_checkpoint()
            }
            RegionSpace::PciConfig => {
                let address = self.pci_address_for_device(&region.parent_device_path)?;
                if native.checked_add(length as u64).is_none_or(|end| end > 4096) {
                    return Err(AmlError::IndexOutOfBounds);
                }
                let offset = native as u16;
                match length {
                    1 => self.handler.write_pci_u8(address, offset as u16, value as u8),
                    2 => self.handler.write_pci_u16(address, offset as u16, value as u16),
                    4 => self.handler.write_pci_u32(address, offset as u16, value as u32),
                    _ => return Err(AmlError::InvalidFieldFlags),
                }
                self.handler.aml_checkpoint()
            }

            RegionSpace::EmbeddedControl
            | RegionSpace::SmBus
            | RegionSpace::SystemCmos
            | RegionSpace::PciBarTarget
            | RegionSpace::Ipmi
            | RegionSpace::GeneralPurposeIo
            | RegionSpace::GenericSerialBus
            | RegionSpace::Pcc
            | RegionSpace::Oem(_) => Err(AmlError::NoHandlerForRegionAccess(region.space)),
        }
    }

    /// Resolve PCI configuration regions relative to their actual host
    /// bridge. _SEG/_BBN belong to the root, not to every PCI function.
    pub fn pci_address_for_device(&self, path: &AmlName) -> Result<PciAddress, AmlError> {
        fn root_id(object: &Object) -> bool {
            match object {
                Object::Integer(id) => matches!(*id, 0x030ad041 | 0x080ad041),
                Object::String(s) => s == "PNP0A03" || s == "PNP0A08",
                Object::Package(ids) => ids.iter().any(|id|
                    matches!(&**id, Object::Integer(_) | Object::String(_)) && root_id(id)),
                _ => false,
            }
        }
        let mut scope = path.clone();
        let mut chain = Vec::new();
        let (segment, mut bus) = loop {
            self.handler.aml_checkpoint()?;
            let mut is_root = false;
            for name in ["_HID", "_CID"] {
                if let Some(id) = self.evaluate_if_present(AmlName::from_str(name)?.resolve(&scope)?, vec![])? {
                    is_root |= root_id(&id);
                }
            }
            if is_root {
                let seg = self.evaluate_if_present(AmlName::from_str("_SEG")?.resolve(&scope)?, vec![])?
                    .map(|v| v.as_integer()).transpose()?.unwrap_or(0);
                let bbn = self.evaluate_if_present(AmlName::from_str("_BBN")?.resolve(&scope)?, vec![])?
                    .map(|v| v.as_integer()).transpose()?.unwrap_or(0);
                break (u16::try_from(seg).map_err(|_| AmlError::PrtInvalidAddress)?,
                    u8::try_from(bbn).map_err(|_| AmlError::PrtInvalidAddress)?);
            }
            if let Some(adr) = self.evaluate_if_present(AmlName::from_str("_ADR")?.resolve(&scope)?, vec![])? {
                let adr = adr.as_integer()?;
                if adr > u32::MAX as u64 || adr >> 16 > 31 || adr & 0xffff > 7 {
                    return Err(AmlError::PrtInvalidAddress);
                }
                chain.push(((adr >> 16) as u8, adr as u8));
            }
            scope = scope.parent()?;
            if chain.len() > 32 { return Err(AmlError::ExecutionLimit); }
        };
        if chain.is_empty() { return Err(AmlError::PrtInvalidAddress); }
        while let Some((device, function)) = chain.pop() {
            let address = PciAddress::new(segment, bus, device, function);
            if chain.is_empty() { return Ok(address); }
            let header = self.handler.read_pci_u8(address, 0x0e);
            let buses = self.handler.read_pci_u32(address, 0x18);
            self.handler.aml_checkpoint()?;
            let secondary = (buses >> 8) as u8;
            let subordinate = (buses >> 16) as u8;
            if header & 0x7f != 1 || buses as u8 != bus ||
                secondary <= bus || subordinate < secondary {
                return Err(AmlError::PrtInvalidAddress);
            }
            bus = secondary;
        }
        Err(AmlError::PrtInvalidAddress)
    }
}

/// A `MethodContext` represents a piece of running AML code - either a real method, or the
/// top-level of an AML table.
///
/// ### Safety
/// `MethodContext` does not keep the lifetime of the underlying AML stream, which for tables is
/// borrowed from the underlying physical mapping. This is because the interpreter needs to
/// preempt method contexts that execute other methods, and these contexts may have disparate
/// lifetimes. This is made safe in the case of methods by the context holding a reference to the
/// method object, but must be handled manually for AML tables.
struct MethodContext {
    current_block: Block,
    block_stack: Vec<Block>,
    in_flight: Vec<OpInFlight>,
    args: [WrappedObject; 8],
    locals: [WrappedObject; 8],
    current_scope: AmlName,

    _method: Option<WrappedObject>,
}

struct Block {
    stream: *const [u8],
    pc: usize,
    kind: BlockKind,
}

impl Block {
    fn stream(&self) -> &[u8] {
        unsafe { &*self.stream }
    }
}

#[derive(PartialEq, Debug)]
pub enum BlockKind {
    Table,
    Method {
        method_scope: AmlName,
    },
    Scope {
        old_scope: AmlName,
    },
    Package,
    VarPackage,
    /// Used for executing the then-branch of an `DefIfElse`. After finishing, it will check for
    /// and skip over an else-branch, if present.
    IfThenBranch,
    While {
        start_pc: usize,
    },
}

/// A `ResolveBehaviour` describes how a name at the top-level should be resolved as part of an
/// operation.
#[derive(Clone, Copy, PartialEq, Debug)]
enum ResolveBehaviour {
    /// Attempt to resolve the name to an object that has already been defined. There are generally
    /// no forward definitions in AML, so this is the usual resolution behaviour for most operands.
    TermArg,
    /// Resolve a name to reference an object. This is used when an operation needs to operate on
    /// the object itself, rather than evaluate it to a value. For example, accessing a `FieldUnit` would
    /// read a value from the field with `TermArg`, but resolves to the `FieldUnit` with
    /// this behaviour.
    SuperName,
    /// Behaves the same as `SuperName` if the object exists, but resolves successfully to an
    /// unresolved reference if the object does not exist. Used by `DefCondRefOf`.
    SuperNameIfExists,
    /// `SuperName`, but can also be `NullName`
    Target,
    /// Surrogate argument, used by `DefPackage` and `DefVarPackage`. Only one of these is emitted,
    /// but represents parsing of potentially many package elements. Names in packages should be
    /// resolved into `String` objects - this is not well defined by the specification, but matches
    /// expected behaviour of other interpreters.
    AsPackageElements,
    /// Used with [`OpInFlight::new_with`] to represent arguments that have already been resolved
    /// when an operation enters flight.
    Placeholder,
}

#[derive(Debug)]
struct OpInFlight {
    op: Opcode,
    expected_arguments: usize,
    arguments: Vec<Argument>,
    resolve_behaviour: &'static [ResolveBehaviour],
}

#[derive(Debug)]
enum Argument {
    Null,
    Object(WrappedObject),
    Namestring(AmlName),
    ByteData(u8),
    DWordData(u32),
    TrackedPc(usize),
    PkgLength(usize),
}

impl OpInFlight {
    /// Creates a new `OpInFlight`. The number of expected arguments is inferred from the number of
    /// `ResolveBehaviour`s passed.
    pub fn new(op: Opcode, resolve_behaviour: &'static [ResolveBehaviour]) -> OpInFlight {
        OpInFlight { op, expected_arguments: resolve_behaviour.len(), arguments: Vec::new(), resolve_behaviour }
    }

    /// Creates a new `OpInFlight` with the given number of expected arguments. This should be used
    /// when the correct number of expected arguments differs from the number of
    /// `ResolveBehaviour`s passed.
    pub fn new_dynamic(
        op: Opcode,
        expected_arguments: usize,
        resolve_behaviour: &'static [ResolveBehaviour],
    ) -> OpInFlight {
        OpInFlight { op, expected_arguments, arguments: Vec::new(), resolve_behaviour }
    }

    /// Creates a new `OpInFlight` with a number of arguments that have already been interpreted,
    /// and is expecting some `more` arguments.
    pub fn new_with_dynamic(
        op: Opcode,
        arguments: Vec<Argument>,
        more: usize,
        resolve_behaviour: &'static [ResolveBehaviour],
    ) -> OpInFlight {
        OpInFlight { op, expected_arguments: arguments.len() + more, arguments, resolve_behaviour }
    }

    /// Creates a new `OpInFlight` with a number of arguments that have already been interpreted,
    /// and is expecting more - the number of remaining arguments is inferred from the number of
    /// `ResolveBehaviour`s passed (with existing arguments marked as
    /// `ResolveBehaviour::Placeholder`).
    pub fn new_with(
        op: Opcode,
        arguments: Vec<Argument>,
        resolve_behaviour: &'static [ResolveBehaviour],
    ) -> OpInFlight {
        OpInFlight { op, expected_arguments: resolve_behaviour.len(), arguments, resolve_behaviour }
    }

    /// Get the desired `ResolveBehaviour` for the argument currently being interpreted
    fn resolve_behaviour(&self) -> Result<ResolveBehaviour, AmlError> {
        if let Some(behaviour) = self.resolve_behaviour.get(self.arguments.len()) {
            Ok(*behaviour)
        } else if self.op == Opcode::Package || (self.op == Opcode::VarPackage && self.arguments.len() > 0) {
            Ok(ResolveBehaviour::AsPackageElements)
        } else {
            Err(AmlError::InvalidDataTable)
        }
    }
}

impl MethodContext {
    unsafe fn new_from_table(stream: &[u8]) -> MethodContext {
        let block = Block { stream: stream as *const [u8], pc: 0, kind: BlockKind::Table };
        MethodContext {
            current_block: block,
            block_stack: Vec::new(),
            in_flight: Vec::new(),
            args: core::array::from_fn(|_| Object::Uninitialized.wrap()),
            locals: core::array::from_fn(|_| Object::Uninitialized.wrap()),
            current_scope: AmlName::root(),
            _method: None,
        }
    }

    fn new_from_method(
        method: WrappedObject,
        args: Vec<WrappedObject>,
        scope: AmlName,
    ) -> Result<MethodContext, AmlError> {
        if let Object::Method { code, flags } = &*method {
            if args.len() != flags.arg_count() {
                return Err(AmlError::MethodArgCountIncorrect);
            }
            let block = Block {
                stream: code as &[u8] as *const [u8],
                pc: 0,
                kind: BlockKind::Method { method_scope: scope.clone() },
            };
            let args = core::array::from_fn(|i| {
                if let Some(arg) = args.get(i) { arg.clone() } else { Object::Uninitialized.wrap() }
            });
            let context = MethodContext {
                current_block: block,
                block_stack: Vec::new(),
                in_flight: Vec::new(),
                args,
                locals: core::array::from_fn(|_| Object::Uninitialized.wrap()),
                current_scope: scope,
                _method: Some(method.clone()),
            };
            Ok(context)
        } else {
            Err(AmlError::ObjectNotOfExpectedType { expected: ObjectType::Method, got: method.typ() })
        }
    }

    fn last_op(&mut self) -> Result<&mut OpInFlight, AmlError> {
        match self.in_flight.last_mut() {
            Some(op) => Ok(op),
            None => Err(AmlError::NoCurrentOp),
        }
    }

    fn contribute_arg(&mut self, arg: Argument) {
        if let Some(in_flight) = self.in_flight.last_mut()
            && in_flight.arguments.len() < in_flight.expected_arguments
        {
            in_flight.arguments.push(arg);
        }
    }

    /// Start a new `InFlightOp`.
    fn start(&mut self, op: OpInFlight) {
        trace!(
            "START OP: {:?}, args: {:?}, with {} more needed ({:?})",
            op.op,
            op.arguments,
            op.expected_arguments - op.arguments.len(),
            op.resolve_behaviour
        );
        self.in_flight.push(op);
    }

    fn retire_op(&mut self, op: OpInFlight) {
        trace!("RETIRE OP: {:?}, args: {:?}", op.op, op.arguments);
    }

    fn start_new_block(&mut self, kind: BlockKind, length: usize) -> Result<(), AmlError> {
        let end = self.current_block.pc.checked_add(length).ok_or(AmlError::IndexOutOfBounds)?;
        let stream = self.current_block.stream().get(..end).ok_or(AmlError::IndexOutOfBounds)?;
        let block = Block { stream: stream as *const [u8], pc: self.current_block.pc, kind };
        self.current_block.pc = end;
        self.block_stack.push(mem::replace(&mut self.current_block, block));
        Ok(())
    }

    fn opcode(&mut self) -> Result<Opcode, AmlError> {
        let opcode: u16 = match self.next()? {
            0x5b => {
                let ext = self.next().map_err(|_| AmlError::InvalidDataTable)?;
                (0x5b << 8) as u16 | ext as u16
            }
            other => other as u16,
        };

        Ok(match opcode {
            0x00 => Opcode::Zero,
            0x01 => Opcode::One,
            0x06 => Opcode::Alias,
            0x08 => Opcode::Name,
            0x0a => Opcode::BytePrefix,
            0x0b => Opcode::WordPrefix,
            0x0c => Opcode::DWordPrefix,
            0x0d => Opcode::StringPrefix,
            0x0e => Opcode::QWordPrefix,
            0x10 => Opcode::Scope,
            0x11 => Opcode::Buffer,
            0x12 => Opcode::Package,
            0x13 => Opcode::VarPackage,
            0x14 => Opcode::Method,
            0x15 => Opcode::External,
            0x2e => Opcode::DualNamePrefix,
            0x2f => Opcode::MultiNamePrefix,
            0x30..=0x39 => Opcode::Digit(opcode as u8),    // b'0'..=b'9'
            0x41..=0x5a => Opcode::NameChar(opcode as u8), // b'A'..=b'Z'
            0x5b01 => Opcode::Mutex,
            0x5b02 => Opcode::Event,
            0x5b12 => Opcode::CondRefOf,
            0x5b13 => Opcode::CreateField,
            0x5b1f => Opcode::LoadTable,
            0x5b20 => Opcode::Load,
            0x5b21 => Opcode::Stall,
            0x5b22 => Opcode::Sleep,
            0x5b23 => Opcode::Acquire,
            0x5b24 => Opcode::Signal,
            0x5b25 => Opcode::Wait,
            0x5b26 => Opcode::Reset,
            0x5b27 => Opcode::Release,
            0x5b28 => Opcode::FromBCD,
            0x5b29 => Opcode::ToBCD,
            0x5b30 => Opcode::Revision,
            0x5b31 => Opcode::Debug,
            0x5b32 => Opcode::Fatal,
            0x5b33 => Opcode::Timer,
            0x5b80 => Opcode::OpRegion,
            0x5b81 => Opcode::Field,
            0x5b82 => Opcode::Device,
            0x5b83 => Opcode::Processor,
            0x5b84 => Opcode::PowerRes,
            0x5b85 => Opcode::ThermalZone,
            0x5b86 => Opcode::IndexField,
            0x5b87 => Opcode::BankField,
            0x5b88 => Opcode::DataRegion,
            0x5c => Opcode::RootChar,
            0x5e => Opcode::ParentPrefixChar,
            0x5f => Opcode::NameChar(b'_'),
            0x60..=0x67 => Opcode::Local(opcode as u8 - 0x60),
            0x68..=0x6e => Opcode::Arg(opcode as u8 - 0x68),
            0x70 => Opcode::Store,
            0x71 => Opcode::RefOf,
            0x72 => Opcode::Add,
            0x73 => Opcode::Concat,
            0x74 => Opcode::Subtract,
            0x75 => Opcode::Increment,
            0x76 => Opcode::Decrement,
            0x77 => Opcode::Multiply,
            0x78 => Opcode::Divide,
            0x79 => Opcode::ShiftLeft,
            0x7a => Opcode::ShiftRight,
            0x7b => Opcode::And,
            0x7c => Opcode::Nand,
            0x7d => Opcode::Or,
            0x7e => Opcode::Nor,
            0x7f => Opcode::Xor,
            0x80 => Opcode::Not,
            0x81 => Opcode::FindSetLeftBit,
            0x82 => Opcode::FindSetRightBit,
            0x83 => Opcode::DerefOf,
            0x84 => Opcode::ConcatRes,
            0x85 => Opcode::Mod,
            0x86 => Opcode::Notify,
            0x87 => Opcode::SizeOf,
            0x88 => Opcode::Index,
            0x89 => Opcode::Match,
            0x8a => Opcode::CreateDWordField,
            0x8b => Opcode::CreateWordField,
            0x8c => Opcode::CreateByteField,
            0x8d => Opcode::CreateBitField,
            0x8e => Opcode::ObjectType,
            0x8f => Opcode::CreateQWordField,
            0x90 => Opcode::LAnd,
            0x91 => Opcode::LOr,
            /*
             * `0x92` is a bit strange. It can be an opcode in its own right (`LNotOp`), but when
             * followed by `0x93..=0x95`, it instead serves as a negating prefix to encode
             * `LNotEqualOp`, `LLessEqualOp`, and `LGreaterEqualOp`.
             */
            0x92 => match self.peek() {
                Ok(0x93) => {
                    self.current_block.pc += 1;
                    Opcode::LNotEqual
                }
                Ok(0x94) => {
                    self.current_block.pc += 1;
                    Opcode::LLessEqual
                }
                Ok(0x95) => {
                    self.current_block.pc += 1;
                    Opcode::LGreaterEqual
                }
                _ => Opcode::LNot,
            },
            0x93 => Opcode::LEqual,
            0x94 => Opcode::LGreater,
            0x95 => Opcode::LLess,
            0x96 => Opcode::ToBuffer,
            0x97 => Opcode::ToDecimalString,
            0x98 => Opcode::ToHexString,
            0x99 => Opcode::ToInteger,
            0x9c => Opcode::ToString,
            0x9d => Opcode::CopyObject,
            0x9e => Opcode::Mid,
            0x9f => Opcode::Continue,
            0xa0 => Opcode::If,
            0xa1 => Opcode::Else,
            0xa2 => Opcode::While,
            0xa3 => Opcode::Noop,
            0xa4 => Opcode::Return,
            0xa5 => Opcode::Break,
            0xcc => Opcode::Breakpoint,
            0xff => Opcode::Ones,

            _ => Err(AmlError::IllegalOpcode(opcode))?,
        })
    }

    fn pkglength(&mut self) -> Result<usize, AmlError> {
        let lead_byte = self.next()?;
        let byte_count = lead_byte.get_bits(6..8);
        assert!(byte_count < 4);

        if byte_count == 0 {
            Ok(lead_byte.get_bits(0..6) as usize)
        } else {
            let mut length = lead_byte.get_bits(0..4) as usize;
            for i in 0..byte_count {
                length |= (self.next()? as usize) << (4 + i * 8);
            }
            Ok(length)
        }
    }

    fn namestring(&mut self) -> Result<AmlName, AmlError> {
        use namespace::{NameComponent, NameSeg};

        /*
         * The NameString grammar is actually a little finicky and annoying.
         *
         * NameString := <RootChar NamePath> | <PrefixPath NamePath>
         * PrefixPath := Nothing | <'^' PrefixPath>
         * NamePath := NameSeg | DualNamePath | MultiNamePath | NullName
         * DualNamePath := DualNamePrefix NameSeg NameSeg
         * MultiNamePath := MultiNamePrefix SegCount NameSeg(SegCount)
         */
        const NULL_NAME: u8 = 0x00;
        const DUAL_NAME_PREFIX: u8 = 0x2e;
        const MULTI_NAME_PREFIX: u8 = 0x2f;

        let mut components = vec![];

        match self.peek()? {
            b'\\' => {
                self.next()?;
                components.push(NameComponent::Root);
            }
            b'^' => {
                components.push(NameComponent::Prefix);
                self.next()?;
                while self.peek()? == b'^' {
                    self.next()?;
                    components.push(NameComponent::Prefix);
                }
            }
            _ => (),
        }

        let next = self.next()?;
        match next {
            NULL_NAME => {}
            DUAL_NAME_PREFIX => {
                for _ in 0..2 {
                    let name_seg = [self.next()?, self.next()?, self.next()?, self.next()?];
                    components.push(NameComponent::Segment(NameSeg::from_bytes(name_seg)?));
                }
            }
            MULTI_NAME_PREFIX => {
                let count = self.next()?;
                for _ in 0..count {
                    let name_seg = [self.next()?, self.next()?, self.next()?, self.next()?];
                    components.push(NameComponent::Segment(NameSeg::from_bytes(name_seg)?));
                }
            }
            first_char => {
                if !namespace::is_lead_name_char(first_char) {
                    self.current_block.pc -= 1;
                }
                let name_seg = [first_char, self.next()?, self.next()?, self.next()?];
                components.push(namespace::NameComponent::Segment(namespace::NameSeg::from_bytes(name_seg)?));
            }
        }

        Ok(AmlName::from_components(components))
    }

    fn next(&mut self) -> Result<u8, AmlError> {
        if self.current_block.pc >= self.current_block.stream.len() {
            return Err(AmlError::RunOutOfStream);
        }

        let byte = self.current_block.stream()[self.current_block.pc];
        self.current_block.pc += 1;

        Ok(byte)
    }

    fn next_u16(&mut self) -> Result<u16, AmlError> {
        Ok(u16::from_le_bytes([self.next()?, self.next()?]))
    }

    fn next_u32(&mut self) -> Result<u32, AmlError> {
        Ok(u32::from_le_bytes([self.next()?, self.next()?, self.next()?, self.next()?]))
    }

    fn next_u64(&mut self) -> Result<u64, AmlError> {
        Ok(u64::from_le_bytes([
            self.next()?,
            self.next()?,
            self.next()?,
            self.next()?,
            self.next()?,
            self.next()?,
            self.next()?,
            self.next()?,
        ]))
    }

    fn peek(&self) -> Result<u8, AmlError> {
        if self.current_block.pc >= self.current_block.stream.len() {
            return Err(AmlError::RunOutOfStream);
        }

        Ok(self.current_block.stream()[self.current_block.pc])
    }
}

#[derive(Clone, Copy, PartialEq, Debug)]
enum Opcode {
    Zero,
    One,
    Alias,
    Name,
    BytePrefix,
    WordPrefix,
    DWordPrefix,
    StringPrefix,
    QWordPrefix,
    Scope,
    Buffer,
    Package,
    VarPackage,
    Method,
    External,
    DualNamePrefix,
    MultiNamePrefix,
    Digit(u8),
    NameChar(u8),
    Mutex,
    Event,
    CondRefOf,
    CreateField,
    LoadTable,
    Load,
    Stall,
    Sleep,
    Acquire,
    Signal,
    Wait,
    Reset,
    Release,
    FromBCD,
    ToBCD,
    Revision,
    Debug,
    Fatal,
    Timer,
    OpRegion,
    Field,
    Device,
    Processor,
    PowerRes,
    ThermalZone,
    IndexField,
    BankField,
    DataRegion,
    RootChar,
    ParentPrefixChar,
    Local(u8),
    Arg(u8),
    Store,
    RefOf,
    Add,
    Concat,
    Subtract,
    Increment,
    Decrement,
    Multiply,
    Divide,
    ShiftLeft,
    ShiftRight,
    And,
    Nand,
    Or,
    Nor,
    Xor,
    Not,
    FindSetLeftBit,
    FindSetRightBit,
    DerefOf,
    ConcatRes,
    Mod,
    Notify,
    SizeOf,
    Index,
    Match,
    CreateDWordField,
    CreateWordField,
    CreateByteField,
    CreateBitField,
    ObjectType,
    CreateQWordField,
    LAnd,
    LOr,
    LNot,
    LNotEqual,
    LLessEqual,
    LGreaterEqual,
    LEqual,
    LGreater,
    LLess,
    ToBuffer,
    ToDecimalString,
    ToHexString,
    ToInteger,
    ToString,
    CopyObject,
    Mid,
    Continue,
    If,
    Else,
    While,
    Noop,
    Return,
    Break,
    Breakpoint,
    Ones,

    /*
     * Internal opcodes are not produced from the bytecode, but are used to track special in-flight
     * ops etc.
     */
    InternalMethodCall,
}

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Operation {
    Mid,
    SizeOf,
    Acquire,
    Release,
    ConvertToBuffer,

    ToBuffer,
    ToInteger,
    ToString,
    ToDecOrHexString,

    ReadBufferField,
    WriteBufferField,
    LogicalOp,
    DecodePrt,
    ParseResource,

    ResetEvent,
    SignalEvent,
    WaitEvent,
}

#[derive(Clone, PartialEq, Debug)]
#[non_exhaustive]
pub enum AmlError {
    RunOutOfStream,
    IllegalOpcode(u16),
    InvalidFieldFlags,

    InvalidName(Option<AmlName>),

    InvalidNameSeg([u8; 4]),
    InvalidNormalizedName(AmlName),
    RootHasNoParent,
    EmptyNamesAreInvalid,
    LevelDoesNotExist(AmlName),
    NameCollision(AmlName),
    ObjectDoesNotExist(AmlName),

    NoCurrentOp,
    ElseFoundWithoutCorrespondingIf,
    ContinueOutsideOfWhile,
    BreakOutsideOfWhile,

    MethodArgCountIncorrect,

    InvalidOperationOnObject {
        op: Operation,
        typ: ObjectType,
    },
    IndexOutOfBounds,
    ObjectNotOfExpectedType {
        expected: ObjectType,
        got: ObjectType,
    },

    InvalidResourceDescriptor,
    UnexpectedResourceType,

    NoHandlerForRegionAccess(RegionSpace),
    MutexAcquireTimeout,
    MutexNotOwned,
    InvalidNotification,
    InvalidEventMethod,
    TableBusy,
    UnknownTable,
    LinkRestoreFailed,
    EcTimeout,
    EcUnexpectedOutput,
    EcOffline,
    ExecutionLimit,
    HostAccessDenied,
    DivideByZero,
    InvalidMatchOperator,
    DataTableNotFound,
    InvalidDataTable,
    InvalidNamespace,

    PrtInvalidAddress,
    PrtInvalidPin,
    PrtInvalidGsi,
    PrtInvalidSource,
    PrtNoEntry,

    /// This is emitted to signal that the library does not support the requested behaviour. This
    /// should eventually never be emitted.
    LibUnimplemented,
}
