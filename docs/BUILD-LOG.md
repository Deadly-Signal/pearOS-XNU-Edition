# Build log

Chronological record of what was actually run on the development host. This is
evidence, not a tutorial: the reproducible procedure lives in
[KERNEL-TOOLCHAIN.md](KERNEL-TOOLCHAIN.md) and
[KERNEL-BUILD-LINUX.md](KERNEL-BUILD-LINUX.md).

## Host

- Linux x86_64.
- clang/LLVM 19 or newer, GNU make, meson, cmake, flex, bison, m4, perl.
- QEMU with `qemu-system-x86_64` and `qemu-system-aarch64` for the smoke test.

## 2026-12-11 — Phase 0 and Phase 1 bootstrap

### 1. Userspace and QEMU smoke test

```sh
meson setup build --werror && meson compile -C build && meson test -C build
meson setup build-qemu tests/qemu && meson compile -C build-qemu
meson test -C build-qemu
```

Result: userspace tests pass; the arm64 `-M virt` smoke payload prints
`pearOS QEMU smoke OK`. This validates clang, lld, QEMU and CI plumbing, not
XNU.

### 2. Kernel portability patch series

Imported the five `xnu-linux-toolchain` patches at
`961412e84745aa1a4c9a8183b583cbb6c7c95ba5` into `patches/xnu/`. Two were
rebased against `xnu-12377.121.6`:

- `0001-linux-host-tools`: the `conf/Makefile` `doconf` line gained
  `$(PLATFORM_FOR_CONFIG)` and `$(DOCONF_*)`;
- `0005-linux-link-shims`: `osfmk/conf/files` gained `vm_upl.c` and the
  `vm_sanitize*` sources.

Verification:

```sh
for p in "$PWD"/patches/xnu/0*.patch; do
    git -C xnu apply "$p" || break
done
git -C xnu checkout -- . && git -C xnu clean -fdq
```

Result: all five apply in series to the pristine tag (21 files, +83/−33).

### 3. Host autotools without root

The toolchain bootstrap requires `autoconf` and `automake`. When they are
missing (a minimal Linux image often lacks them), both are built from the GNU
release tarballs into `.toolchain/host-tools`, which needs no root:

```sh
export XNU_GNU_MIRROR=https://mirrors.kernel.org/gnu   # ftp.gnu.org was unreachable
./scripts/bootstrap-host-tools.sh --prefix "$PWD/.toolchain/host-tools" --jobs 2
```

Pinned inputs:

| Component | Version | SHA-256 |
| --- | --- | --- |
| autoconf | 2.72 | `ba885c1319578d6c94d46e9b0dceb4014caafe2490e437a0dbca3f270a223f5a` |
| automake | 1.17 | `8920c1fc411e13b90bf704ef9db6f29d540e76d232cb3b2c9f4dc4cc599bd990` |

Result: `autoconf (GNU Autoconf) 2.72` and `automake (GNU automake) 1.17`
in the project prefix. `scripts/bootstrap-xnu-toolchain.sh` now invokes this
automatically when needed.

### 4. Linux XNU toolchain

```sh
JOBS=2 ./scripts/bootstrap-xnu-toolchain.sh \
    > "${TMPDIR:-/tmp}/pearos-xnu-toolchain.log" 2>&1
```

The bootstrap clones the pinned toolchain into `.cache/xnu-linux-toolchain`
and builds into `.toolchain/xnu-linux`: MIG/MIGCOM, lzfse, unifdef, ninja,
tcsh, libdispatch + BlocksRuntime, cctools-port `ld64`, the host-compat
library and the shims.

Result: **complete**.

```
migcom: bootstrap_cmds-138
ld:     @(#)PROGRAM:ld  PROJECT:ld64-957.1
```

The upstream bootstrap builds cctools-port with clang; the resulting `ld64`
supports the kernel layout options and links x86_64 Mach-O.

### 5. x86_64 Mach-O link probe

The project target is x86-64, so the toolchain was probed against XNU's
x86_64 link addresses (`__HIB` at `0xffffff8000100000`, `__TEXT` at
`0xffffff8000200000`):

```sh
source scripts/xnu-env.sh
TMP=$(mktemp -d "${TMPDIR:-/tmp}/pearos-ld-probe.XXXXXX")
printf '.section __HIB,__text\n.globl _start\n_start: ret\n' > "$TMP/t.s"
clang -target x86_64-apple-macos26.0 -c "$TMP/t.s" -o "$TMP/t.o"
ld -arch x86_64 -static -e _start \
   -image_base 0xffffff8000200000 \
   -segaddr __HIB 0xffffff8000100000 \
   -o "$TMP/t.out" "$TMP/t.o"
file "$TMP/t.out"
```

Result:

```
Mach-O 64-bit x86_64 executable
__TEXT vmaddr 0xffffff8000200000
__HIB  vmaddr 0xffffff8000100000
```

Clang 19.1.7 also accepts `-target x86_64-apple-macos26.0` and emits a
`Mach-O 64-bit x86_64 object`.

### 6. Host-tools script

`scripts/bootstrap-host-tools.sh --jobs 2` was run into
`.toolchain/host-tools` to validate the no-root path used by the toolchain
wrapper. It produced autoconf 2.72 and automake 1.17 and is idempotent.

### 7. First x86_64 kernel build attempts

Configuration: `ARCH_CONFIGS=X86_64`, `KERNEL_CONFIGS=DEVELOPMENT`,
`MACHINE_CONFIGS=NONE`, `ARCH_STRING_FOR_CURRENT_MACHINE_CONFIG=x86_64`,
`BUILD_WERROR=0`, `RC_DARWIN_KERNEL_VERSION=12377.121.6`, `OBJROOT=build/xnu/obj`,
`SYMROOT=build/xnu/sym`, `DSTROOT=build/xnu/fakeroot`.

The build compiles the tree in dependency order. Each failure below stopped the
build and was fixed before the next run. All of them are macOS-SDK/KernelSupport
headers or Linux host assumptions, not x86_64 kernel logic.

| # | First failure | Cause | Fix |
| --- | --- | --- | --- |
| 1 | `make: /usr/bin/xcrun: No such file or directory` | `MakeInc.cmd` calls `xcrun` unconditionally | `patches/xnu/0001-linux-host-tools.patch` (already in series) |
| 2 | `Could not determine xnu version from SDK or KDK!` | no `System.kext/Info.plist` in the fakeroot | pass `RC_DARWIN_KERNEL_VERSION=12377.121.6` |
| 3 | `make: /usr/bin/xcrun: ...` while building `SETUP/config` | `HOST_CC` resolved through `xcrun` | `scripts/xnu-env.sh` exports `HOST_CC`; `HOST_FLEX`/`HOST_BISON`/`HOST_GM4` point at the Debian binaries |
| 4 | `ld: -kernel must be used with -static` (link probe) | XNU's x86_64 line omits `-static` | `scripts/xnu-cc` adds `-Wl,-static` when it sees `-Wl,-kernel` |
| 5 | `unable to locate .../availability.pl` | KDK tool, not in the tree | `scripts/stage-xnu-fakeroot.sh` builds and installs pinned AvailabilityVersions |
| 6 | `'TrustCache/API.h' file not found` | header moved to the KDK; gone from 12377's tree | the five headers are vendored in `third_party/trustcache/` and staged |
| 7 | `'CoreEntitlements/V2/API.h'`, `'CodeSignature/Entitlements.h'` | KDK-private headers with no open-source release | MIT compatibility shims in `third_party/xnu-sdk-shims/` |
| 8 | `'os/firehose_buffer_private.h' file not found` | libdispatch header, not installed by the toolchain | vendored in `third_party/libdispatch/`, `unifdef`-resolved at staging |
| 9 | `use of undeclared identifier 'TestDextRematch'` | Linux `iig` shim dropped the `@iig implementation` include block | toolchain patch `patches/xnu-linux-toolchain/0001-iig-forwarders.patch` |
| 10 | `const_cast from 'int' to 'const char *'` (`IOUserServer.iig.cpp`) | the same shim read `const char reason[1024]` as a type, using the length constant as the argument | same shim patch: strip `[...]` before splitting a parameter |
| 11 | `assigning to 'bool' from incompatible type 'void'` (`subr_log.c`) | a stale libdispatch `os/firehose_buffer_private.h` declared `__firehose_merge_updates` as `void`; 12377 expects `bool` | pinned Apple libdispatch (`libdispatch-1542.100.32`) vendored as `third_party/libdispatch/os/firehose_buffer_private.h` |
| 12 | `library not found for -lfirehose_kernel` | `LD_KERNEL_ARCHIVES` links a KDK library | `scripts/build-libfirehose.sh` runs MIG on `firehose.defs`/`firehose_reply.defs`, compiles `firehose_buffer.c` and archives it |

`scripts/stage-xnu-fakeroot.sh` is idempotent and is now the only fakeroot
staging entry point. `scripts/bootstrap-xnu-toolchain.sh` applies the tracked
toolchain patches after checking out the pinned revision.

### 8. First successful x86_64 kernel build

With the fakeroot staged and the patches applied:

```sh
cd xnu
source ../scripts/xnu-env.sh
export OBJROOT=$PWD/../build/xnu/obj \
       SYMROOT=$PWD/../build/xnu/sym \
       DSTROOT=$PWD/../build/xnu/fakeroot
make -j2 build \
    ARCH_CONFIGS=X86_64 KERNEL_CONFIGS=DEVELOPMENT \
    MACHINE_CONFIGS=NONE \
    ARCH_STRING_FOR_CURRENT_MACHINE_CONFIG=x86_64 \
    BUILD_WERROR=0 BUILD_LTO=0 \
    RC_DARWIN_KERNEL_VERSION=12377.121.6 \
    MAKEJOBS=-j2
```

Result: **success**.

```
build/xnu/obj/DEVELOPMENT_X86_64/kernel.development
  Mach-O 64-bit x86_64 executable, flags:<NOUNDEFS|PIE>   24 MB
  __TEXT vmaddr 0xffffff8000200000  vmsize 0x00c00000
  __HIB  vmaddr 0xffffff8000100000  vmsize 0x000c4000
  _pstart = 0xffffff8000101000 (in __HIB)
  SHA-256 bd88dba92799132c22dc450420feb23066ca2674fa06cbc939671cead5ccc98e
```

Notes:

- `kernel.development.unstripped.noctf` is the raw link output;
  `kernel.development.unstripped` adds the (empty) CTF segment, and
  `kernel.development` is the stripped Mach-O.
- `kernel.development.dSYM` is generated by Debian's LLVM `dsymutil`.
- The build is not byte-reproducible yet: the version string embeds the build
  time and host user, and the CTF step is a stub. Two-build comparison is still
  a Phase 1 item.

## Next entries

Record every kernel build attempt here with the exact make arguments, the
resulting Mach-O architecture and the first failing file if it fails.

## 2026-12-11 — pearBoot UEFI loader (build only, no boot test)

Added `src/pearboot`, the MIT Rust UEFI loader, and verified it links with the
real kernel embedded.

- `cargo test --target x86_64-unknown-linux-gnu`: 7 tests pass (synthetic
  Mach-O parsing, `boot_args` offsets, device tree, buffer bounds, and the
  real-kernel plan).
- Real-kernel plan: 13 segments, entry `0x00101000`, base `0x00100000`, segment
  end `0x018dc000`, reserved run `0x01810000` bytes.
- `cargo build --target x86_64-unknown-uefi --features efi --release`:
  `pearboot.efi`, PE32+ x86-64, 24 MB (kernel embedded).
- Meson integration is opt-in (`-Dpearboot=true -Dpearboot_kernel=<path>`);
  the default userspace build does not require Rust.

No QEMU boot is attempted in this pass. The 64-bit to 32-bit hand-off stub is
emitted and disassembles as expected but is unverified on hardware/firmware.

### 4. CI: pearBoot host tests without a kernel

The `pearboot` CI job failed in "Test the pure core" because `build.rs` required
the embedded kernel for *every* build, while `main.rs` (the `efi` binary) is the
only consumer of the image:

```
pearboot: cannot read kernel image .../build/xnu/obj/DEVELOPMENT_X86_64/kernel.development
```

CI has no XNU build, so `build.rs` now asks for the kernel only when
`CARGO_FEATURE_EFI` is set. Host builds of the core library get an empty
placeholder and skip the `real_kernel` test; `PEARBOOT_ALLOW_MISSING_KERNEL=1`
covers compile-only `efi` builds. The workflow sets a non-existent
`PEARBOOT_KERNEL` for the whole job and adds a step asserting that an `efi`
build *without* the flag and without an image still fails, so the relaxation
cannot silently produce a "bootable" loader with no kernel inside.

`tests/real_kernel.rs` also had literal `kernel_end`/`total_size` values that
drift with any kernel rebuild (`0x018dc000` no longer matched). It now derives
the run end from the segments and asserts the invariants that matter: page
alignment, the boot structure ordering and containment in the reserved run.
CI never noticed because the test skipped there, but a local run with a built
kernel was failing.


## 2026-12-11 — First QEMU boot of the x86_64 kernel

`scripts/run-pearboot-qemu.sh` (q35, 2 GiB, `-cpu Haswell`, OVMF 4M) boots
`pearboot.efi` with the kernel embedded. Problems found and fixed:

| Symptom | Cause | Fix |
| --- | --- | --- |
| `AllocateAddress` at `0x100000` fails | OVMF keeps boot-services data and ACPI NVS inside the kernel's linked physical range | reserve only the structures tail before EBS, copy segments after EBS |
| `Unsupported CPU` panic | `-cpu max` is not in `cpuid_set_cpufamily()` | boot with a known Intel family (`Haswell`) |
| divide error in `tsc_init` | TCG reports a zero `MSR_PLATFORM_INFO` bus ratio | `tscGranularity == 0` is treated as 1 (committed on the fork) |
| `Assertion c_idx == p_idx` in kalloc | a bare kernel is `KCFormatDynamic`; the portable builtins mark every view data-only | `kalloc_type_view_parse()` accepts `KCFormatDynamic` (committed on the fork) |
| panic at `thread_tid(current_thread())`, CR2 near 0 | `libfirehose_kernel.a` was compiled against the 32-bit user `mach_types.h` | put the Kernel.framework headers before `usr/include` in `scripts/build-libfirehose.sh` and rebuild the archive |
| no panic/BDS output after `PE_init_printf` | kernel console switched to graphics | add `serial=1` to the boot-args command line |
| `max_cpus_from_firmware not yet initialized` | ACPI RSDP lookup failed: EFI tables above 1 GiB and not physmap-covered | pin system/runtime/config tables in low conventional memory, fix CRC32, pack runtime VAs below `physfree` |

Result: the kernel runs `pstart`, `vstart`, `PE_init_platform`, `Idle_PTs_init`,
`i386_vm_init`, zone bootstrap, the startup subsystems and `bsd_init`
(`Darwin Kernel Version 12377.121.6`, `Kernel text base
0xffffff8000200000`). It then panics in the boot thread; the serial log now
shows the panic text with `serial=1`.

## RAM-disk root readiness during early ACPI hotplug

The generic IOBSD resource-matching barrier in `IOFindBSDRoot()` has a
30-second timeout. Early PCI hotplug concurrent with kext linking can reach
that timeout before ext4 has registered, causing ENODEV on the first mount
and a later root-vnode panic. pearBoot marks an embedded ext-family RAM disk
with `pear_root_ext4=1`; the XNU root selector requires `PearExt4RootReady`,
published only after `vfs_fsadd()` succeeds. A bounded timeout reports the
missing filesystem directly instead of entering the mount retry path.
The AML runtime QEMU regression checks readiness precedes root selection
and rejects mount retries or PID 1 failures. TSC calibration also retries
with longer sampling intervals when short firmware stalls disagree.

## 2026-12-12 — Commpage write fault and measured clocks

Boot now reaches BSD init and userland root mount with no panic.

### 1. Commpage write fault in the timer interrupt

Panic: `type = 14=page fault`, `Error code: 0x3` (present + write) at
`commPagePtr32 + 0x80` (`_COMM_PAGE_APPROX_TIME`), from
`commpage_update_mach_approximate_time()` via `thread_quantum_expire()` in the
timer interrupt.

`commpage_allocate()` clears execute permission with
`vm_protect(READ|WRITE)` *after* wiring, but `vm_map_protect()` deliberately
drops `VM_PROT_WRITE` from the pmap update for everything except the compressor
so that a later write fault can be serviced by `vm_fault()`. That left the
commpage read-only until the first write faulted; a fault in interrupt context
cannot be serviced (`kernel_trap()` refuses `vm_fault()` when interrupts were
masked at trap time).

Fix: clear execute with `pmap_protect()` instead, which keeps the page writable
and leaves the vm_map entry alone so the executable commpage-text memory entry
still extracts. Committed on the `pearos` branch as
`commpage: keep the kernel mapping writable when clearing execute`.

### 2. Clock measurement

`tsc_init()` reported `TSC: 100 MHz, BUS: 100 MHz, gran = 1` from the fixed
`FSBFrequency` pearBoot wrote. pearBoot now measures the TSC and the local APIC
timer bus clock against the UEFI stall service before `ExitBootServices` and
publishes `TSCFrequency`, `BusFrequency` and `InitialTSC` in `/efi/platform`;
`tsc_init()` prefers them. Measured: TSC ~2.53 GHz, APIC bus ~1.01 GHz. See
[CLOCKS.md](CLOCKS.md).

### 3. Current stop

```
Waiting on <dict ID="0"><key>IOProviderClass</key><string ID="1">IOMedia</string><key>Content</key><string ID="2">Apple_HFS</string></dict>
```

The kernel and userland run, but no kext registers an `IOMedia` provider, so
there is no root device. That is the next blocker.

### 4. Early kext support (booter kexts)

pearBoot now publishes a `Driver-` entry in `/chosen/memory-map`, the path
`KLDBootstrap::readBooterExtensions()` reads during IOKit startup, before root
matching runs. The entry points at a `_BooterKextFileInfo` describing an
Info.plist placed in the reserved structures tail.

Two layout details cost real debugging time and are worth recording:

- the booter path casts the property value to `_DeviceTreeBuffer` with
  **32-bit** `paddr`/`length`, while the RAM-disk path reads `uintptr_t[2]`
  (64-bit); encoding the wrong width made the kernel see length 0 and log
  `No booter-provided data for kext device tree entry`;
- `memory-map` is a child of `chosen`, so it must not be counted in the root
  node's child count. Getting that wrong made the device-tree parser read a
  phantom child and the boot hung in `rtc_set_timescale`.

The device tree is now planned at its fixed maximum size, because the memory-map
entries carry physical addresses and can only be built after the image run is
reserved.

Result, with `kextlog=0x7f37` for evidence:

```
Reading startup extensions.
"name" not a kext
1 kext personalities sent to the IOCatalogue; matching started.
Couldn't alloc class "PearBootStub"
```

A codeless kext was read, unserialized, registered and dispatched to the
catalogue. `Couldn't alloc class` is expected: the stub has no executable, so
no `PearBootStub` IOClass exists. See [KEXT-SUPPORT.md](KEXT-SUPPORT.md).

### 5. First executable booter kext

The codeless stub proved the booter path; the next step was an actual
`MH_KEXT_BUNDLE` that KXLD links against the running kernel and IOKit then
starts. `src/kexts/pearboot_stub` is that kext: an `IOService` subclass whose
personality matches `IOResources`, built by `scripts/build-kexts.sh` and
embedded in pearBoot next to the kernel.

Four separate problems had to be fixed before it linked:

- **The kernel and kext disagreed about C++ ABI.** The kernel builds with
  `XNU_TARGET_OS_OSX`, which sets `APPLE_KEXT_VTABLE_PADDING=1`; the kext did
  not, so its `IOService` vtable had 168 slots instead of 266 and KXLD
  rejected every subclass as binary-incompatible. The kext build now passes
  the same `DEPLOYMENT_TARGET_FLAGS` define, and `-keep_relocs` keeps the
  external relocation table KXLD uses to patch vtable slots.
- **There were no `com.apple.kpi.*` interfaces.** Without a kernel collection
  nothing described the kernel components, and an interface's export list is
  what KXLD resolves a kext against. `OSKext::createKernelComponentKexts()`
  now parses the kernel's existing `__LINKINFO,__symbolsets` plist and
  synthesizes one `MH_KEXT_BUNDLE` interface per component, exactly as
  `kextsymboltool` would. See [KEXT-SUPPORT.md](KEXT-SUPPORT.md).
- **The synthesized components had no `kmod_info`.** The first linked kext
  panicked while building its dependency `kmod_reference` list, because each
  interface kext is expected to own a fake `kmod_info` even though it never
  runs `loadExecutable()`. The components now allocate one.
- **SHA-256 was not available.** `OSKext::validateKextMapping()` calls
  `mach_vm_region_recurse()`, which hashes the mapping with
  `VM_KERNEL_ADDRHASH()`; that dereferences `g_crypto_funcs`, normally set by
  the corecrypto kext. The wrapper now falls back to the built-in
  `osfmk/corecrypto` digest, like the existing RNG fallbacks.

The size-based `OSUnserializeXML()` entry point also requires the last byte of
its input range to be NUL, so the plist section is copied with one extra byte
and that length is passed.

Evidence from the serial log:

```
pearos: PearBootStub kext start (id 10, addr 0xffffff7f80e01978)
...
pearos: PearBootStub IOService::start on IOResources
```

The first line is the kext's `kmod_info` start routine; the second is
`IOService::start()` dispatched by the IOCatalogue against `IOResources`,
which only works if KXLD patched the `PearBootStub` and `OSMetaClass` vtables
correctly. Boot continues past the kext and stops at the still-unmatched root
`IOMedia`/`Apple_HFS` provider.

### 6. Root mount from the RAM disk

The root-device match stopped in `IOService::publishHiddenMedia()` with
`Assertion failed: iomediaClass` (`IOService.cpp:5399`): `IOMedia` did not
exist. `setRootMedia()` had the same problem for `IOBlockStorageDriver`. The
kernel needs those classes; it does not need a workaround, so they were ported
rather than stubbed:

- `third_party/IOStorageFamily` vendors Apple's storage family
  (`IOStorageFamily-337.100.1`).
- `third_party/puredarwin-ext4` vendors PureDarwin's ext4 filesystem.
- `scripts/build-kexts.sh` builds all three bundles (`IOStorageFamily`,
  `PearBootStub`, `ext4`); pearBoot embeds and publishes each as a `Driver-`
  entry, plus `RAMDisk` and `rd=md0`.

Three things decided whether the kexts would link and start:

- **`XNU_KERNEL_PRIVATE` must stay undefined.** It is the in-kernel-only tier:
  it hides the exported `MALLOC`/`FREE` (so ext4's sources fail to compile) and
  switches `IOLib.h` to `IOMalloc_internal()`/kheap symbols the kernel does not
  export (so KXLD cannot link). Kexts, including Apple's own families, are
  built with `KERNEL_PRIVATE` only.
- **The include path must not contain the toolchain's `TargetConditionals.h`.**
  That one describes the arm64 iOS build (`TARGET_OS_IPHONE 1`), which sets
  `APPLE_KEXT_VTABLE_PADDING` to 0 and makes KXLD reject every vtable as
  malformed. `third_party/xnu-sdk-shims/TargetConditionals.h` supplies a
  macOS-flavoured one instead.
- **IOStorageFamily needs a load anchor.** Every upstream personality matches
  `IOMedia`, a class the kext itself defines, so nothing would request the
  kext. `src/kexts/iostoragefamily/glue.cpp` adds an `IOResources`/`IOBSD`
  personality (like hfs and ext4 use) plus the `_kmod_info` KXLD needs.

Serial evidence (full log: `scripts/run-pearboot-qemu.sh --log …`):

```
pearboot: RAM disk at 0x196d000
pearboot: RAM disk size 0x4000000
pearos: IOStorageFamily kext start (id 11, addr 0xffffff7f80e2f910)
pearos: IOStorageFamily loaded (IOMedia, IOBlockStorageDriver, partition schemes registered)
Added memory device md0/rmd0 (01000000/13000000) at FFFFFF800196E000 for 0000000004000000
BSD root: md0, major 1, minor 0
spec_open : si_devbsdunit initialized to (0), throttle_mask is (0x0), isssd is (0)
```

No `_mountroot failed` line follows, and `devfs_kernel_mount` succeeds, which
requires a mounted root. A negative control makes the mount unambiguous: the
same loader with a zeroed image instead prints

```
BSD root: md0, major 1, minor 0
cannot mount root, errno = 19
```

so the successful mount is ext4 reading the ext2 image.

Boot then stops one step later, in `load_init_program`, because the image has
no `/sbin/launchd`:

```
load_init_program: attempting to load /sbin/launchd
panic(cpu 0 ...): Process 1 exec of /sbin/launchd failed, errno 2 @kern_exec.c:8130
```

That is the next milestone (a userland on the mounted root), not a root-mount
failure.

## 2026-12-13 — SMP boot and the real Darwin shell

### 1. SMP page fault in `processor_init()`

With `-smp 2` the kernel faulted writing `processor_count` /
`processor_list_tail` in `__DATA_CONST`: `machine_lockdown()` seals that
segment during generic startup, while this platform registers its CPUs later,
from IOKit. x86 lockdown now records the request atomically and applies
`x86_64_protect_data_const()` once CPU initialization has also completed; the
two events may arrive in either order and protection is applied exactly once.
`ml_cpu_init_completed()` is idempotent because both the generic registration
path and `PearCPU` report completion. Verified at `-smp 1, 2, 4, 8`; see
[X86-CPU-BRINGUP.md](X86-CPU-BRINGUP.md).

### 2. launchd reached `main` but looked stopped

XNU starts PID 1 with no open descriptors, and launchd logged to fd 2, so every
write failed with `EBADF` and the boot looked dead after dyld. launchd now opens
`/dev/console` and `dup2`s it onto 0/1/2, answers the `check_in2` MIG call with
a proper port descriptor, and counts its built-in job list instead of assuming a
single entry. It starts `notifyd` and `/bin/bash`.

`scripts/build-launchd.sh` now also builds `notifyd` (previously a one-off local
binary), and `scripts/stage-darwin-userland.sh` installs both, plus toybox and
its applet symlinks when the artifact carries them. `scripts/test-darwin-shell-qemu.sh`
drives the real bash over the serial console and passes:

```
launchd -> dyld/libSystem -> bash -> input -> builtins -> exec
```

### 3. launchd jobs from plists, and d's daemons

launchd now loads every `*.plist` in `/System/Library/LaunchDaemons` and
`/usr/libexec/pearos/jobs` at the start (it reads the directory with
`opendir`/`readdir$INODE64`, the 64-bit inode name libSystem exports), keeps one
instance per label, and starts on-demand jobs at the first look-up of a
`MachServices` name. The console shell and `notifyd` became `KeepAlive` jobs, so
the shell returns after `exit` (verified) and `notifyd` stays up. They get a
login environment (`PATH`, `HOME`, `SHELL`, `TERM=vt100`, `USER`, `LOGNAME`),
since PID 1 starts with none.

Legacy `bootstrap_look_up(2)` clients (libinfo's `_od_rpc_call` and our
`lookuptest`) use the MIG `look_up2` call (0x194), which launchd did not answer;
it now replies with the exact 40-byte one-port-descriptor complex reply
(MOVE_SEND) that `___MIG_check__Reply__look_up2_t` validates, and it starts the
job whose name was looked up.

`scripts/build-pearos-daemons.sh` builds the libSystem-only daemons of `d`
(`distnoted`, `opendirectoryd`, `runningboardd`, `tccd`) from the list in
`scripts/lib/pearos-daemons.list`, together with the `lookuptest` diagnostic; the
staging script installs each binary as `/usr/libexec/pearos/<name>` and its job
plist into `/usr/libexec/pearos/jobs`. Verified in the guest: a look-up of
`com.apple.system.opendirectoryd.libinfo` starts `opendirectoryd`, which checks
its libinfo and membership services in and runs `main` while bash stays usable.
The source-build artifact now also carries CoreFoundation, Foundation and ICU.
`cfprefsd` builds against CoreFoundation and is staged only when both framework
runtimes are present. Its runtime still needs a guest boot with the expanded
artifact before it is considered verified.

`scripts/test-darwin-shell-qemu.sh --toybox --services` drives all of it:

```
PASS: launchd -> dyld/libSystem -> bash -> input -> builtins -> exec -> daemons
```

### 4. Framework runtime artifact and cfprefsd

The PureDarwin fetch script and source-build workflow now include
CoreFoundation, Foundation and ICU. CI packages their dylibs (and the versioned
framework layouts) with the shell artifact; staging installs their
install-name dylibs into `/usr/lib` plus the ICU runtime dylibs needed by
CoreFoundation. `build-pearos-daemons.sh` also builds `cfprefsd` against the
repository's CoreFoundation stub and installs its system-daemon plist only when
the selected userland artifact has both framework runtimes.

The cfprefsd Mach-O build succeeds locally. The expanded CI artifact was then
staged into a 128 MiB root image and booted in QEMU. The first run exposed two
packaging/runtime issues: dereferenced ICU aliases exhausted the original
64 MiB image, and cfprefsd's framework load command needs the versioned
`/System/Library/Frameworks/CoreFoundation.framework` executable path. Staging
now deduplicates ICU aliases, keeps the root image large enough, creates
minimal framework runtime symlinks, and bounds the optional host-UUID lookup.
Verified: launchd starts cfprefsd on lookup and it checks in
`com.apple.cfprefsd.daemon`; full preference read/write requests are not yet
tested in the guest.

### 6. UEFI framebuffer handoff

pearBoot now queries the active GOP mode before exiting boot services, rejects
unsupported or malformed formats/ranges, writes the legacy XNU `Boot_VideoV1`
fields and publishes the full framebuffer description at
`/chosen/pearOS,framebuffer`. The QEMU `q35`/OVMF shell regression passes with
GOP at physical `0x80000000`; that address is beyond the guest's reported usable
RAM. The loader currently requires the BGRX byte order because `Boot_VideoV1`
does not encode channel order. Firmware that places a framebuffer inside
ordinary usable RAM still needs an explicit memory-map carve-out before it is
safe to support.

### 7. PCI inventory and ECAM

pearBoot validates ACPI RSDP/XSDT/MCFG metadata and publishes bounded MCFG
allocations at `/chosen/pearOS,pci-mcfg`. The `PearPCIScan` kext maps the
segment-zero ECAM range through `IODeviceMemory`, falling back to mechanism 1
when no supported allocation is present. OVMF/q35 testing verifies ECAM at
`0xe0000000`, standard VGA (`1234:1111`), and modern VirtIO network
(`1af4:1041`) behind a PCIe root port, including bridge traversal and 64-bit
BAR decoding. Before `ExitBootServices`, pearBoot also snapshots UEFI PCI root
bridge `Configuration()` descriptors, validates their QWord windows, and
passes segment, bus range, and translation data in
`/chosen/pearOS,pci-root-resources`; the kext validates the handoff. This
provides the firmware's active `_CRS`-equivalent view on UEFI boots, not general
AML `_CRS` evaluation. The scanner validates assigned BARs against the decoded
windows and publishes each discovered function as a `PearPCIDevice` IOKit
service nub. During its exclusive startup window the
enumerator disables inherited bus mastering, disables decode while sizing only
assigned BARs, restores BAR/decode state without restoring bus mastering,
checks full ranges against root windows and conflicts, and adds safe MMIO ranges
to each nub's `IODeviceMemory` list. QEMU verifies the
VirtIO network's 64-bit common-config BAR at `0x800000000` with size `0x4000`,
two mapped MMIO descriptors on its IOKit nub, and provider-mediated config
reads. The nub provides a locked, validated command-register update operation;
the VirtIO driver leaves bus mastering disabled until queue activation. The
first `PearVirtIO` network transport validates the modern
capability chain, maps BAR4, resets the function, negotiates `VERSION_1` and
`MAC`, and reads the device's MAC address. It allocates DMA-backed split
virtqueues through XNU `IODMACommand`, publishes receive buffers, enables bus
mastering only after both queues are configured, and sets `DRIVER_OK`. QEMU
drives it against `scripts/virtio-net-test-peer.rs` over the framed socket
backend: the transmit queue emits a 354-byte DHCPDISCOVER and the receive queue
returns a matching DHCPOFFER, proving both directions. Ethernet frame payloads
account for the 12-byte modern `virtio_net_hdr`. The same kext also carries a
`PearVirtIOBlock` personality for the shared transport: it reads the capacity
through device config and runs read, write and flush requests as three-descriptor
chains (header, data, status). At boot it reads sector 0 (MBR signature), writes a
marker to the last sector, flushes, reads it back and compares, and the test also
checks the marker in the host disk image after QEMU exits, so the write is proven
to reach the backing store. A third personality, `PearVirtIOGpu` (`1af4:1050`), drives the 2D
path on the same transport: it negotiates `VERSION_1`, runs the control queue,
reads `GET_DISPLAY_INFO` (QEMU reports 1280x800), creates a
`B8G8R8X8_UNORM` resource, attaches a 4 MiB framebuffer spanning 119 DMA
segments, fills it with a test pattern, and publishes it with `SET_SCANOUT` and
`RESOURCE_FLUSH`. `PearVGA` drives QEMU's standard VGA (`1234:1111`) through the
Bochs DispiInterface at ports `0x1CE`/`0x1D0`: it enables decode, programs
`1280x800x32` linear mode, and paints bands plus a marker into the framebuffer
BAR. The test reads the scanout back with QEMU's QMP `screendump` and asserts the
exact pixel values (`scripts/check-vga-scanout.py`), so the display path is
verified end to end. `PearRamfb` drives QEMU's fw_cfg RAMFB device: it walks the
fw_cfg file directory through the DMA interface, allocates a physically
contiguous scanout matching QEMU's exact `stride * (height - 1) + line` size,
paints a pattern, and publishes a `RAMFBCfg` descriptor with an fw_cfg DMA write.
`scripts/test-ramfb-qemu.sh` boots RAMFB as the only display adapter and asserts
its pixels via `screendump`. Interrupt-driven completion, IOMedia/IOStorageFamily
adaptation, an IOFramebuffer adapter and the BSD `ifnet` glue are still
outstanding at this stage.

### 5. Bootable UEFI ISO

`scripts/build-pearos-iso.py` creates a FAT ESP sized from the EFI loader,
places pearBoot at `EFI/BOOT/BOOTX64.EFI`, and builds a UEFI El Torito ISO with
xorriso. The image also contains the EFI path in its ISO filesystem. Verified
locally with `xorriso -report_el_torito` and a QEMU `-cdrom` boot through
`launchd: serving the bootstrap port` and the bash prompt. The regular pearBoot
CI job builds a small compile-only loader, packages an ISO, and inspects its
UEFI El Torito entry and EFI file path.

> Note: the kexts' own `kprintf()` logs are compiled out because the kernel
> config sets `CONFIG_NO_KPRINTF_STRINGS`, which maps `kprintf()` to a no-op for
> `KERNEL_PRIVATE` code. Building the kexts with that macro redefined to 0 does
> bring the strings back (verified: the ext4 bundle then carries "registered
> ext4 filesystem"), but it also changes the surrounding header tier in ways
> that crashed the kext later in boot. The mount is proven by the negative
> control above instead; leave the macro alone until that mismatch is
> understood.

### 6. Mount a VirtIO disk through IOStorageFamily

Build the bootstrap userland and stage the Darwin root image using the
[Darwin shell test procedure](DARWIN-USERLAND.md#testing). The test boots from
the RAM disk and attaches a separate 4 MiB ext2 fixture to a modern VirtIO PCI
block function. `PearVirtIOBlock` exposes it through `IOBlockStorageDevice`,
and IOStorageFamily creates `/dev/disk0`.

`scripts/test-darwin-shell-qemu.sh --toybox --services --timeout 300` mounted
that disk with the `ext4` VFS, read the fixture file, wrote and read back a
second file, and unmounted the disk. QEMU counted two successful cache flushes,
and `debugfs` read the exact guest-written bytes from the backing image after
QEMU exited. The same run passed the Darwin shell, daemon and VGA checks and
observed VirtIO net DHCP exchange and GPU 2D scanout activation.

### 7. Validate PCI interrupt resources

With the Darwin image staged as above, rebuild the scanner and embed it:

```sh
scripts/build-kexts.sh --only PearPCIScan --force
scripts/build-pearboot.sh
scripts/test-darwin-shell-qemu.sh --toybox --services --timeout 300
```

The q35 run reported three MSI-X vectors each for block and GPU and four
for the network function behind the PCIe root port. All three tables started
at BAR1 offset `0`, with the pending-bit array at `0x800`. The test requires
validated regions for each function. Queue completion still uses polling.

### 8. Exercise the XNU external-interrupt dispatcher

After updating the kernel submodule, rebuild both copies of the shared
transport and embed the new kernel and drivers together:

```sh
scripts/build-xnu.sh
scripts/build-kexts.sh --only PearPCIScan --force
scripts/build-kexts.sh --only PearVirtIO --force
scripts/build-kexts.sh --only PearVirtIOGpu --force
scripts/build-pearboot.sh
scripts/test-darwin-shell-qemu.sh --toybox --services --timeout 300
```

QEMU q35 with two CPUs passed the GPU control, network transmit, first disk
read and cache-flush MSI-X assertions. The GPU used vector `0x90`, block
`0x91` and network `0x92`; assignment depends on driver start order. Each
marker required a new interrupt sequence and used-ring progress. The same
boot received its DHCP offer, activated 1280×800 VirtIO GPU scanout, verified
the VGA pixels, completed two disk flushes, and confirmed the guest write
persisted after shutdown. The Darwin shell and daemon checks passed.

### 9. Attach VirtIO Ethernet to the BSD stack

The network driver attaches `en0` only after `net_init_add` signals that
`dlil_init` and `ether_family_init` have run. The first attempt panicked in
`dlil_if_acquire` because PCI matching reached `ifnet_allocate` first; a packet
worker now waits on that gate instead of blocking the IOKit matching thread.
`build-userland.sh` also produces `/sbin/pearnet`, which sets an IPv4 address
through `SIOCAIFADDR` and opens a connected UDP socket.

`scripts/virtio-net-test-peer.rs` answers ARP for `10.0.2.2` and echoes the
test endpoint. The QEMU run reports `PearVirtIO: attached BSD ifnet en0` and
`24 UDP echoes verified` for
`/sbin/pearnet en0 10.0.2.15 24 10.0.2.2 7777`. The test also requires the
peer log to show one ARP reply and 24 echoes. Those round trips wrap both
eight-entry rings, exercising descriptor and DMA-slot reuse, and the guest
reports `MSI-X network completion`. Storage, GPU, VGA and shell checks also
pass in that boot.

### 10. Display service and text console on the VirtIO GPU

The scanout is published as `PearFramebuffer`; an in-bundle `PearFBTest` client
switches to 1024x768 and reads the surface back. The kernel console also mirrors
into it: the fork exports `pear_console_set_mirror` from `_cnputc` and
`pear_video_console_attach`/`pear_video_console_putc` from the video console, so
kernel logs, panics and the BSD console tty (the shell) render as text while the
serial console stays active.

Two bugs surfaced and were fixed during bring-up: a `DmaBuffer` (16 KiB of
segment array) placed on the 16 KiB kernel stack during a mode change, and
concurrent `present()` calls from the console thread and the test client
corrupting the shared control queue. Scanouts now live in two member slots, and
every control command is serialized by one lock.

`scripts/test-virtio-gpu-qemu.sh` boots with `-vga none`, waits for the display
client, and checks a 1024x768 screendump for text pixels and the console
refresh marker. It observed 10390 text pixels before the shell prompt and 22754
after it, so the shell is drawn through the same mirror. The main Darwin test
still passes its VGA pixel, storage, network, MSI-X and shell checks while
asserting the console attach and mode-switch markers.

### 11. PCI segments and ACPI runtime tests

1. With Meson, Ninja, Rust and a C++ compiler installed, run
   `scripts/test-pci-segments.sh` and `scripts/test-acpi-ec.sh`. The first
   passes pearBoot records to the production scanner with memory-backed
   ECAM. Segments 0 and 0x1234 share bus numbers; a third has no ECAM.
   This caught a bridge losing decode when there were no local BARs to size.
   The second scripts EC port cycles, including timeouts and SMBus replies.
2. Run `cargo +nightly test --manifest-path third_party/rust-acpi/Cargo.toml --lib`
   and `cargo +nightly test --locked --manifest-path src/pearboot/Cargo.toml
   --target x86_64-unknown-linux-gnu --features aml`.
3. For optional offline firmware replay, set `ACPI_DUMP` to an `acpidump`
   text file and append `firmware_capture -- --ignored --nocapture` to the
   second command. The [X230 capture](https://github.com/merge/devrandom/blob/master/ec/lenovo_acpi/acpidump-x230.log)
   (SHA-256 `296b7da26268f33feac9b0dd4ae31ceec04cc9fbe248aaef031e8641df9ed5b4`)
   yielded one MCFG range, two DMAR units, FADT, DSDT, eight SSDTs and
   98 namespace devices. Five reads used simulated memory or PCI data.
   This validates table parsing and namespace loading, not live routing.
   The expanded replay reports segment IDs, DRHD scope counts and offline
   EC/SMBus discovery candidates. The verified X230 capture reports both
   DRHDs in segment zero, EC data/command ports 0x62/0x66 and GPE 17,
   with no supported EC-nested SMBus host. It still uses five simulated
   reads and performs no live firmware register access. For a physical-machine follow-up, collect
   `sudo acpidump > acpidump.txt` and `lspci -Dnn > pci.txt` on Linux,
   keep captures outside the repository, and replay the ACPI text with
   `ACPI_DUMP`. These are read-only inventory steps; they do not validate
   actual interrupt delivery or EC ownership. Do not enable the experimental
   EC/VT-d features solely on the basis of a successful replay.
4. With the Darwin ramdisk and IRQ test kext staged, rebuild `PearPCIScan`
   using `scripts/build-kexts.sh --only PearPCIScan --force`, then run
   `PEARBOOT_FEATURES=force-aml,pci-irq-test,fixed-sci scripts/build-pearboot.sh`.
   Run `scripts/test-darwin-shell-qemu.sh --root-source aml --multi-root
   --intx --generic-intx --toybox --services`. The combined topology requires
   explicitly placing EDU on `pcie.0`. The test verified shared GSI 22,
   endpoint access under the additional root, EDU teardown, networking,
   storage persistence and the graphical shell.

### 12. Dynamic definition lifetime

Run `cargo +nightly test --locked --manifest-path src/pearboot/Cargo.toml
--target x86_64-unknown-linux-gnu --features aml unload_`. The tests
exercise 40 AML load/unload cycles across the 32-live-block limit, shared
scopes, aliases, stale handles and rejected removal with host-owned children.
The full AML suite also checks that pending notifications block removal.

### 13. Resident AML worker on q35

The XNU link now includes a freestanding Rust archive. `aml-runtime`
copies the DSDT and SSDTs through `/chosen` and opts into deferred SCI/GPE
dispatch. The worker validates lengths, signatures and checksums again,
creates one namespace and registers a bounded q35 SystemIO handler.
See [BUILDING](BUILDING.md) for the kernel and EFI build commands.

`scripts/test-aml-runtime-qemu.sh` added a PCI test device behind a bridge
and observed GPE 1 and `Notify \_SB_.PCI0.S28_.S08_ value=1`. After the shell
started, a second insertion produced `S10_` and a second GPE completion,
followed by an eject request for each slot. Device Check resolved `_ADR`
through the bridge, assigned BAR0 from the bridge's reserved 2 MiB window,
and attached the verified pci-testdev MMIO driver. Eject Request stopped and
unmapped that driver, cleared bus mastering and interrupts, ran `_EJ0`, and
released the BAR claim once config space showed the slot empty. A third
insertion reused the same BAR address. The same SCI route then acknowledged a
power-button event.

`scripts/fetch-puredarwin-userland.sh --check-cache` probes the signed OSS
mirror first and PureDarwin Hydra second, each with a bounded timeout. This
checks cache metadata only; an individual NAR transfer can still fail later.
The bootable-ISO userland fetch retries a transient transfer once and then
stops before packaging if the cache is still unavailable. The signed OSS mirror
now carries the complete pinned PureDarwin closure, and the ISO workflows
explicitly trust its key and the official Nix cache key.

The full VirtIO boot reproduced PID 1's EIO in ext4 name lookup: a valid
regular-file inode mode was rejected. Disassembly showed the kext's
mode decoder using stack space below `%rsp`, which XNU interrupt entry
can overwrite. `scripts/build-kexts.sh` now disables the red zone for all
kexts. The rebuilt decoder reserves stack space, and the full Q35
VirtIO/VT-d/link-fixture regression reached the shell and verified disk
writeback.

The Q35 link fixture now executes the firmware `_SRS` for `LNKE` and
`LNKF`. This exposed two AML issues: `CreateDWordField` kept the `_SRS`
argument wrapper instead of its buffer, and `Store` could not copy a
buffer field into an operation-region field. The guest verified both
changes in `_CRS` and in PCI configuration space, restored the original
PIRQ bytes, and then reserved 128/128 independent APIC routes.

The opt-in Q35 APIC fixture now completes the live pre-publication link
transaction. Two EDU sources are masked, the kernel holds the complete
old/new union, the narrow ICH9 RCBA owner programs `D29IR`/`D28IR`, an
injected second-write failure is rolled back and verified in hardware, and a
retry commits both revised GSIs. The full guest boot delivered interrupts on
both committed routes and reached ext4, VirtIO MSI-X, the shell and launched
services. Interrupt-only VT-d now matches XNU's x2APIC mode with
`IRTA.EIME` and ECAP EIM (QEMU needs `eim=on`), accepts a one-bus IRTE source
range only for conventional endpoints directly below validated PCIe-to-PCI
bridges, and recycles retired IRTE indices only with the PCI provider's
authenticated source-quiescence proof. The VT-d generic INTx regression
passed 96 EDU registration lifetimes with live link batch restoration and
source quiescence, exercising the fixed removal path.
