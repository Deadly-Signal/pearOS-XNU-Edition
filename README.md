<h1 align="center">pearOS XNU Edition</h1>

![pearOS desktop](screenshots/desktop-17-12-2026.png)

pearOS on the Darwin/XNU kernel: a real macOS kernel underneath an open pearOS
desktop, instead of a Linux or FreeBSD kernel. Target: **x86-64** (`ARM64` planned for future).

> **Status: kernel boots under QEMU, mounts a root filesystem, and runs an
> interactive shell and the [basic desktop](docs/DARWIN-DESKTOP.md).** XNU is
> pinned, the Linux cross-toolchain and fakeroot are
> built, and a `DEVELOPMENT` x86_64 Mach-O kernel links (`__TEXT` at
> `0xffffff8000200000`). The MIT `pearBoot` UEFI loader boots that kernel
> through `pstart`, `vstart`, ACPI discovery and BSD init; Apple's
> IOStorageFamily and PureDarwin's ext4 kext load as booter kexts and mount the
> RAM disk as root. From there the static bootstrap `pearinit` (installed as
> `/sbin/launchd`) execs `pearsh` at `/bin/sh` on the serial console. The real
> Darwin userland boots, and WindowServer/SkyLight passes QEMU window-pixel
> and keyboard-input checks. A fresh QEMU run also verifies AppKit drawing,
> QuartzCore layer rendering, and AppKit keyboard delivery using the
> source-built graphics stack. The Darwin image runs the upstream Dock,
> Finder, Terminal and TopBar with a bundled wallpaper. See
> [todo.md](todo.md) and [docs/](docs/README.md).

## Layout

```
xnu/                 XNU source (git submodule, xnu-12377.121.6)
src/                 userspace libraries and apps (meson) and src/pearboot (cargo)
docs/                architecture, kernel build, QEMU, decisions, pearBoot
patches/xnu/         kernel portability patches (until the fork carries them)
scripts/             host setup, toolchain bootstrap, bootloader and QEMU helpers
tests/qemu/          arm64 bare-metal smoke test (separate meson project)
todo.md              phased checklist
```

Clone with the kernel:

```sh
git clone --recurse-submodules <this-repository>
git submodule update --init --depth 1       # existing checkout
```

## Quick start

Userspace (needs a C compiler, Meson ≥ 1.3 and Ninja):

```sh
./scripts/check-host.sh
meson setup build
meson compile -C build
meson test -C build --print-errorlogs
```

QEMU smoke test (arm64 payload; validates the cross toolchain and CI):

```sh
meson setup build-qemu tests/qemu
meson compile -C build-qemu
meson test -C build-qemu --print-errorlogs
```

## Kernel

The kernel is cross-built on Linux as x86_64 Mach-O with clang and
cctools-port `ld64`. The toolchain is project-local and needs no root:

```sh
./scripts/bootstrap-xnu-toolchain.sh
./scripts/stage-xnu-fakeroot.sh
source scripts/xnu-env.sh
```

The complete, copy-pasteable procedure is in
[docs/BUILDING.md](docs/BUILDING.md). The method and its rationale are in
[docs/KERNEL-BUILD-LINUX.md](docs/KERNEL-BUILD-LINUX.md); the QEMU boot path is
in [docs/X86-64-BOOT.md](docs/X86-64-BOOT.md).

## Boot loader

`src/pearboot` is an MIT-licensed Rust UEFI loader. It embeds the kernel Mach-O
and the booter kexts at build time, copies each segment to the masked physical
address `pstart` expects, builds `boot_args` v2 and a minimal device tree, and
hands off in 32-bit protected mode:

```sh
./scripts/build-kexts.sh       # IOStorageFamily, ext4, PearBootStub
./scripts/build-rootfs.sh      # 64 MiB ext2 RAM disk
./scripts/test-pearboot.sh     # host tests of the pure core
./scripts/build-pearboot.sh    # build/pearboot/pearboot.efi
```

See [docs/PEARBOOT.md](docs/PEARBOOT.md). Boot it under OVMF with
`scripts/run-pearboot-qemu.sh`; see [docs/QEMU.md](docs/QEMU.md).

## Userspace

The image carries a static bootstrap userland: `pearinit` as PID 1
(`/sbin/launchd`) and `pearsh` (`/bin/sh`), both dependency-free `no_std` Rust
Mach-O binaries that issue Darwin syscalls directly.

```sh
./scripts/build-userland.sh      # build/userspace/bin/{launchd,sh}
./scripts/test-shell-qemu.sh     # boot QEMU, drive the shell, assert results
```

See [docs/USERSPACE.md](docs/USERSPACE.md).

### Real Darwin userland

The real stack is staged on top: dyld, libSystem, libobjc, libc++/libc++abi and
the bash/zsh shells are **substituted from PureDarwin's binary cache** (a few MB,
not a from-source build), and `/sbin/launchd` is pearOS's own launchd from
[pearOS-bsd/d](https://github.com/pearOS-bsd/d).

```sh
./scripts/fetch-puredarwin-userland.sh   # download dyld/libSystem/shells/toybox
./scripts/build-launchd.sh               # pearOS launchd + notifyd
./scripts/build-pearos-daemons.sh        # distnoted, opendirectoryd, ...
./scripts/stage-darwin-userland.sh       # install into the root image
./scripts/test-darwin-shell-qemu.sh --toybox --services   # boot and drive it
```

dyld runs, resolves libSystem/libobjc/libc++ and loads launchd, which serves
the bootstrap port, loads the job plists and starts `notifyd` plus an
interactive `/bin/bash` on the serial console (the daemons check in on demand).
See [docs/DARWIN-USERLAND.md](docs/DARWIN-USERLAND.md).

## Documentation

- [docs/README.md](docs/README.md) — index
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — system layers and userspace
- [docs/BUILDING.md](docs/BUILDING.md) — build steps
- [docs/BUILD-LOG.md](docs/BUILD-LOG.md) — what was actually built
- [docs/PEARBOOT.md](docs/PEARBOOT.md) — the UEFI boot loader
- [docs/QEMU.md](docs/QEMU.md) — smoke test and XNU boot plan
- [docs/USERSPACE.md](docs/USERSPACE.md) — bootstrap init, shell and syscall ABI
- [docs/DARWIN-DESKTOP.md](docs/DARWIN-DESKTOP.md) — WindowServer, SkyLight and GUI integration
- [docs/DECISIONS.md](docs/DECISIONS.md) — ADRs

## License

Original code is **MIT** (see [LICENSE](LICENSE)). XNU and kernel patches are
Apple's **APSL 2.0** code; see [LICENSES/APSL-2.0.txt](LICENSES/APSL-2.0.txt)
and [docs/LICENSING.md](docs/LICENSING.md). Imported components keep their own
licenses. Commits are signed off (`git commit -s`).
