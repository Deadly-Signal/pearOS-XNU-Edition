# Compiling XNU on Linux — research and plan

Researched on **11 December 2026** for the pearOS XNU Edition bootstrap.

Host used for this research:

| | |
| --- | --- |
| OS | Debian GNU/Linux 13 (trixie), x86_64 |
| CPU / RAM | 2 vCPU, ~7.2 GB RAM |
| Compiler | Debian clang 19.1.7 (LLVM) |
| Build tools | meson 1.7.0, ninja 1.12.1, cmake, make |
| Emulator | QEMU 10.0.13 (`qemu-system-x86_64` target; arm64 smoke test available) |
| Kernel source | XNU `xnu-12377.121.6` (`ac9718f`) |

## TL;DR

Apple's documented XNU build needs macOS, Xcode, a macOS SDK and (on Apple
Silicon) a KDK. It cannot run as-is on Linux. It is nevertheless possible to
build an **x86_64 Mach-O XNU kernel on x86_64 Linux** (the same toolchain also
handles arm64):

1. Use [`Allenwdk/xnu-linux-toolchain`](https://github.com/Allenwdk/xnu-linux-toolchain)
   to bootstrap a non-Apple toolchain: cross-platform **MIG**, **cctools-port
   `ld64`**, cctools `ar`/`strip`/`libtool`, libdispatch + BlocksRuntime,
   host-compat headers, and shims for `xcrun`, `plutil`, `codesign`, `ditto`.
2. Apply its Linux portability patches to XNU (Apple clang builtins, arm64
   crypto assembly, host tools, iig, link shims), plus this project's `iig`
   fix and KDK header shims.
3. Stage a **fakeroot** from XNU's own `installhdrs`, the TrustCache and
   libdispatch headers, and build `libfirehose_kernel` without `xcodebuild`.
4. Drive XNU's normal `make` with the tool paths injected through environment
   variables. No makefile fork is required for the tool mapping.
5. Link with **cctools-port's Apple `ld64`**. This is not optional: LLVM's
   `ld64.lld` lacks seven options used by the kernel link, including
   `-image_base` and `-segaddr`.
6. Boot the result in QEMU from a GRUB ISO, with an x86_64 platform expert and
   firmware kexts.

This host has produced a `DEVELOPMENT` x86_64 `mach_kernel`: see
[BUILD-LOG.md](BUILD-LOG.md) for the exact commands and result. Boot is the
remaining Phase 2 work ([X86-64-BOOT.md](X86-64-BOOT.md)).

A second, independent reference exists: [`AFK-surf/xnulinux`](https://github.com/AFK-surf/xnulinux)
builds **the same `xnu-12377.121.6`** on arm64 Linux and runs it as a Linux
kernel module. It is not usable on this x86_64 host, but it is the best modern
reference for the 4K-page patches, kernel-collection linking and boot
procedure.

## 1. Why the upstream instructions do not work on Linux

Apple's [XNU README](https://github.com/apple-oss-distributions/xnu#how-to-build-xnu)
assumes:

| Requirement | Why Linux fails | Linux replacement |
| --- | --- | --- |
| Xcode / `xcrun` | Not available; `MakeInc.cmd` resolves tools through `xcrun -find` | Shims + environment-variable injection |
| macOS SDK (`SDKROOT`) | Provides system headers and stubs | Fakeroot built from `installhdrs` + open headers |
| KDK (Apple Silicon) | Contains Apple kernel headers | XNU's own generated headers / fakeroot |
| `mig` / `migcom` | Shipped in Xcode | `bootstrap_cmds` `cross_platform` branch |
| Apple `ld64` | Linux `ld` cannot produce Mach-O kernel layouts | `cctools-port`'s port of Apple `ld64` |
| `ar`, `strip`, `libtool`, `nmedit` | GNU tools produce incompatible archives/objects | cctools-port equivalents |
| DTrace CTF tools | Apple-specific; not packaged for Linux | Disabled (`noctf` build) |
| `codesign` on host tools | macOS-only signature step | No-op shim (host tools are ELF) |
| `plutil` | Not available | Python `plistlib` shim (plus OpenStep reader) |
| `xcodebuild` for `libfirehose_kernel` | Xcode only | MIG + clang + `libtool` script |
| `iig` (DriverKit interface generator) | Xcode only | Python reimplementation |

XNU's README also notes that a macOS build needs `AvailabilityVersions`,
`libdispatch`, and XNU headers installed into the SDK before the kernel can be
built. On Linux these become the fakeroot and host-compat layer.

### The one structural finding that makes this feasible

`makedefs/MakeInc.cmd` resolves almost every tool with a guard of the form:

```make
ifeq ($(origin CC),undefined)
    export CC := $(shell $(XCRUN) -sdk $(SDKROOT) -find clang)
endif
```

That means **every tool can be supplied from the environment**, and the
`xcrun` path is never taken if the variable is already defined. The same is
true for `SDKROOT_RESOLVED`, `SDKVERSION`, `PLATFORM`, `MIG`, `MIGCOM`,
`STRIP`, `LIBTOOL`, `OTOOL`, `NM`, `NMEDIT`, `UNIFDEF`, `DSYMUTIL`, and the
`HOST_*` tools. This is why no full makefile fork is needed.

XNU's own host tools (`setsegname`, `kextsymboltool`, `decomment`,
`installfile`, `replacecontents`) are compiled with `HOST_CC`; on Linux they
become ordinary ELF programs. `genassym` compiles and post-processes assembly,
so it does not execute target code on the host. `config/newvers.pl` is Perl and
the symbolset scripts are shell, both portable.

## 2. Toolchain mapping

| XNU variable | macOS source | Linux replacement |
| --- | --- | --- |
| `CC`, `CXX` | `xcrun -find clang` | `scripts/xnu-cc`, `scripts/xnu-cxx` around host clang, targeting `x86_64-apple-macos26.0` |
| `MIG` | Xcode `mig` | `bootstrap_cmds/migcom.tproj/mig.sh` |
| `MIGCOM` | Xcode `migcom` | `bootstrap_cmds` `migcom` |
| `MIGCC` | `CC` | clang |
| `STRIP` | Xcode `strip` | cctools-port `strip` |
| `LIBTOOL` | Xcode `libtool` | cctools-port `libtool` |
| `LIPO` | Xcode `lipo` | cctools-port `lipo` |
| `OTOOL` | Xcode `otool` | cctools-port `otool` |
| `NM` | Xcode `nm` | cctools-port `nm` (or `llvm-nm`) |
| `NMEDIT` | Xcode `nmedit` | cctools-port `nmedit` |
| `AR`, `RANLIB` | Xcode | cctools-port `ar`, `ranlib` |
| `UNIFDEF` | Xcode / distro | `unifdef` (built by bootstrap) |
| `DSYMUTIL` | Xcode `dsymutil` | LLVM `dsymutil` |
| `HOST_CC` | `xcrun -find clang` | system `cc` |
| `HOST_FLEX`, `HOST_BISON`, `HOST_GM4` | Xcode | `flex`, `bison`, `m4` |
| `HOST_CODESIGN` | `/usr/bin/codesign` | no-op shim |
| `PLUTIL` | `/usr/bin/plutil` | Python shim (`plistlib`, OpenStep reader) |
| `CTFCONVERT`, `CTFMERGE` | Apple DTrace | absent → build `noctf` |
| `IIG` | Xcode `iig` | Python reimplementation |
| `XCRUN` | `/usr/bin/xcrun` | shim; not called when variables are set |
| `SDKROOT_RESOLVED`, `HOST_SDKROOT_RESOLVED` | `xcrun -show-sdk-path` | fakeroot path |
| `SDKVERSION`, `PLATFORM` | `xcrun` | values matching the fakeroot |
| `PAX` | `/bin/pax` | only used by `installsrc`, not `make build` |

## 3. Approaches evaluated

### A. `xnu-linux-toolchain` + XNU make (recommended)

Repository: <https://github.com/Allenwdk/xnu-linux-toolchain>

Pinned research revision: `961412e84745aa1a4c9a8183b583cbb6c7c95ba5`
(the script will use this until a project fork/pin is chosen).

What it provides:

- `bootstrap.sh` builds MIG, lzfse, unifdef, ninja, tcsh, libdispatch +
  BlocksRuntime, cctools-port, and the host-compat static library;
- `toolchain/` contains shims for `iig`, `plutil`, `xcrun`,
  `compression_tool`, `codesign`, `ditto`, `sw_vers`, `sysctl`, `ld`, `ar`,
  `strip`, `nm`, `otool`, `lipo`, `libtool`, `nmedit`, `codesign_allocate`,
  `ranlib`, `target-clang` and `host-clang`;
- `patches/xnu/` contains the Linux portability patches;
- its `docs/LINUX-BUILD.md` records a full arm64 kernel and prelink build on
  **Arch Linux x86_64** with clang 23 — exactly the host/target combination we
  need.

The upstream project drives XNU through UniXNU's `unixnu build kernel`. For
pearOS we only need the toolchain and the patches; the kernel configuration
must be supplied by our own build entry point (Phase 1), using the same
environment variables.

### B. `xnulinux` / macOS-DroidVM (reference, arm64-hosted)

Repositories:

- <https://github.com/AFK-surf/xnulinux>
- <https://github.com/Droid-VM/macOS-DroidVM>

`xnulinux` builds XNU `xnu-12377.121.6` **natively on an arm64 Linux host** and
loads it as a kernel module. It is not a cross-build and its documented
requirements are:

- arm64 Linux with PAC (`FEAT_PAuth`);
- 4K pages;
- at least 16 GB RAM;
- an Apple Silicon or arm64 bare-metal host for the full experience.

It is extremely useful for:

- the exact target version (`12377.121.6`, same as ours);
- 4K-page XNU patches and the `LINUX64` machine layer;
- kernel-collection linking (`scripts/kclink`, `scripts/apple-kc/link.sh`);
- a proven QEMU/VM boot flow and kext set (disk, framebuffer, input, network).

It is **not** the primary path here because this host is x86_64 and cannot run
the result. We will use it as a cross-check and as a source of patches once the
kernel builds.

### C. macOS runner or macOS VM (fallback)

A macOS build with Xcode is the reliable reference. It is useful to:

- produce a known-good kernel for comparing Mach-O layout and symbols;
- validate that a failure is in our Linux toolchain rather than in XNU;
- unblock userspace work while the Linux kernel path is being finished.

It is not acceptable as the only path: GitHub macOS runners are ~10× the cost
of Linux runners and the project's stated goal is to cross-compile here.

### D. Darling (not applicable)

Darling is a macOS **userspace** compatibility layer on Linux. It does not build
or boot the XNU kernel, so it cannot satisfy this project's goal.

## 4. Recommended pipeline

```
host packages
      │
      ▼
scripts/bootstrap-xnu-toolchain.sh ──► .toolchain/xnu-linux/
      │                                  (MIG, ld64, cctools, libdispatch,
      │                                   hostcompat, shims)
      ▼
patches/xnu/*.patch  ──►  xnu/ (clean submodule working tree)
      │
      ▼
fakeroot: installhdrs + libplatform + libdispatch + firehose
      │
      ▼
make (env-injected tools, ARCH_CONFIGS=ARM64)
      │
      ├── mach.*.kext / kernel Mach-O
      └── kexts
      │
      ▼
kernel collection (prelink)
      │
      ▼
QEMU (-M virt) ──► XNU console
```

### Step 1 — host dependencies

Minimum for the toolchain: `git cmake make clang python3 flex bison autoconf
automake pkg-config`, plus development headers for libdispatch, zlib, bzip2,
zstd, editline/ncurses and OpenSSL. `lld`/`llvm` are useful for inspection.
See [KERNEL-TOOLCHAIN.md](KERNEL-TOOLCHAIN.md) for the Debian package list.

### Step 2 — bootstrap the toolchain

The script will be added in Phase 1. It should clone the pinned toolchain,
build it into `.toolchain/xnu-linux` (outside the source tree, ignored by git)
and source its `env.sh`.

### Step 3 — patch XNU

The portability patches are tracked in [`patches/xnu/`](../patches/xnu) as an
ordered series. They were imported from `xnu-linux-toolchain` at
`961412e84745aa1a4c9a8183b583cbb6c7c95ba5`; two were rebased for the context
changes in `xnu-12377.121.6`. Keep the submodule clean: either work on a branch
in the fork or apply the series in a scratch clone used by the build.

| Patch | Purpose | Applies to `12377.121.6`? |
| --- | --- | --- |
| `0001-linux-host-tools` | `XCRUN`/`PAX`/`PLUTIL`/`HOST_CODESIGN` via `PATH`; host-compat flags; `tcsh` for `doconf`; remove hard-coded `/usr/sbin/sysctl`. | ✅ yes, rebased |
| `0002-portable-kalloc-type-builtins` | Replaces Apple-clang-only `__builtin_xnu_type_*` with a conservative fallback. | ✅ yes |
| `0003-llvm-clang-arm64-crypto-asm` | Chooses `qN` vs `vN.4s` assembler syntax by parser capability. | ✅ yes |
| `0004-iig-method-forwarders` | Hand-written forwarders for methods the Python `iig` does not generate. | ✅ yes |
| `0005-linux-link-shims` | PGO hooks, `__cxa_atexit`, and old VM test API names. | ✅ yes, rebased |

The rebased versions were verified with `git apply` in series against a clean
checkout of the pinned tag on 2026-12-11. The context drift was mechanical:
the `conf/Makefile` `doconf` command line gained
`$(PLATFORM_FOR_CONFIG)`/`$(DOCONF_*)` arguments, and `osfmk/conf/files`
gained new VM sources (`vm_upl.c`, `vm_sanitize*`) around the insertion point.

The UniXNU tree carries additional device/platform patches (SDK-root
redirection, platform experts, prelink). We will import only what the QEMU
target needs.

### Step 4 — build the fakeroot and firehose

XNU's `installhdrs` produces the public kernel headers. Stage them together
with libplatform and libdispatch headers into a fakeroot. `libfirehose_kernel`
is built directly with MIG + clang + `libtool`, removing `xcodebuild` from the
kernel path.

The x86_64 path starts with XNU's own headers only:

```sh
cd xnu
make -j2 installhdrs \
    ARCH_CONFIGS=X86_64 KERNEL_CONFIGS=DEVELOPMENT \
    MACHINE_CONFIGS=NONE \
    ARCH_STRING_FOR_CURRENT_MACHINE_CONFIG=x86_64 \
    BUILD_WERROR=0 RC_DARWIN_KERNEL_VERSION=12377.121.6
```

with `OBJROOT`, `SYMROOT` and `DSTROOT` exported by the caller. `scripts/xnu-env.sh`
points `SDKROOT_RESOLVED`/`HOST_SDKROOT_RESOLVED` at the same directory.

The kernel also needs two things the macOS KDK normally provides:

- **AvailabilityVersions** → `usr/local/libexec/availability.pl`, used to
  generate `_posix_availability.h`. Apple's open-source
  `AvailabilityVersions` is pinned and built (self-preprocessed) into the
  fakeroot.
- **TrustCache headers** → `usr/local/include/TrustCache/`. `xnu-12377`
  includes `<TrustCache/API.h>` from `osfmk/vm/pmap_cs.h`,
  `bsd/sys/trust_caches.h` and `libkern/amfi/amfi.h`. The five headers are
  carried in `third_party/trustcache/` and installed verbatim.

`scripts/stage-xnu-fakeroot.sh` performs both steps, runs `installhdrs` and
adds the `usr/local/include/kernel -> .` symlink (the tree's `INCFLAGS_SDK`
points one level deeper than `installhdrs` writes). It is idempotent and takes
`--jobs N`. Re-run it after any change to the header lists. It also generates
the `sys/_pthread/_pthread_*.h` typedef headers the SDK normally provides and
builds `libfirehose_kernel.a` with `scripts/build-libfirehose.sh`.

The reference UniXNU arm64 build also stages:

- **AvailabilityVersions** → `usr/local/libexec/availability.pl`;
- **libplatform** → `usr/local/include` and the Kernel.framework private
  headers;
- **libdispatch** → `usr/include/os/*.h`, preprocessed with
  `unifdef -DKERNEL=1 -DOS_FIREHOSE_SPI=1 …`;
- `TargetConditionals.h` (normally supplied by the iPhoneOS SDK);
- **`libcc_kext.a`** → `usr/local/lib/kernel/libcc_kext.a`, built from
  compiler-rt's InstrProfiling sources with `-mkernel -DKERNEL_USE`, because
  XNU links `-lcc_kext`.

The toolchain's `docs/LINUX-BUILD.md` notes two sharp edges:

- `installhdrs` output is cleaned during tree assembly; it must be staged
  before archive/kext builds;
- the `libfirehose_kernel` private headers (`chunk_private.h`,
  `tracepoint_private.h`, `firehose_types_private.h`) and `sys/_pthread/*`
  headers must be staged (the public xnu tree has some of them under
  `libkern/firehose/`).

UniXNU's `scripts/linux/prepare-xnu.py` also applies three source rewrites that
are not in the five public patches:

- `bsd/kern/makesyscalls.sh`: remove the bogus `\(sy_call_t *\)` escapes that
  Debian's default `mawk` preserves, which breaks `init_sysent.c`;
- `osfmk/arm64/corecrypto/arm64_isa_compatibility.h`: treat upstream clang like
  new Apple clang (standard vector syntax);
- `SETUP/kextsymboltool/kextsymboltool.c`: Linux `lseek()` on `/dev/null`
  returns 0, which the tool misreads as a full disk during export checks.

Budget for adapting or borrowing these in Phase 1. They are small but real.

### Step 5 — drive make

The x86_64 configuration uses the generic PC machine (`NONE`), the static
kernel base from `MakeInc.def`, no machine-specific KDK, and **no LTO**:

```sh
make -C xnu build \
    ARCH_CONFIGS=X86_64 MACHINE_CONFIGS=NONE \
    ARCH_STRING_FOR_CURRENT_MACHINE_CONFIG=x86_64 \
    KERNEL_CONFIGS=DEVELOPMENT BUILD_WERROR=0 BUILD_LTO=0 \
    RC_DARWIN_KERNEL_VERSION=12377.121.6 \
    MAKEJOBS=-j"$JOBS"
```

`MACHINE_CONFIGS=NONE` is what `SUPPORTED_X86_64_MACHINE_CONFIGS` declares.
`KERNEL_TEXT_BASE` resolves to `0xffffff8000200000` with `SLIDE=0x00`.

`BUILD_LTO=0` is required with the Linux toolchain. `DEVELOPMENT` normally
enables LTO (`LTO_ENABLED_DEVELOPMENT = 1`), and the final pre-LTO link leaves
`ld64` with bitcode symbols it cannot assign addresses to:
`ld: reference to symbol (which has not been assigned an address) _strnlen`.
The upstream UniXNU 4K baseline also builds with `BUILD_LTO=0`.

The arm64 reference below remains useful when the same series is used for the
arm64 smoke/kernel experiments. UniXNU's 4K baseline gives a concrete, working
invocation (from `scripts/build-xnu-4k-baseline.sh`):

```sh
make -C xnu build \
    SDKROOT=iphoneos ARCH_CONFIGS=ARM64 MACHINE_CONFIGS=BCM2837 \
    KERNEL_CONFIGS=DEVELOPMENT \
    ARCH_STRING_FOR_CURRENT_MACHINE_CONFIG=arm64 \
    LARGE_MEMORY_DEFINE=-UARM_LARGE_MEMORY \
    ARM64_LINK_ADDR=0xfffffff007004000 \
    ARM64_PLKSEG_ADDR=0xfffffff004004000 \
    DEPLOYMENT_TARGET_FLAGS="-miphoneos-version-min=17.0 -DXNU_TARGET_OS_IOS" \
    DEPLOYMENT_LINKER_FLAGS="-Wl,-ios_version_min,17.0" \
    RC_DARWIN_KERNEL_VERSION=... RC_ProjectSourceVersion=... \
    BUILD_LTO=0 BOUND_CHECKS=0 BUILD_WERROR=0 MAKEJOBS=-j"$JOBS" \
    CFLAGS_EXTRA="..." \
    TIGHTBEAMC=tightbeamc-not-supported BUILD_DSYM=0 \
    MEMORY_SIZE="$(getconf _PHYS_PAGES) * $(getconf PAGE_SIZE)" \
    SYSCTL_HW_PHYSICALCPU="$(nproc)" SYSCTL_HW_LOGICALCPU="$(nproc)" \
    LD_KERNEL_LIBS="$FAKEROOT/usr/local/lib/kernel/libcc_kext.a" \
    OBJROOT=... SYMROOT=... DSTROOT=...
```

Notes:

- `BCM2837` is UniXNU's 4K-page baseline machine config (Raspberry Pi 3
  derived), not QEMU `virt`. It is a known-working arm64 kernel configuration;
  the QEMU platform expert (`ArmVirtPlatform`) is added as an extra archive and
  a device tree later.
- `MEMORY_SIZE` is passed as a make expression in the reference script; compute
  it in the wrapper instead of pasting shell arithmetic into make.
- `PLATFORM=iPhoneOS`, `HOST_CC=<host-cc wrapper>` and `MIGCOM=<migcom>` are
  exported by the Linux environment on the reference build.
- The UniXNU source also has an `ios`/`macosx` target switch
  (`XNU_TARGET_OS_IOS` vs `XNU_TARGET_OS_OSX`). The macOS target gives IOKit
  the padded vtables and alignment macOS kexts expect; the iOS target is the
  proven boot baseline. For pearOS we should start with the proven target and
  evaluate the macOS one when userspace compatibility demands it.
- The `xnu-12377` line adds its own patches and machine configs in the
  `UniXNU-uke` device repository (`patches/xnu-12377/`). Do not assume the
  `xnu-10063` reference arguments apply unchanged.

Do **not** use `TARGET_CONFIGS` blindly: Apple Silicon platform names pull in
KDK headers and board-specific code. The QEMU/virtual platform configuration
must come from the platform expert (UniXNU `ArmVirtPlatform` or the
macOS-DroidVM configuration).

### Step 6 — verify the artifact

Acceptance checks for Phase 1:

- `file` reports `Mach-O 64-bit arm64`;
- `__TEXT` is at `0xfffffff007004000` (the standard arm64 kernel base);
- the prelink segments are present (`__PRELINK_TEXT`, `__PRELINK_INFO`,
  `__PLK_*`, `__LINKINFO`);
- `LC_BUILD_VERSION` has sane `minos`/`sdk` values;
- two clean builds produce the same SHA-256;
- `otool -l` / `llvm-objdump --macho` can read every segment.

### Step 7 — boot

See [QEMU.md](QEMU.md). The kernel alone is not bootable: it needs a platform
expert, a device tree, a bootloader payload and a kernel collection.

## 5. Critical details and traps

### `ld64.lld` is not a substitute for Apple `ld64`

The kernel link uses options that LLVM's Mach-O linker does not implement:

| Option | Used by | `ld64.lld` | cctools `ld64` |
| --- | --- | --- | --- |
| `-image_base` | `LDFLAGS_KERNEL_GENARM64` | ✗ | ✓ |
| `-segaddr` | `LDFLAGS_KERNEL_GENARM64` | ✗ | ✓ |
| `-segment_order` | `LDFLAGS_KERNEL_SEGARM64` | ✗ | ✓ |
| `-alias_list` | `LDFLAGS_KERNEL_ONLY` | ✗ | ✓ |
| `-version_load_command` | `LDFLAGS_KERNEL_GEN` | ✗ | ✓ |
| `-new_linker` | `LDFLAGS_KERNEL_GEN` | ✗ | ✓ |
| `-ios_version_min` | `DEPLOYMENT_LINKER_FLAGS` | ✗ (only `-platform_version`) | ✓ |

Without `-image_base`/`-segaddr` the kernel links at `__TEXT` 0x0 and the
prelink ABI audit fails (`Native IOPMGR/IOService entry differs at 2`). Use
cctools-port.

### Use cctools `ar`/`ranlib`

GNU `ar` archives are rejected by cctools `ld64` (`unknown-unsupported file
format` or `archive has no table of contents`), and the linker can silently
skip the whole archive. The shims must route `ar`, `ranlib`, `strip`, `nm`,
`otool`, `lipo`, `libtool` and `nmedit` to cctools.

### CTF is optional

Apple's `ctfconvert`/`ctfmerge`/`ctfdump` have no Linux port in this toolchain.
`MakeInc.cmd` disables CTF when the tools are absent; build the `noctf`
product. The reference build consumes `...unstripped.noctf`.

### `codesign` on host tools

`SETUP/*/Makefile` signs freshly built host tools. Those are ELF on Linux, so
signing is meaningless. Inject a no-op `HOST_CODESIGN` (and point
`HOST_CODESIGN_ALLOCATE` at cctools) or patch the makefiles.

### `plutil` must understand OpenStep plists

`config/Makefile` calls `plutil -lint -s` and `plutil -convert binary1 -s` on
`symbolsets.plist`. A Python `plistlib` shim handles XML/binary, but some build
files (`project.pbxproj`) are OpenStep-format plists and need a small parser.

### MIG `-I` syntax

`mig.sh` treats a separated `-I <path>` incorrectly; use `-I<path>`. The
cross-platform MIG has been tested against real XNU `.defs`, including
`-mach_msg2` and modern `mig_strncpy_zerofill_support`.

### `iig` and DriverKit

The Python `iig` generates the macros and class shells the kernel needs, but
the generated `X_*_Invoke` functions are stubs returning
`kIOReturnUnsupported`. This is enough to link and pass prelink, **not** enough
for DriverKit RPC at runtime. This matters only if the QEMU platform uses
DriverKit-based drivers; keep that in mind before porting them.

### `-Werror` and Apple clang diagnostics

The driver build scripts rebuild their warning flags, so wrapping the compiler
does not help. Use `CCC_OVERRIDE_OPTIONS` (read directly by the clang driver
and appended after every argument) to downgrade only the known diagnostics:

```sh
export CCC_OVERRIDE_OPTIONS="+-Wno-error=missing-designated-field-initializers +-Wno-error=unused-but-set-global"
```

Never turn off `-Werror` globally.

### 4K vs 16K pages

macOS arm64 uses 16K pages; iOS and many non-Apple arm64/QEMU setups use 4K.
XNU `12377` supports both, but the platform expert, kernel collection and
kexts must agree. The `xnulinux` project explicitly relies on a 4K kernel.
For QEMU `virt`, 4K is the pragmatic first target; 16K may come later for a
more macOS-like configuration. This is recorded as an open decision in
[DECISIONS.md](DECISIONS.md).

### arm64 vs arm64e

Apple ships arm64e (pointer authentication) kernels. QEMU TCG and most
non-Apple hardware do not provide a usable arm64e environment. Build plain
`arm64` first. arm64e can be a later hardware-bring-up milestone.

### build determinism

The toolchain is sensitive to incremental state and stale paths. The upstream
project explicitly has not verified reproducible builds; it also reports that
parallel `make` occasionally fails at the link step and suggests
`JOBS=1 RC_XBS=YES` when debugging. Our Phase 1 acceptance includes two clean
builds with identical hashes.

## 6. Verification status (be honest)

| Check | Status |
| --- | --- |
| XNU `12377.121.6` cloned and pinned | ✅ done |
| Debian clang emits Mach-O x86_64 objects | ✅ verified on this host: `Mach-O 64-bit x86_64 object` |
| XNU make resolves tools from the environment | ✅ verified by reading `makedefs/MakeInc.cmd` |
| Portability patches apply to the pinned tag | ✅ all five apply in series (two rebased) |
| Linux toolchain bootstrap | ✅ done on this host (`.toolchain/xnu-linux`) |
| Full XNU kernel build on Linux | ✅ `DEVELOPMENT` x86_64 Mach-O, `BUILD_LTO=0` (see [BUILD-LOG.md](BUILD-LOG.md)) |
| Kernel collection link | ⬜ not run |
| XNU boot in QEMU | ⬜ not run |

The kernel links with `_pstart` at `0xffffff8000101000` and `__TEXT` at
`0xffffff8000200000`. LTO has to stay off until the cctools `ld64` pre-LTO link
is fixed. Boot is still the main technical risk of Phase 2.

## 7. CI plan

The kernel build is too heavy for every push on this host. Proposed jobs:

1. **`userspace`** (every push): meson build + tests, fast.
2. **`qemu-smoke`** (every push): build the freestanding arm64 payload and boot
   it on `qemu-system-aarch64`.
3. **`cross-check`** (every push): compile a Mach-O arm64 object and assert the
   file format; proves the cross-compiler path.
4. **`kernel`** (nightly/manual): bootstrap the cached toolchain, apply
   patches, build the kernel, upload the Mach-O artifact. Run on
   `ubuntu-latest`; cache the toolchain by content hash.
5. **`boot`** (after `kernel`): boot the artifact in QEMU with a timeout and
   scan the serial log for markers.

The toolchain bootstrap is 5–8 minutes on 32 cores and needs a cache. Kernel
builds are the expensive part; do not run them on every commit.

## 8. QEMU implications

QEMU `-M virt` gives us:

- a PL011 UART at `0x09000000` (already used by our smoke payload);
- GICv2/v3, generic timer, PSCI;
- virtio-mmio and virtio-pci devices;
- a device tree describing all of it;
- 4K page granularity;
- TCG execution on this x86_64 host.

XNU does not know `virt` out of the box. UniXNU's
[`ArmVirtPlatform`](https://github.com/UniXNU/ArmVirtPlatform) is a platform
expert specifically for QEMU and is the most promising starting point. The
macOS-DroidVM / xnulinux stacks provide alternative platform code and a
proven virtio kext set.

A kernel collection, not a raw `mach_kernel`, is what modern XNU boots from.
Linking it is part of Phase 2.

## 9. Sources

- Apple XNU README and source:
  <https://github.com/apple-oss-distributions/xnu/tree/xnu-12377.121.6>
- `xnu-linux-toolchain` README and `docs/LINUX-BUILD.md`:
  <https://github.com/Allenwdk/xnu-linux-toolchain>
- `xnulinux` README:
  <https://github.com/AFK-surf/xnulinux>
- UniXNU:
  <https://github.com/UniXNU/UniXNU> and <https://unixnu.com>
- UniXNU `ArmVirtPlatform`:
  <https://github.com/UniXNU/ArmVirtPlatform>
- macOS-DroidVM:
  <https://github.com/Droid-VM/macOS-DroidVM>
- pearOS BSD:
  <https://github.com/pearOS-bsd>
- cctools-port:
  <https://github.com/tpoechtrager/cctools-port>
- MIG cross-platform port:
  <https://github.com/markmentovai/bootstrap_cmds/tree/cross_platform>
- lzfse:
  <https://github.com/lzfse/lzfse>
