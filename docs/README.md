# Documentation

| Document | What it answers |
| --- | --- |
| [ARCHITECTURE.md](ARCHITECTURE.md) | What the system is made of, how it boots, where the userspace comes from, and the main risks. |
| [KERNEL-BUILD-LINUX.md](KERNEL-BUILD-LINUX.md) | Why XNU cannot be built the Apple way on Linux, what replaces each macOS tool, and the recommended build pipeline. **Read this first.** |
| [KERNEL-TOOLCHAIN.md](KERNEL-TOOLCHAIN.md) | Concrete bootstrap steps, prefix layout, environment variables and troubleshooting for the Linux kernel toolchain. |
| [QEMU.md](QEMU.md) | The current smoke test and the plan to boot XNU in QEMU (`-M virt`). |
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
