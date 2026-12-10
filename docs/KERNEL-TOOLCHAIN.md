# Linux XNU toolchain — setup

This is the concrete companion to
[KERNEL-BUILD-LINUX.md](KERNEL-BUILD-LINUX.md). It describes the toolchain that
lets XNU's makefiles run on Linux, not the full kernel build (Phase 1).

> **Status:** the scripts below are committed, but the bootstrap has **not been
> run on this Debian 13 host yet**. `autoconf`/`automake` are missing and the
> session has no passwordless sudo. The procedure is the one documented and
> exercised upstream on x86_64 Linux.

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
Expect roughly 5–8 minutes on a 32-core machine; expect considerably longer on
2 vCPU. The upstream README reports cold builds of the kernel itself at ~205 s
on 32 cores, so the kernel build will be the slow part on this host.

## Using the toolchain

```sh
source scripts/xnu-env.sh
```

This sources the prefix's `env.sh` and adds the shims to `PATH`. It also
exports:

- `TARGET_ARCH=arm64`
- `XNU_TARGET_TRIPLE=arm64-apple-ios17.0`
- `SDKROOT_RESOLVED` / `HOST_SDKROOT_RESOLVED` when `FAKEROOT` is set.

The prefix's `env.sh` exports the XNU tool variables (`MIG`, `MIGCOM`, `CC`,
`HOST_COMPAT_CFLAGS`, `CCC_OVERRIDE_OPTIONS`, …) and puts the cctools wrappers
on `PATH`. Do not override `ld` with the system linker.

## Quick validation

After the bootstrap, these should pass before attempting a kernel build:

```sh
source scripts/xnu-env.sh

# 1. MIG is the cross-platform build
migcom -version

# 2. Apple ld64 is the cctools port
ld -v

# 3. clang emits Mach-O arm64
printf 'int f(void){return 1;}\n' > /tmp/probe.c
clang -target arm64-apple-ios17.0 -c -nostdinc /tmp/probe.c -o /tmp/probe.o
file /tmp/probe.o        # Mach-O 64-bit arm64 object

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
the Linux build. The expected shape is:

```
$FAKEROOT/
├── usr/include/            XNU + libplatform + libdispatch headers
└── usr/local/libexec/      AvailabilityVersions output (if needed)
```

Set `FAKEROOT=$PWD/.cache/fakeroot` before sourcing `scripts/xnu-env.sh`, or
export it afterwards. The exact staging steps belong to the Phase 1 build
script; this document deliberately does not pretend they are already
implemented.

## Common failures

| Symptom | Likely cause / fix |
| --- | --- |
| `patch does not apply` on `conf/Makefile` or `osfmk/conf/files` | The local series is rebased for `12377.121.6`; if upstream changed again, rebase the hunk (see [KERNEL-BUILD-LINUX.md](KERNEL-BUILD-LINUX.md#step-3--patch-xnu)). |
| `missing autoconf` | Install `autoconf`/`automake`; without sudo, build them into a local prefix. |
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
