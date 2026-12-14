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
and bounded discovery-only Load/LoadTable consume checksummed table data;
failed partial loads invalidate the namespace. Custom scalar region handlers
are implemented but pearBoot installs no writable hardware backend. This is
not a general ACPI OS runtime.
See `docs/VIRTUAL-DEVICES.md` for the supported scope and tests.
