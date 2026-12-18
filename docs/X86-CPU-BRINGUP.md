# x86 processor bring-up in the bare kernel

## The hang this fixes

A bare `mach_kernel` (no kernel collection, no kexts) used to stop after
`VM bootstrap done` and the first IOKit power-management messages. Tracing
`kernel_bootstrap()` step by step put the stall in
`commpage_populate()` → `commpage_cpus()`:

```c
cpus = ml_wait_max_cpus();   /* osfmk/i386/commpage/commpage.c */
```

`ml_wait_max_cpus()` (`osfmk/i386/machine_routines.c`) sleeps until
`ml_set_max_cpus()` marks the CPU count as known. On macOS that call comes
from `IOCPUInterruptController::initCPUInterruptController()`, driven by the
**AppleACPICPU kext** while it enumerates the ACPI processors. With no kexts
nothing ever publishes the count, so the boot thread sleeps forever.

Everything before that point is healthy: VM bootstrap, the startup tables,
`InitIOKit()`, `StartIOKitMatching()`, and `PearPlatformExpert` claiming the
platform device.

## Design

The fix is the real CPU driver, not a forced `max_cpus` value: the Mach
layer needs the full registration sequence (per-CPU data, topology sort,
`processor_boot()`, `ml_cpu_init_completed()`), and simply unblocking the
wait would leave `machine_info.logical_cpu_max` at zero.

| Piece | File | Role |
| --- | --- | --- |
| `acpi_get_enabled_processor_apic_ids()` | `osfmk/i386/acpi.c` | Walks the MADT and returns the enabled local APIC IDs (type 0 and type 9/x2APIC entries). Shared with `acpi_count_enabled_logical_processors()`. |
| `PearCPU` | `iokit/Kernel/PearCPU.cpp`, `PearCPU.h` | `IOCPU` subclass plus `startAllCPUs()`, which creates the CPU objects and drives `ml_processor_register()`. |
| `PearPlatformExpert::start()` | `iokit/Kernel/PearPlatformExpert.cpp` | Calls `PearCPU::startAllCPUs(provider)` after the base platform start. |
| `is_IOCPU_disabled()` | `iokit/Kernel/IOCPU.cpp` | Now returns false on x86 so the generic `IOCPU` base class can be used by an in-kernel driver; it also keeps the CPU group populated for power management. |

Sequence inside `startAllCPUs()`:

1. Read APIC IDs from the MADT, sort them, and put the boot CPU first. The
   topology sort in `cpu_topology_sort()` keeps the boot CPU at logical CPU 0
   and numbers the rest in ascending APIC ID order, so this array is also the
   required start order.
2. Create, attach and start one `PearCPU` per processor. These objects are
   the `cpu_id_t` values used by `PE_cpu_machine_init()`.
3. Register **all** CPUs with `ml_processor_register(..., start = FALSE)`.
4. Call `ml_set_max_cpus(count)`. Doing this *after* registration matters:
   the released waiters also read `machine_info.logical_cpu_max`.
5. Start each CPU with `ml_processor_register(..., start = TRUE)`, which
   sorts the topology, calls `processor_boot()`, and on the last CPU calls
   `ml_cpu_init_completed()`. `PearCPU` calls it once more after its full start
   loop; the x86 machine routine makes completion idempotent.
6. Mark `IOService::cpusRunning()` and publish `gIOAllCPUInitializedKey`.

## Lockdown ordering

XNU requests `machine_lockdown()` during generic startup, before this in-kernel
CPU provider discovers and registers the processors. On x86, lockdown now
records that request and applies `x86_64_protect_data_const()` only after CPU
initialization has also completed. This avoids making processor topology's
`SECURITY_READ_ONLY_LATE` data read-only before `processor_init()` finishes
updating it, while retaining the normal `__DATA_CONST` protection afterward.
The two events can arrive in either order; an atomic state gate applies
protection exactly once.

The QEMU runner accepts `--smp COUNT`. With the default data-const protection
(no `dataconstro` override) and the real Darwin userland staged, the kernel was
verified to reach `launchd: serving the bootstrap port` at 1, 2, 4 and 8 CPUs:

```sh
scripts/run-pearboot-qemu.sh --smp 4 --timeout 90 \
    --expect 'launchd: serving the bootstrap port' --log /tmp/pearboot-smp4.log
```

Interrupts are intentionally not set up here: `smp_init()` already configured
the local APIC and the IPI handler before IOKit started. The IOAPIC and the
platform interrupt-controller registration are separate work.

## Incomplete virtual CPU topology

Some hypervisors omit deterministic cache levels or report zero/inconsistent
core and thread counts. Cache discovery falls back to the legacy L2 data when
available, otherwise publishes only a size-zero scheduler-affinity node; the
cache-line size still comes from deterministic data or CPUID's advertised
CLFLUSH line size, and boot fails early if no usable CLFLUSH size exists.
Non-integral or conflicting active and package core/thread ratios fall back
to one core per logical CPU before legacy L2 sharing is calculated.
These fallbacks do not imply support for additional CPU vendors; the current
kernel still rejects unsupported CPU families.

## Notes for the next steps

- A CPU above a `cpus=` boot-arg limit registers but stays offline;
  `cpu_topology_start_cpu()` reports `KERN_FAILURE` for it.
- AP startup uses the existing `intel_startCPU()` LAPIC INIT/SIPI path.
- `IOCPUInterruptController` is not instantiated yet, so nothing registers
  `IOPlatformInterruptController`; that belongs to the interrupt-controller
  driver.
