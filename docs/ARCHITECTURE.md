# Architecture

pearOS XNU Edition replaces the FreeBSD kernel used by
[pearOS BSD](https://github.com/pearOS-bsd) with Darwin's real kernel, XNU. The
desktop, frameworks and applications must then run against the **Darwin ABI**
rather than the FreeBSD one.

## Goals

1. Boot **XNU `xnu-12377.121.6`** (the macOS 26 / Tahoe generation) on x86-64.
2. Provide an open **Darwin userspace** sufficient to start `launchd`, a shell
   and the pearOS desktop.
3. Run the **pearOS desktop and apps** with the look and behaviour of pearOS on
   top of XNU.
4. Build the kernel on Linux and test it in QEMU and CI, without requiring a
   Mac for the kernel path.
5. Keep Apple's kernel and our code cleanly separated by license.

## Non-goals

- Writing a macOS clone from scratch in this repository. We reuse open Darwin
  components and the pearOS BSD userland where the ABI allows.
- Shipping Apple binaries, fonts, frameworks or a macOS system disk. See
  [LICENSING.md](LICENSING.md).
- Supporting arm64 as the first target. XNU still contains arm64 code, but the
  project objective is x86-64 and XNU's native Intel platform matches QEMU's PC
  hardware without a custom platform expert.

## Layers

```
┌─────────────────────────────────────────────────────────────┐
│ pearOS desktop: Dock, menu bar, Finder, Terminal, apps      │
│ AppKit / SkyLight / WindowServer / Solarium (pearOS BSD)     │
├─────────────────────────────────────────────────────────────┤
│ Darwin userspace: dyld, libSystem, libdispatch, libobjc,     │
│ libc++, launchd, CoreFoundation/Foundation replacements      │
├─────────────────────────────────────────────────────────────┤
│ XNU: Mach (IPC, VM, scheduler) + BSD (VFS, sockets, POSIX)  │
│      + IOKit (drivers, C++ runtime)                          │
├─────────────────────────────────────────────────────────────┤
│ Boot: SeaBIOS/OVMF → GRUB xnu → mach_kernel → launchd            │
├─────────────────────────────────────────────────────────────┤
│ Hardware: QEMU q35 (x86_64, first) → generic PC hardware      │
└─────────────────────────────────────────────────────────────┘
```

## Repository split

- `xnu/` — Apple's kernel source, pinned as a git submodule. It stays under
  APSL 2.0. Project changes belong in a fork branch and/or `patches/xnu/`.
- `src/` — our MIT-licensed userspace scaffolding. Meson is the build system.
  Today it contains `libpearos` and a hello-world app; eventually it will host
  the pearOS-specific daemons and integration code.
- `tests/qemu/` — a standalone meson project that builds a freestanding arm64
  payload and boots it on QEMU. It is an environment smoke test; the XNU boot
  test will be x86_64 and live alongside the kernel build.
- `docs/` — research and decisions. Anything important discovered about XNU,
  Linux cross-building or QEMU belongs here.

## Boot path

1. **Firmware.** QEMU's SeaBIOS or OVMF starts the bootloader.
2. **Bootloader.** GRUB's `xnu` module loads the `mach_kernel` Mach-O, builds
   the v2 boot-args block, device tree and EFI memory map, and enters XNU's
   32-bit `pstart` with `%eax` pointing at the boot args. A small project
   loader is the fallback.
3. **XNU.** Mach initialises the platform, VM and scheduler; BSD starts the
   syscall layer and mounts the root filesystem; IOKit matches drivers.
4. **Userspace.** The kernel starts `launchd` (or the pearOS `init`), which
   starts the display server and the session.
5. **Desktop.** `WindowServer`/`SkyLight` own the display; `AppKit` clients draw
   the pearOS UI.

The first milestone is much smaller: XNU reaching its console over serial in
QEMU. See [QEMU.md](QEMU.md) and [X86-64-BOOT.md](X86-64-BOOT.md).

## Kernel build

The kernel is built on Linux with a non-Apple toolchain:

- host LLVM `clang` cross-compiling to `x86_64-apple-macos26.0` (Mach-O);
- `cctools-port`'s Apple `ld64` for the kernel link (LLVM `ld64.lld` lacks
  required options);
- cross-platform MIG from `bootstrap_cmds`;
- cctools `ar`/`strip`/`libtool`/`nmedit`, plus small shims for `xcrun`,
  `plutil`, `codesign` and `ditto`;
- XNU's own `make` system, driven through environment variables — not
  `xcodebuild`.

The full reasoning and the replacement table are in
[KERNEL-BUILD-LINUX.md](KERNEL-BUILD-LINUX.md). The concrete setup is in
[KERNEL-TOOLCHAIN.md](KERNEL-TOOLCHAIN.md).

## Userspace strategy

This is the least solved part of the project, and the biggest risk.

### 1. Open Darwin foundation

Apple publishes a significant part of the userspace:

- `dyld` (the dynamic loader);
- `Libsystem` / `libc` / `libm` / `libpthread`;
- `libdispatch`, `libobjc`, `libc++`;
- `launchd`, `xnu` headers, `libplatform`;
- `CoreFoundation` (open source), `Security` (partly open).

These are the natural first userspace components. They are designed for Darwin
and mostly need a Darwin SDK to build, which is another cross-compilation
project.

### 2. pearOS BSD userland

The pearOS BSD project already contains open (BSD-2-Clause) implementations of
the desktop layer: `WindowServer`, `SkyLight`, `AppKit`, `QuartzCore`,
`Solarium`, `d` services and apps. On FreeBSD they run through `darwinator` and
a Darwin compatibility layer. On XNU, Mach and the BSD syscall layer are
native, so the porting problem changes:

- **Easier:** no need to emulate Mach traps, task/thread APIs, ports or
  `mach_vm_*`; XNU provides them.
- **Harder:** these components expect macOS frameworks and `libSystem`
  behaviours. They must be built against the Darwin ABI and the libraries we
  provide.

The plan is therefore to reuse code, not binaries: take the BSD-licensed
sources, build them against our Darwin userland, and replace the FreeBSD-only
glue.

### 3. No Apple binaries in the repository

`macdeps`-style scripts can copy Apple frameworks from a user's own Mac for
local experiments, but no Apple binary may be committed or distributed. The
repository and release images must work from open components; a user-supplied
system disk is an optional local enhancement, not a build dependency.

## Testing strategy

- **Unit level:** meson tests for `src/`.
- **Toolchain level:** CI proves clang emits Mach-O x86_64 and cctools `ld64`
  links at XNU's x86_64 kernel base.
- **QEMU smoke:** a freestanding arm64 payload on `-M virt` proves QEMU and the
  cross-linker work on the host. It is not the target architecture.
- **Kernel boot:** once XNU links, `qemu-system-x86_64 -M q35` boots the GRUB
  ISO with a timeout and scans the serial log for markers. This is the real gate.
- **Desktop:** only meaningful with a usable display path (ramfb/virtio-gpu);
  nightly or manual job.

## Main risks

1. **Toolchain drift.** The portability patches target specific clang/LLVM and
   XNU versions. Debian 13 ships clang 19; the reference work used clang 23.
   Expect to adapt patches (`-Werror`, Apple builtins, generated sources).
2. **Missing macOS SDK.** Header staging (`installhdrs`, libplatform,
   libdispatch, fakeroot) is the fragile part of the Linux build.
3. **Userspace.** XNU without a Darwin userland is just a kernel. The project
   needs a working `dyld`/`libSystem` and a display stack; this is where most of
   the effort will go.
4. **QEMU performance.** This host has no `/dev/kvm`, so x86_64 guests run under
   TCG. Boot tests are fine; a desktop is not. The desktop milestone needs a
   host with KVM or bare PC hardware.
5. **Licensing.** XNU modifications are APSL 2.0; imported pearOS code is
   BSD-2-Clause. Keep the boundary visible and record licenses per directory.

## Roadmap

See [todo.md](../todo.md). Phases:

0. infrastructure (current),
1. Linux cross toolchain and kernel build,
2. XNU boot in QEMU,
3. Darwin userspace,
4. pearOS desktop,
5. CI, release and hardware bring-up.
