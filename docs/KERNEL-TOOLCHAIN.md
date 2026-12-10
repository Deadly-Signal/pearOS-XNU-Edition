# Linux XNU toolchain — setup

This is the concrete companion to
[KERNEL-BUILD-LINUX.md](KERNEL-BUILD-LINUX.md). It describes the toolchain that
lets XNU's makefiles run on Linux, not the full kernel build (Phase 1).

> **Status:** bootstrapped on this Debian 13 host on 2026-12-11. The
> project-local prefix provides `migcom` (`bootstrap_cmds-138`), cctools
> `ld64-957.1`, the host-compat library and all shims. `ld64` was probed with
> the x86_64 kernel link addresses; see [BUILD-LOG.md](BUILD-LOG.md).

## What gets built

The project pins [`Allenwdk/xnu-linux-toolchain`](https://github.com/Allenwdk/xnu-linux-toolchain)
at commit:

```
961412e84745aa1a4c9a8183b583cbb6c7c95ba5
```

The bootstrap produces a self-contained prefix:

```
.toolchain/xnu-linux/
├── bin/            mig, migcom, iig, plutil, xcrun, ld, ar, strip, nm,
│                   otool, libtool, lipo, nmedit, codesign_allocate,
│                   lzfse, unifdef, ninja, tcsh, target-clang, host-clang …
├── cctools/        Apple cctools-port (ld64 and friends)
├── include/        compat headers, Block.h, dispatch/
├── lib/            libhostcompat.a, libdispatch.so, libBlocksRuntime.so
├── env.sh          exports the toolchain variables
└── src/            downloaded upstream sources (can be removed)
```

The prefix and its sources live under `.cache/` and `.toolchain/`, both
git-ignored. Nothing is installed system-wide.

## Host prerequisites (Debian/Ubuntu)

```sh
./scripts/install-deps-debian.sh
```

or manually:

```sh
sudo apt-get install build-essential clang lld llvm cmake ninja-build meson \
    git python3 flex bison autoconf automake pkg-config libssl-dev libxml2-dev \
    zlib1g-dev libbz2-dev libzstd-dev libedit-dev libncurses-dev uuid-dev \
    unifdef tcsh device-tree-compiler mtools cpio qemu-system-arm qemu-utils
```

`lzfse` is built by the bootstrap if the distro does not package it.
libdispatch and BlocksRuntime are built from source by the bootstrap, so
distro packages are not required.

On a host without root, `autoconf`/`automake` do not have to be installed
system-wide. `scripts/bootstrap-xnu-toolchain.sh` detects them and calls
[`scripts/bootstrap-host-tools.sh`](../scripts/bootstrap-host-tools.sh),
which builds pinned GNU releases into `.toolchain/host-tools` (verified by
SHA-256). To run that step on its own:

```sh
./scripts/bootstrap-host-tools.sh --jobs 2
```

Check the host:

```sh
./scripts/check-host.sh --kernel
```

## Bootstrap

```sh
./scripts/bootstrap-xnu-toolchain.sh
```

Useful options:

```sh
# fetch only, no compilation
./scripts/bootstrap-xnu-toolchain.sh --fetch-only

# choose a prefix (default: .toolchain/xnu-linux)
./scripts/bootstrap-xnu-toolchain.sh --prefix /opt/pearos-toolchain

# limit parallelism (this host: 2 vCPU)
JOBS=2 ./scripts/bootstrap-xnu-toolchain.sh
```

The script checks out the pinned commit, then runs the upstream `bootstrap.sh`.
It first provisions `autoconf`/`automake` into `.toolchain/host-tools` when
they are missing. Expect roughly 5–8 minutes on a 32-core machine; expect
considerably longer on 2 vCPU. The upstream README reports cold builds of the
kernel itself at ~205 s on 32 cores, so the kernel build will be the slow part
on this host.

## Using the toolchain

```sh
source scripts/xnu-env.sh
```

This sources the prefix's `env.sh` and adds the shims to `PATH`. It also
exports:

- `TARGET_ARCH=x86_64`
- `XNU_TARGET_TRIPLE=x86_64-apple-macos26.0`
- `XNU_FAKEROOT=build/xnu/fakeroot` (override with `FAKEROOT`)
- `SDKROOT_RESOLVED` / `HOST_SDKROOT_RESOLVED` pointing at `XNU_FAKEROOT`
- `SDKROOT=macosx`, `SDKVERSION=26.0`, `PLATFORM=MacOSX`
- `CC=scripts/xnu-cc` and `CXX=scripts/xnu-cxx`
- `HOST_CC` / `HOST_CXX`, which are the toolchain's host compilers
- `DSYMUTIL` when Debian's `dsymutil` is present (the `xcrun` shim reports the
  macOS `/usr/sbin/dsymutil`)

Override `XNU_TARGET_TRIPLE`, `XNU_SDK_VERSION` or `FAKEROOT` before sourcing
the file to change the target or staging root. The QEMU smoke test does not
source this file; it uses a freestanding `aarch64-none-elf` toolchain.

`scripts/xnu-cc` is a thin wrapper around clang:

- it adds `-target x86_64-apple-macos26.0` because XNU passes `-arch` and
  `-mmacosx-version-min`, not `-target`, and a Linux clang would otherwise emit
  ELF;
- it routes link steps to cctools `ld64` with `--ld-path`;
- it adds `-Wl,-static` when the command contains `-Wl,-kernel`. XNU's x86_64
  link line omits it even though cctools `ld64` requires it (the arm64 line
  passes it);
- it demotes the same upstream-clang diagnostics as the toolchain's own
  `target-clang` shim.

`HOST_CC` is exported explicitly because the toolchain's `target-clang` shim
treats every `-mmacosx-version-min` command as a host-tool build. That heuristic
is correct for an iOS kernel and wrong for a macOS-target x86_64 kernel.

The prefix's `env.sh` exports the remaining XNU tool variables (`MIG`, `MIGCOM`,
`HOST_COMPAT_CFLAGS`, `CCC_OVERRIDE_OPTIONS`, …) and puts the cctools wrappers
on `PATH`. Do not override `ld` with the system linker.

`scripts/xnu-host-cc` wraps the toolchain's `host-clang` for XNU's SETUP tools.
The only difference is `--ld-path=/usr/bin/ld`: those tools are ordinary ELF
programs, and cctools' Mach-O `ld64` is first in `PATH`, so clang's default
`--hash-style=gnu` would be rejected. `HOST_CXX` still uses the toolchain's
`host-clang++` because no SETUP tool is C++ yet.

## Fakeroot headers

`scripts/stage-xnu-fakeroot.sh` prepares the build SDK. It stages what a macOS
KDK provides, builds libfirehose_kernel, then runs `make installhdrs`:

| Header / library | Source | License |
| --- | --- | --- |
| `AvailabilityVersions` (`availability.pl`) | Apple open source, pinned commit | APSL 2.0 |
| `TrustCache/*.h` | Apple `xnu-8796.101.5` `EXTERNAL_HEADERS` | APSL 2.0 |
| `CoreEntitlements/V2/*.h`, `CodeSignature/Entitlements.h`, `os/internal/atomic.h` | this project | MIT |
| `os/firehose_buffer_private.h` | Apple `libdispatch-1542.100.32` | Apache-2.0 |
| pthread typedef headers (`sys/_pthread/*.h`) | generated by the staging script | APSL 2.0 (XNU header) |
| `usr/local/lib/kernel/libfirehose_kernel.a` | libdispatch `firehose_buffer.c` | Apache-2.0 |

The TrustCache headers are unchanged in 12377, but Apple moved them out of the
kernel tree into the KDK. The CoreEntitlements V2 and CodeSignature headers are
KDK-private; the shims declare only the opaque types and public entitlement
strings XNU uses. See `third_party/xnu-sdk-shims/README.md`.

## Quick validation

After the bootstrap, these should pass before attempting a kernel build:

```sh
source scripts/xnu-env.sh

# 1. MIG is the cross-platform build
migcom -version

# 2. Apple ld64 is the cctools port
ld -v

# 3. clang emits Mach-O x86_64 for the kernel target
printf 'int f(void){return 1;}\n' > /tmp/probe.c
clang -target x86_64-apple-macos26.0 -c -nostdinc /tmp/probe.c -o /tmp/probe.o
file /tmp/probe.o        # Mach-O 64-bit x86_64 object

# 4. ld64 accepts XNU's kernel layout options
#    (see docs/KERNEL-BUILD-LINUX.md for the full option set)
```

## Applying the Linux patches

The toolchain ships five patches under `patches/xnu/` in its checkout. Apply
them in filename order to a scratch clone or a fork branch:

```sh
TC=.cache/xnu-linux-toolchain
for p in "$TC"/patches/xnu/*.patch; do
    git -C xnu apply --check "$p" && git -C xnu apply "$p"
done
```

The patches are APSL-2.0 derivatives; keep their headers and record the source
commit. Do not commit them into the Apple submodule on a detached
HEAD. The long-term home is the pearOS XNU fork (see
[../patches/xnu/README.md](../patches/xnu/README.md)).

## Fakeroot

XNU's `installhdrs` plus libplatform/libdispatch headers form the "SDK" used by
the Linux build. The default is `build/xnu/fakeroot`; `scripts/xnu-env.sh`
exports it as `FAKEROOT`, `SDKROOT_RESOLVED`, `HOST_SDKROOT_RESOLVED` and
`UNIXNU_SDKROOT`. The expected shape is:

```
$FAKEROOT/
├── usr/local/include/                                    XNU public headers
├── usr/local/libexec/                                    availability.pl
└── System/Library/Frameworks/Kernel.framework/Versions/A/
    ├── Headers/                                          XNU public headers
    └── PrivateHeaders/                                   XNU private headers
```

The first staging step is `make installhdrs`, which writes into `DSTROOT`:

```sh
cd xnu
make -j2 installhdrs \
    ARCH_CONFIGS=X86_64 KERNEL_CONFIGS=DEVELOPMENT \
    MACHINE_CONFIGS=NONE \
    ARCH_STRING_FOR_CURRENT_MACHINE_CONFIG=x86_64 \
    BUILD_WERROR=0
```

libplatform and libdispatch headers are added on top when a target file needs
them; the bare kernel build reads its own headers first. `LD_KERNEL_LIBS` and
`LD_KERNEL_ARCHIVES` default to `-lcc_kext` and `-lfirehose_kernel`, which are
built by separate steps (Phase 1 remaining work).

`scripts/stage-xnu-fakeroot.sh` automates this: it pins and builds
AvailabilityVersions, installs `availability.pl`, runs `installhdrs`, and adds
the `usr/local/include/kernel -> .` symlink that `INCFLAGS_SDK` expects.

## Common failures

| Symptom | Likely cause / fix |
| --- | --- |
| `patch does not apply` on `conf/Makefile` or `osfmk/conf/files` | The local series is rebased for `12377.121.6`; if upstream changed again, rebase the hunk (see [KERNEL-BUILD-LINUX.md](KERNEL-BUILD-LINUX.md#step-3--patch-xnu)). |
| `missing autoconf` | Run `scripts/bootstrap-host-tools.sh` (no root needed), or let `bootstrap-xnu-toolchain.sh` do it automatically. |
| `ld64.lld: unknown argument: -image_base` | The wrong `ld` is on `PATH`; source `scripts/xnu-env.sh` and use cctools. |
| `archive has no table of contents` / silently missing symbols | GNU `ar` produced the archive; cctools `ar`/`ranlib` must be used. |
| `mig: fatal: no SubSystem declaration` | Wrong MIG branch; use `bootstrap_cmds` `cross_platform`. |
| `xcrun: command not found` or empty `SDKROOT_RESOLVED` | Source the env or export the `*_RESOLVED` variables. |
| `codesign: command not found` while building `SETUP` tools | Host tools are ELF; use the no-op `HOST_CODESIGN` shim. |
| `plutil: ... OpenStep` failure | The shim needs the OpenStep reader, not just `plistlib`. |
| `ctfmerge: not found` | Expected; build the `noctf` target. |
| Clang errors on `__builtin_xnu_type_*` | Apply `portable-kalloc-type-builtins.patch`; Debian clang is not Apple clang. |
| `sha256h q0, ...` rejected by the assembler | Apply `llvm-clang-arm64-crypto-asm.patch`. |
| Link step fails only with parallel make | Retry with `JOBS=1 RC_XBS=YES` to get a readable log. |
| Stale headers after changing `iig` | Delete `build/xnu/**/DriverKit/*.h` and rebuild. |
| `.d` files point at old paths | Paths are absolute; clean the build directory after moving the tree. |

## CI caching

The bootstrap is cacheable. Cache `.toolchain/xnu-linux` and
`.cache/xnu-linux-toolchain` using a key derived from:

- the pinned toolchain commit;
- the host OS image;
- the compiler package version;
- the patch set hash.

Kernel builds should be nightly/manual, not per-push. The upstream toolchain
project explicitly notes that the bootstrap cannot yet be skipped in CI without
either a cache or prebuilt artifacts.

## Security and licensing

- The toolchain is third-party code; review what it downloads.
- The kernel patches contain APSL-2.0-derived code. Keep the APSL notice.
- The shims are original MIT code from the toolchain project, not Apple code.
- Do not commit build products, downloaded source archives or Apple SDK files.
