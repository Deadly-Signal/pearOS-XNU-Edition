# Documentation

| Document | What it answers |
| --- | --- |
| [STATUS.md](STATUS.md) | Current project status: what boots, what runs, and what is verified. |
| [ARCHITECTURE.md](ARCHITECTURE.md) | What the system is made of, how it boots, where the userspace comes from, and the main risks. |
| [KERNEL-BUILD-LINUX.md](KERNEL-BUILD-LINUX.md) | Why XNU cannot be built the Apple way on Linux, what replaces each macOS tool, and the recommended build pipeline. **Read this first.** |
| [KERNEL-TOOLCHAIN.md](KERNEL-TOOLCHAIN.md) | Concrete bootstrap steps, prefix layout, environment variables and troubleshooting for the Linux kernel toolchain. |
| [BUILD-LOG.md](BUILD-LOG.md) | Chronological evidence of what was actually built on the development host, with commands and results. |
| [BUILDING.md](BUILDING.md) | Step-by-step: toolchain bootstrap, fakeroot staging, kernel build, artifacts. |
| [PACKAGES.md](PACKAGES.md) | Initial reproducible host package archives and repository index format. |
| [QEMU.md](QEMU.md) | The current smoke test and the plan to boot XNU in QEMU (x86_64 `-M q35`; the arm64 smoke payload remains a toolchain check). |
| [VIRTUAL-DEVICES.md](VIRTUAL-DEVICES.md) | Researched implementation order for PCI, VirtIO block/network/GPU, GOP/RAMFB and QEMU VGA support. |
| [USERSPACE.md](USERSPACE.md) | The bootstrap userspace: pearinit, pearsh, the syscall ABI, why `serial=3`, and the shell QEMU test. |
| [DARWIN-USERLAND.md](DARWIN-USERLAND.md) | Build, symbol-check, and stage the complete pearOS Darwin userland and its open runtime dependencies. |
| [DARWIN-DESKTOP.md](DARWIN-DESKTOP.md) | Build coverage for the upstream app inventory, desktop frameworks, display/input adapters, and separate runtime regressions. |
| [PATCHING.md](PATCHING.md) | Robust workflow for generating and applying upstream source patches with Git three-way metadata. |
| [X86-64-BOOT.md](X86-64-BOOT.md) | The x86_64 boot path: firmware, `pstart`, `boot_args` v2, and the platform kexts. |
| [INPUT.md](INPUT.md) | PS/2 and VirtIO keyboard/pointer drivers, the normalized HID event API, and QEMU regressions. |
| [PEARBOOT.md](PEARBOOT.md) | The project's Rust UEFI loader: image planning, `boot_args`, device tree and hand-off. |
| [CLOCKS.md](CLOCKS.md) | How the TSC and local APIC bus clocks are measured in the loader and used by `tsc_init()`. |
| [LICENSING.md](LICENSING.md) | MIT/APSL 2.0 split, third-party licenses, DCO sign-off and the "no Apple binaries" rule. |
| [DECISIONS.md](DECISIONS.md) | Short architecture decision records (ADR-0001 …). |

Project-level files:

- [../README.md](../README.md) — overview and quick start.
- [../todo.md](../todo.md) — phased checklist and current blockers.
- [../patches/xnu/README.md](../patches/xnu/README.md) — how kernel patches are carried.

## Sources used for the research

- Apple XNU: <https://github.com/apple-oss-distributions/xnu> (tag
  [`xnu-12377.121.6`](https://github.com/apple-oss-distributions/xnu/releases/tag/xnu-12377.121.6))
- `xnu-linux-toolchain` (Linux cross toolchain and portability patches):
  <https://github.com/Allenwdk/xnu-linux-toolchain>
- `xnulinux` (XNU as a Linux module; builds `xnu-12377.121.6` on arm64 Linux):
  <https://github.com/AFK-surf/xnulinux>
- UniXNU (arm64 Darwin/iOS/macOS on non-Apple hardware; build system and
  `ArmVirtPlatform`): <https://github.com/UniXNU> and
  <https://unixnu.com>
- macOS-DroidVM (4K-page XNU base and toolchain):
  <https://github.com/Droid-VM/macOS-DroidVM>
- pearOS BSD (open macOS-compatible userspace on FreeBSD):
  <https://github.com/pearOS-bsd>
- cctools-port (Apple `ld64` and cctools on Linux):
  <https://github.com/tpoechtrager/cctools-port>
- MIG cross-platform port:
  <https://github.com/markmentovai/bootstrap_cmds/tree/cross_platform>
