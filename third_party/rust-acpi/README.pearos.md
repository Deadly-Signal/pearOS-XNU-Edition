## pearOS integration

Vendored rust-osdev/acpi release 6.1.1, upstream commit
`ae81c54b468decc1cb13f877fa2652ab5115426a`. Original licensing and notices
are preserved in `LICENCE-MIT` and `LICENCE-APACHE`.

Local changes add interpreter execution checkpoints, method/context and
allocation limits, checked region and package access, and error returns
for selected unsupported operations. PCI operation-region resolution uses
root segment/bus and ancestor bridge addressing. pearBoot supplies a
restricted read-only hardware handler with validated FADT timer access and
bounded timing operations. Local opcode fixes include Match, CopyObject,
Divide, ConcatRes, unary arithmetic, scalar AccessAs, BankField and
IndexField, checked buffer fields and arithmetic. Immutable DataTableRegion
and bounded Load/LoadTable consume checksummed table data. Failed dynamic
loads roll back namespace changes. Host handles track committed definitions
and allow reverse-order unloading. Evaluation is worker-confined; field
transactions use host mutexes. Optional deferred events and link programming
are tested with AML fixtures. pearBoot installs no writable hardware backend.
See `docs/VIRTUAL-DEVICES.md` for the supported scope and tests.
