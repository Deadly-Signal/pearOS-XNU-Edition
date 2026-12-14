use super::*;

/// Namespace::clone preserves aliases; save each changed object's original
/// contents separately so rollback also restores existing references.
#[derive(Default)]
pub(super) struct Undo {
    originals: BTreeMap<usize, (WrappedObject, Object, Option<u64>)>,
    bytes: usize,
}

impl<H: Handler> Interpreter<H> {
    /// Install an additional definition block after initial discovery.
    /// Unlike initial DSDT loading, replacing existing names is forbidden.
    pub fn install_definition_block(&mut self, aml: &[u8]) -> Result<(), AmlError> {
        self.namespace_transaction(|| self.load_table(aml))
    }

    pub(super) fn namespace_transaction(&self, run: impl FnOnce() -> Result<(), AmlError>)
        -> Result<(), AmlError>
    {
        if self.dynamic_loading.swap(true, Ordering::AcqRel) {
            return Err(AmlError::InvalidDataTable);
        }
        let previous = self.namespace.lock().clone();
        let table_count = self.data_tables.lock().len();
        let queued = self.notifications.lock().as_ref().map_or(0, Vec::len);
        self.namespace.lock().strict_insert = true;
        *self.undo.lock() = Some(Undo::default());
        let result = run();
        let undo = self.undo.lock().take();
        if result.is_err() {
            *self.namespace.lock() = previous;
            self.data_tables.lock().truncate(table_count);
            if let Some(queue) = self.notifications.lock().as_mut() { queue.truncate(queued); }
            let token = self.object_token.lock();
            if let Some(undo) = undo {
                for (target, original, count) in undo.originals.into_values() {
                    if let (Object::Event(counter), Some(count)) = (&original, count) {
                        counter.store(count, Ordering::Release);
                    }
                    // The executor has returned and released its references.
                    // Each target has exactly one entry and we hold the token.
                    unsafe { *target.gain_mut(&token) = original; }
                }
            }
        } else {
            self.namespace.lock().strict_insert = previous.strict_insert;
        }
        self.dynamic_loading.store(false, Ordering::Release);
        result
    }

    pub(super) fn record_change(&self, object: &WrappedObject) -> Result<(), AmlError> {
        let mut undo = self.undo.lock();
        let Some(undo) = undo.as_mut() else { return Ok(()); };
        // Store through a local/argument can reach a second reference, and
        // BufferField writes mutate the underlying buffer rather than the field.
        let mut current = object;
        for _ in 0..16 {
            let key = &**current as *const Object as usize;
            if undo.originals.contains_key(&key) { return Ok(()); }
            let size = match &**current {
                Object::Buffer(b) => b.len(),
                Object::String(s) => s.len(),
                Object::Package(elements) => elements.len() * mem::size_of::<WrappedObject>(),
                Object::Method { code, .. } => code.len(),
                _ => 0,
            };
            undo.bytes = undo.bytes.saturating_add(size);
            if undo.originals.len() >= 16384 || undo.bytes > 8 * 1024 * 1024 {
                return Err(AmlError::ExecutionLimit);
            }
            let count = match &**current {
                Object::Event(counter) => Some(counter.load(Ordering::Acquire)),
                _ => None,
            };
            undo.originals.insert(key, (current.clone(), (**current).clone(), count));
            current = match &**current {
                Object::Reference { inner, .. } => inner,
                Object::BufferField { buffer, .. } => buffer,
                _ => return Ok(()),
            };
        }
        Err(AmlError::ExecutionLimit)
    }
}
