# The pthread provider in the bare kernel

## Why bsd_init needs it

`bsd_init()` initialises the BSD side of the kernel and almost immediately calls
`pthread_init()` (`bsd/pthread/pthread_shims.c`). XNU's pthread support is split
in two halves:

| Half | Location | Contents |
| --- | --- | --- |
| Shims | `bsd/pthread/pthread_shims.c` | The `pthread_functions_t` table, the `bsdthread_*` and `psynch_*` syscall entry points, and `pthread_kext_register()`. |
| Provider | `com.apple.kec.pthread` kext | Apple's libpthread kernel code: thread creation, pthread mutex/condition/rwlock synchronisers, workqueue thread stacks, `pth_proc_hashinit/delete`, `thread_selfid`, ... |

Every shim is a thin forwarder into `pthread_functions`, so with no provider
registered the very first call panics with
`pthread kernel extension not loaded (function table is NULL)`.

## The chosen approach: compile Apple's provider into the kernel

pearOS has no kext loader, so the provider is linked into the kernel image from
Apple's open-source libpthread project.

| Input | Value |
| --- | --- |
| Project | [apple-oss-distributions/libpthread](https://github.com/apple-oss-distributions/libpthread) |
| Tag | `libpthread-539.100.4` |
| Commit | `1f4f5265b319111142f1bf3a27d4484ef5a98314` |
| License | APSL 2.0 (original headers kept in every file) |
| Vendored at | `xnu/bsd/pthread/libpthread/` |

Only the `kern/`, `include/` and `private/` trees are vendored; the userspace
library, tests and Xcode project are not.

Other public XNU-on-QEMU ports solve this the same way: crossxnu links a
built-in `pthread_functions` table, hakios ships
`bsd/pthread/pthread_kext_static.c`, and PureDarwin's x86_64 boot collection
includes a real `pthread.kext` built from the same sources. There is no
supported configuration where XNU runs BSD without one of the two halves.

## Integration

| File | Role |
| --- | --- |
| `bsd/pthread/libpthread/kern/lp_kern_{init,support,synch}.c` | Renamed copies of Apple's `kern_init.c`, `kern_support.c`, `kern_synch.c`. The `lp_` prefix keeps the object names distinct from XNU's own `kern_init.o`-style names and from the in-tree workqueue implementation. |
| `bsd/pthread/pear_pthread_provider.c` | MIT adapter: registers `pthread_internal_functions` with `pthread_kext_register()` from a `STARTUP(THREAD_CALL, ...)` hook, so the table exists before `bsd_init()`. |
| `bsd/conf/files` | Adds the four objects. |
| `bsd/conf/Makefile.template` | Per-file include paths for the provider's own headers. |

### Header isolation

The provider was written against the SDK's Kernel.framework headers, so a few
headers collide with XNU's kernel-private ones:

- `kern/kern_internal.h` uses the same include guard as XNU's
  `bsd/sys/pthread_internal.h`, and XNU's `<sys/user.h>` pulls the latter in
  first. The vendored copy renames the guard; otherwise every declaration in
  the provider header would silently disappear.
- `<pthread/qos.h>` and `<sys/qos.h>` are userspace headers that drag in the
  SDK-only `sys/_pthread/*` headers. In the kernel build the provider only
  needs the kernel's own priority/QoS declarations.
- `<TargetConditionals.h>` does not exist in the kernel include path; the
  provider only needs it outside the kernel, which is what XNU's own headers
  do.

Because the include paths are per-object, none of this leaks into the rest of
the BSD build.

### API drift against xnu-12377

The provider was written against a much older XNU. Everything below is a
signature/API mismatch fixed at the compatibility boundary; no synchroniser
algorithm was touched:

| Provider expectation | xnu-12377 reality | Fix |
| --- | --- | --- |
| `struct ksyn_waitq_element` tag is free to define | `bsd/sys/pthread_internal.h` defines it as `char opaque[56]` inside `struct uthread` | Provider tag renamed to `lpt_ksyn_waitq_element` after XNU's headers are parsed; `void *` casts at the `psynch_wait_wakeup()` callback |
| `port_name_to_thread(name)` | `port_name_to_thread(name, options)` | Pass `PORT_INTRANS_OPTIONS_NONE` (the provider's historical behaviour) |
| `mach_vm_map()`/`mach_vm_allocate()` + `VM_MAKE_TAG()` | Userspace MIG/trap entry points; `VM_MAKE_TAG()` is `#if !XNU_KERNEL_PRIVATE` | `mach_vm_map_kernel()`/`mach_vm_allocate_kernel()` with `VM_MAP_KERNEL_FLAGS_ANYWHERE(.vm_tag = VM_MEMORY_STACK)` |
| `psynch_wait_*` / `psynch_wait_wakeup` take the kwq pointer | Take `uintptr_t` (turnstile/waitq key) | `ksyn_kwq_key()` helper keeps the cast in one place |
| `vm_fault(map, va, prot, wire, interruptible, pmap, addr)` | Has an extra `vm_tag_t` wire tag | Pass `VM_KERN_MEMORY_NONE` |
| `panic()` accepts `__func__` | `panic()` is a macro adding `" @%s:%d"` to a literal | `panic_plain()` |
| `user_addr_t` accepts `NULL` | It is an integer in the kernel | `CAST_USER_ADDR_T(NULL)` |
| `pthread_kern` and `current_uthread()` are the kext's own | Both are defined by the kernel core | Dropped the duplicate definitions in `lp_kern_init.c` |
| `_pthread_set_flags_t` comes from `<pthread/qos_private.h>` | Same enum exists as `workq_set_self_flags` | Reused the kernel enum in the kernel build only |

### ABI check: `struct ksyn_waitq_element`

XNU reserves space for the provider's wait-element inside `struct uthread`
(`uus_kwe`) and only sees it as an opaque blob. The reserve must match the
provider's real structure or the provider writes past the uthread.
libpthread-539.100.4 asserts the layout itself; on LP64 it is 56 bytes,
alignment 8, with `kwe_uth` at offset 48. `bsd/sys/pthread_internal.h` used to
reserve 48 bytes, which was correct for older providers, so pearOS raises the
reserve to 56 and documents why. `kern/kern_internal.h` now also carries
`_Static_assert`s for the offset and the fit, so a future re-vendor fails at
compile time instead of corrupting the uthread.

### Symbols provided by the kernel core

`lp_kern_init.c` is a copy of the kext's `kern_init.c`, which defines both
`pthread_kern` and `current_uthread()`. In a kext build those are the kext's own;
in the kernel both already exist (`bsd/pthread/pthread_shims.c` and
`bsd/kern/kern_proc.c`), so defining them here fails to link with duplicate
symbols. The vendored copy only declares them.

## Consequences and follow-ups

- A bare kernel now has a working pthread implementation instead of panicking
  at `pthread_init()`.
- The provider is the only kext-ABI consumer linked in so far. When pearBoot
  gains kext loading, the vendored copy should not be linked twice; the
  provider registration must then tolerate a real `pthread.kext`.
- The provider was written for an older XNU; the port keeps its algorithms but
  must be re-checked against `xnu-12377`'s callback signatures whenever XNU's
  `pthread_shims.h` table changes.
