# pearOS XNU Edition

A port of [pearOS](https://pearos.xyz) to the Darwin/XNU kernel — a real macOS
kernel underneath a pearOS desktop, instead of a Linux or FreeBSD kernel.

> **Status: bootstrap.** There is no bootable image yet. The XNU source is
> pinned, the Linux cross-build strategy is researched, the userspace build and
> a QEMU smoke harness are in place. See [todo.md](todo.md) for the live plan.

## Why XNU?

XNU is the kernel Apple ships in macOS and iOS. It combines:

- **Mach** — tasks, threads, ports, IPC, the scheduler and virtual memory;
- **BSD** — processes, signals, VFS, sockets and the POSIX syscall layer;
- **IOKit** — the driver model and the C++ runtime used by kexts.

Running pearOS on XNU means running the actual Darwin ABI, not an emulation
layer. The price is that the macOS userspace (AppKit, WindowServer, launchd,
libSystem…) is mostly *not* open source, so this project must supply an open
userspace — reusing open Darwin components and the existing
[pearOS BSD](https://github.com/pearOS-bsd) work where possible.

## Repository layout

```
xnu/                 XNU kernel source (git submodule, pinned to xnu-12377.121.6)
src/                 our userspace: libraries, apps, daemons (meson)
docs/                architecture, build research, decisions, QEMU notes
patches/xnu/         out-of-tree kernel patches (until the fork carries them)
scripts/             host setup, toolchain bootstrap, QEMU helpers
tests/qemu/          light bare-metal QEMU smoke test (separate meson project)
todo.md              phased checklist
```

Clone with the kernel:

```sh
git clone --recurse-submodules <this-repository>
# or, in an existing checkout:
git submodule update --init --depth 1
```

The kernel version is **`xnu-12377.121.6`** (the macOS 26 / Tahoe generation,
matching the `xnu-12377` line required by the project). The submodule currently
points at Apple's upstream repository; it will move to the pearOS fork in
[Phase 0](todo.md#phase-0--project-infrastructure).

## Quick start (userspace)

Requirements: a C compiler, Meson ≥ 1.3 and Ninja. On Debian/Ubuntu:

```sh
./scripts/install-deps-debian.sh        # optional, needs sudo
./scripts/check-host.sh
meson setup build
meson compile -C build
meson test -C build --print-errorlogs
```

## Kernel cross-build on Linux

The host is Linux (x86_64 or arm64); the target is an arm64 Mach-O kernel. This
is not supported by Apple's build instructions, but it is possible with a
non-Apple toolchain. Read:

- **[docs/KERNEL-BUILD-LINUX.md](docs/KERNEL-BUILD-LINUX.md)** — the research:
  what is missing on Linux, which tools replace what, and the recommended path;
- **[docs/KERNEL-TOOLCHAIN.md](docs/KERNEL-TOOLCHAIN.md)** — concrete setup of
  `xnu-linux-toolchain` (MIG, cctools-port ld64, host compatibility shims).

Summarised: XNU's makefiles accept every tool through environment variables, so
the macOS-only pieces can be replaced:

| macOS tool | Linux replacement |
| --- | --- |
| `clang` / `clang++` | host LLVM clang, targeting `arm64-apple-*` |
| `mig` / `migcom` | `bootstrap_cmds` cross-platform MIG |
| Apple `ld64` | [cctools-port](https://github.com/tpoechtrager/cctools-port) |
| `ar`, `strip`, `libtool`, `nmedit` | cctools-port |
| `plutil`, `xcrun`, `codesign`, `ditto` | small shims |
| Apple CTF tools | disabled (`noctf` build) |
| `libfirehose_kernel` via `xcodebuild` | MIG + clang + `libtool` script |

The critical finding: **LLVM's `ld64.lld` cannot link the XNU kernel** — it lacks
`-image_base`, `-segaddr`, `-segment_order` and `-alias_list`. Apple's real
`ld64`, ported by cctools-port, is required.

## QEMU smoke test

The light test boots a freestanding arm64 payload on `qemu-system-aarch64`
(`-M virt`) and checks the PL011 serial output. It validates the cross-compiler,
linker and QEMU before the kernel is ready:

```sh
meson setup build-qemu tests/qemu
meson compile -C build-qemu
meson test -C build-qemu --print-errorlogs
```

See [docs/QEMU.md](docs/QEMU.md) for the plan to boot XNU itself.

## Documentation

- [docs/README.md](docs/README.md) — documentation index
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — boot path and userspace strategy
- [docs/KERNEL-BUILD-LINUX.md](docs/KERNEL-BUILD-LINUX.md) — Linux kernel build research
- [docs/KERNEL-TOOLCHAIN.md](docs/KERNEL-TOOLCHAIN.md) — toolchain bootstrap steps
- [docs/QEMU.md](docs/QEMU.md) — QEMU harness and XNU boot plan
- [docs/LICENSING.md](docs/LICENSING.md) — MIT / APSL 2.0 split and sign-off rule

## Licensing

Original code in this repository is **MIT** (see [LICENSE](LICENSE)). The XNU
kernel in `xnu/` is Apple's **APSL 2.0** code and stays under APSL 2.0; see
[LICENSES/APSL-2.0.txt](LICENSES/APSL-2.0.txt) and `xnu/APPLE_LICENSE`. Patches
in `patches/xnu/` are APSL 2.0 derivatives. Imported third-party components keep
their own licenses (pearOS BSD is BSD-2-Clause).

Commits must be signed off (`git commit -s`, DCO). See
[docs/LICENSING.md](docs/LICENSING.md).
