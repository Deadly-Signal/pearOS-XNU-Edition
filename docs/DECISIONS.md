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

**Date:** 2026-12-11 · **Status:** superseded by ADR-0010

Target arm64 (Mach-O) first. XNU still contains x86_64 code, but current Apple
development, the QEMU `virt` work and the available platform experts are arm64.
The host is x86_64; that only means the cross-compiler targets arm64.

**Rejected:** x86_64 first (less upstream activity, no tested virtual platform
path for this project).

**Why superseded:** the project objective is pearOS x86-64. XNU 12377 still has
a complete generic-PC x86_64 platform, and the toolchain now links x86_64
Mach-O at the correct kernel base. No arm64 platform expert is needed for the
first boot.

---

## ADR-0003 — Linux cross toolchain: clang + cctools-port ld64

**Date:** 2026-12-11 · **Status:** accepted

Build the kernel with host LLVM clang targeting `x86_64-apple-macos26.0` (or
the matching deployment target), and link with cctools-port's Apple `ld64`.
Drive XNU's own makefiles through environment variables. Use Linux MIG, cctools
`ar`/`strip`/`libtool`, host-compat shims, and disable CTF.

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

**Date:** 2026-12-11 · **Status:** superseded by ADR-0011

Bring XNU up on `qemu-system-aarch64 -M virt` before hardware. QEMU is free,
scriptable and usable in CI. The first milestone is serial console output; the
desktop milestone needs an arm64 host.

**Consequences:** a virtual platform expert and virtio drivers are required.
UniXNU `ArmVirtPlatform` is the leading candidate. TCG on this x86_64 host is
too slow for desktop use.

**Why superseded:** the project target is x86-64. `qemu-system-x86_64` can boot
XNU's native x86 platform with a standard PC firmware and GRUB, and the host is
already x86_64. The arm64 smoke payload remains only a generic toolchain test.

---

## ADR-0006 — MIT + APSL 2.0, DCO sign-off

**Date:** 2026-12-11 · **Status:** accepted

Original project code is MIT. XNU and kernel patches stay APSL 2.0. Every
commit is signed off (`git commit -s`). No Apple binaries in the repository or
releases.

**Consequences:** see [LICENSING.md](LICENSING.md). CI must check sign-offs.

---

## ADR-0007 — Reuse the pearOS BSD userland

**Date:** 2026-12-11 · **Status:** accepted

Rather than writing a desktop from scratch, port the BSD-2-Clause pearOS BSD
components (`WindowServer`, `SkyLight`, `AppKit`, `QuartzCore`, `Solarium`, `d`,
apps, daemons, and system services) to the Darwin ABI provided by XNU and an
open Darwin runtime. On XNU, Mach/BSD are native, so the FreeBSD compatibility
layer (`darwinator`) and its `machrun` launcher are not part of the runtime.
PureDarwin supplies the open-source dyld/libSystem and framework dependencies.

**Consequences:** `scripts/build-pearos-userland.sh` builds the pinned app,
daemon, service, and desktop inventories against the PureDarwin SDK/runtime,
then verifies and stages their x86_64 Mach-O closure. The supported AppKit and
CoreGraphics surfaces remain subsets; runtime API completeness is tracked
separately from build coverage.

---

## ADR-0008 — 4K pages

**Date:** 2026-12-11 · **Status:** accepted

Use 4K pages. The x86_64 kernel is compiled with `PAGE_SIZE_FIXED` and 4K
pages; this is also what the available non-Apple platform/kext work targets.
The earlier arm64 plan needed a deliberate 4K-vs-16K choice; on x86_64 there is
no 16K option.

**Consequences:** some macOS binaries/kexts assume 16K and will not run; that is
acceptable for the kernel milestone. The Darwin userspace compatibility plan
must account for 4K pages (the pearOS BSD userland is 4K-native on x86).

---

## ADR-0009 — Kernel source as a submodule, fork later

**Date:** 2026-12-11 · **Status:** accepted

Keep `xnu/` as a git submodule pinned to a tag/commit. Until the pearOS fork
exists, it points at `apple-oss-distributions/xnu`; afterwards it points at the
fork. Project changes are carried as patches during bootstrap and committed to
the fork branch once it exists.

**Consequences:** `git clone --recurse-submodules` is required. Never commit
inside the submodule on a detached HEAD without a branch/fork.

---

## ADR-0010 — x86_64 is the product architecture

**Date:** 2026-12-11 · **Status:** accepted

Build and boot pearOS on x86_64. This supersedes ADR-0002.

**Reasons:** the project objective is x86-64; XNU 12377 still carries the
generic-PC platform (`osfmk/x86_64`, `osfmk/i386`, `pexpert/i386`) with
`MACHINE_CONFIGS=NONE`; the host is x86_64; and the verified toolchain links
x86_64 Mach-O with `__TEXT` at `0xffffff8000200000`.

**Consequences:** the kernel build uses `ARCH_CONFIGS=X86_64`, not `ARM64`.
The arm64 QEMU payload stays as an independent toolchain smoke test. x86_64
boot work is tracked in [X86-64-BOOT.md](X86-64-BOOT.md). Do not claim an arm64
product target.

---

## ADR-0011 — Boot x86_64 XNU from a GRUB ISO in QEMU

**Date:** 2026-12-11 · **Status:** superseded by ADR-0012

First boot target: `qemu-system-x86_64 -M q35` with SeaBIOS and a GRUB ISO that
loads the XNU Mach-O through GRUB's `xnu` module. This supersedes ADR-0005.

**Reasons:** GRUB already loads Mach-O XNU, builds the v2 boot-args block,
device tree and EFI memory map, and enters 32-bit protected mode with `%eax` =
boot args — the `pstart` contract. No custom platform expert is needed before
the first serial byte. The artifact is an ISO, which is easy to attach with
`-cdrom`, archive and publish.

**Open risks:** GRUB writes `Revision = 0` and may not accept every modern
Mach-O/kext layout. If the load test fails, fall back to a small MIT
`pearBoot` loader (ADR text in [X86-64-BOOT.md](X86-64-BOOT.md)). GRUB is
GPLv3 and remains a separate boot component; it is not linked into the
APSL-2.0 kernel.

**Consequences:** the first Phase 2 deliverable is a bootable ISO and a serial
log, not a kernel collection. Kernel collections/kexts remain on the roadmap
once the bare kernel reaches `bsd_init`.

---

## ADR-0012 — Boot with the in-tree Rust `pearBoot` UEFI loader

**Date:** 2026-12-11 · **Status:** accepted

Boot x86_64 XNU with `src/pearboot`, an MIT-licensed Rust UEFI application,
instead of GRUB's `xnu` module. This supersedes ADR-0011.

**Reasons:** GRUB 2.12 cannot load this kernel. `grub_cmd_xnu_kernel64()`
masks the image base (`startcode &= 0x0fffffff`) for sizing and the entry
point, but `do_load()` in `grub-core/loader/machoXX.c` writes each segment to
`ctx->offset + hdr->vmaddr` with the unmasked `0xffffff8000…` address. The copy
faults inside GRUB before `pstart` runs. The BIOS path also fails because
`efiemu32.o`/`efiemu64.o` reference a plain `memset` that GRUB's core does not
export.

pearBoot has no external boot dependency, keeps the loader MIT-licensed, and
owns the exact `pstart` contract.

**Consequences:** the kernel Mach-O is embedded in the loader at build time
(`PEARBOOT_KERNEL`), so the first boot artifact is a single `BOOTX64.EFI`.
GRUB remains research evidence only and is not vendored or linked. The GRUB
`xnu` loader may be used later to compare behaviour, but never for the product
path.

---

## ADR-0013 — Boot a bare `mach_kernel` on xnu-12377 x86

**Date:** 2026-12-11 · **Status:** accepted

xnu-12377 wants a kernel collection (MH_FILESET) on x86, but the project has no
Apple `kcgen` toolchain on Linux. A bare K64 `mach_kernel` still links and runs;
two portability patches keep it bootable:

- `KCFormatDynamic` (what a bare Mach-O reports) is parsed like
  `KCFormatStatic` in `kalloc_type_view_parse()`, instead of panicking;
- when the portable compiler builtins mark every kalloc view data-only, the
  empty signature lists are skipped (their zones are assigned during parsing);
- a zero TSC bus ratio from virtualized firmware falls back to 1.

**Consequences:** the boot path is a bare kernel, not a signed collection.
These changes live on the `pearos` branch of the pearOS fork. Kernel
collections, kexts and signing remain later roadmap items.

---

## ADR-0014 — Measure the TSC and APIC bus clocks in the loader

**Date:** 2026-12-12 · **Status:** accepted

A virtual platform need not implement the CPUID leaves or MSRs `tsc_init()`
reads, and firmware `FSBFrequency` is usually a nominal constant. Guessing
gives wrong timer deadlines (and a zero bus ratio used to divide by zero).
Under OVMF/QEMU both clocks came out as 100 MHz while the TSC actually runs at
~2.5 GHz and the LAPIC timer counts nanoseconds.

pearBoot measures both clocks against the UEFI `Stall()` service while boot
services still exist, with several samples and a 2% consensus check, and
publishes `TSCFrequency`, `BusFrequency` and `InitialTSC` in `/efi/platform`.
`tsc_init()` prefers them over its detection path.

**Consequences:** timer conversions match the emulated hardware, so LAPIC
deadlines no longer drift and the timer interrupt stops landing on a schedule
unrelated to wall time. The measurement lives in the loader (boot services are
the only reliable clock source) and the kernel keeps its original fallback when
a property is absent. See [CLOCKS.md](CLOCKS.md).
