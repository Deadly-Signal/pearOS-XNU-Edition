# pearOS XNU Edition

pearOS on the Darwin/XNU kernel: a real macOS kernel underneath an open pearOS
desktop, instead of a Linux or FreeBSD kernel. Target: **x86-64**.

> **Status: kernel builds.** XNU is pinned, the Linux cross-toolchain and
> fakeroot are built, and a `DEVELOPMENT` x86_64 Mach-O kernel links
> (`__TEXT` at `0xffffff8000200000`). There is no bootable image yet. See
> [todo.md](todo.md) for the live plan and [docs/](docs/README.md) for the
> research.

## Layout

```
xnu/                 XNU source (git submodule, xnu-12377.121.6)
src/                 userspace libraries and apps (meson)
docs/                architecture, kernel build, QEMU, decisions
patches/xnu/         kernel portability patches (until the fork carries them)
scripts/             host setup, toolchain bootstrap, QEMU helpers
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

## Documentation

- [docs/README.md](docs/README.md) — index
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — system layers and userspace
- [docs/BUILDING.md](docs/BUILDING.md) — build steps
- [docs/BUILD-LOG.md](docs/BUILD-LOG.md) — what was actually built
- [docs/QEMU.md](docs/QEMU.md) — smoke test and XNU boot plan
- [docs/DECISIONS.md](docs/DECISIONS.md) — ADRs

## License

Original code is **MIT** (see [LICENSE](LICENSE)). XNU and kernel patches are
Apple's **APSL 2.0** code; see [LICENSES/APSL-2.0.txt](LICENSES/APSL-2.0.txt)
and [docs/LICENSING.md](docs/LICENSING.md). Imported components keep their own
licenses. Commits are signed off (`git commit -s`).
