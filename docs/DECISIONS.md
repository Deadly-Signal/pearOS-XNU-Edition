# Architecture decision records

Short, dated decisions. Statuses: **accepted**, **proposed**, **rejected**,
**superseded**.

---

## ADR-0001 — Pin XNU `xnu-12377.121.6`

**Date:** 2026-12-11 · **Status:** accepted

Use the latest release in the `xnu-12377` line (macOS 26 / Tahoe generation),
currently `xnu-12377.121.6` (`ac9718f`). The project brief requires the
`xnu-12377` line and a fork carrying our modifications.

**Consequences:** the kernel source is a git submodule at that tag. Kernel
modifications go to a fork branch or `patches/xnu/`, never to a detached
upstream submodule. Rebase the fork when a newer `12377.x` appears.

---

## ADR-0002 — arm64 first

**Date:** 2026-12-11 · **Status:** accepted

Target arm64 (Mach-O) first. XNU still contains x86_64 code, but current Apple
development, the QEMU `virt` work and the available platform experts are arm64.
The host is x86_64; that only means the cross-compiler targets arm64.

**Rejected:** x86_64 first (less upstream activity, no tested virtual platform
path for this project).

---

## ADR-0003 — Linux cross toolchain: clang + cctools-port ld64

**Date:** 2026-12-11 · **Status:** accepted

Build the kernel with host LLVM clang targeting `arm64-apple-*`, and link with
cctools-port's Apple `ld64`. Drive XNU's own makefiles through environment
variables. Use Linux MIG, cctools `ar`/`strip`/`libtool`, host-compat shims, and
disable CTF.

**Rejected:** `ld64.lld` — it lacks `-image_base`, `-segaddr`,
`-segment_order`, `-alias_list`, `-version_load_command`, `-new_linker` and
`-ios_version_min`, and produces a kernel at the wrong base address.

**Rejected:** GNU `ld` — cannot produce a Mach-O kernel.

**Consequences:** the toolchain is a bootstrap step and must be cached in CI.
See [KERNEL-BUILD-LINUX.md](KERNEL-BUILD-LINUX.md).

---

## ADR-0004 — Meson for this project's build

**Date:** 2026-12-11 · **Status:** accepted

Use Meson + Ninja for `src/` (userspace) and for the QEMU smoke test. XNU keeps
its own makefiles; wrapping them in Meson would add friction without benefit.

**Consequences:** `meson setup build && meson compile -C build` is the
userspace entry point. The kernel gets a dedicated script in Phase 1.

---

## ADR-0005 — QEMU `virt` is the first boot target

**Date:** 2026-12-11 · **Status:** accepted

Bring XNU up on `qemu-system-aarch64 -M virt` before hardware. QEMU is free,
scriptable and usable in CI. The first milestone is serial console output; the
desktop milestone needs an arm64 host.

**Consequences:** a virtual platform expert and virtio drivers are required.
UniXNU `ArmVirtPlatform` is the leading candidate. TCG on this x86_64 host is
too slow for desktop use.

---

## ADR-0006 — MIT + APSL 2.0, DCO sign-off

**Date:** 2026-12-11 · **Status:** accepted

Original project code is MIT. XNU and kernel patches stay APSL 2.0. Every
commit is signed off (`git commit -s`). No Apple binaries in the repository or
releases.

**Consequences:** see [LICENSING.md](LICENSING.md). CI must check sign-offs.

---

## ADR-0007 — Reuse the pearOS BSD userland

**Date:** 2026-12-11 · **Status:** proposed

Rather than writing a desktop from scratch, port the BSD-2-Clause pearOS BSD
components (`WindowServer`, `SkyLight`, `AppKit`, `QuartzCore`, `Solarium`, `d`,
apps) to the Darwin ABI provided by XNU and an open Darwin runtime. On XNU,
Mach/BSD are native, so the FreeBSD compatibility layer (`darwinator`) is not
needed, but framework and `libSystem` dependencies must be satisfied.

**Open questions:** which components are ABI-compatible without `darwinator`;
how much of `libSystem`/Foundation must exist first; whether to start with a
minimal compositor instead.

---

## ADR-0008 — 4K pages for the first QEMU boot

**Date:** 2026-12-11 · **Status:** proposed

Use a 4K-page XNU configuration for the first QEMU boot. The available
non-Apple platform/kext work (`xnulinux`, macOS-DroidVM) targets 4K. macOS-style
16K pages can be revisited after the boot path works.

**Consequences:** some macOS binaries/kexts assume 16K and will not run; that is
acceptable for the kernel milestone. The final pearOS configuration may need
16K for macOS compatibility.

---

## ADR-0009 — Kernel source as a submodule, fork later

**Date:** 2026-12-11 · **Status:** accepted

Keep `xnu/` as a git submodule pinned to a tag/commit. Until the pearOS fork
exists, it points at `apple-oss-distributions/xnu`; afterwards it points at the
fork. Project changes are carried as patches during bootstrap and committed to
the fork branch once it exists.

**Consequences:** `git clone --recurse-submodules` is required. Never commit
inside the submodule on a detached HEAD without a branch/fork.
