# Booting XNU on QEMU x86_64

This document records the x86_64 boot path research for pearOS XNU Edition. It
replaces the earlier arm64-first assumption: the project target is x86-64, and
XNU's native Intel platform code is a better fit than a custom arm64 platform
expert.

> **Status:** the kernel builds and the MIT `pearBoot` UEFI loader builds with
> the kernel embedded. No x86_64 kernel has been booted yet; the loader's
> 32-bit hand-off is unverified. See [PEARBOOT.md](PEARBOOT.md).

## Why x86_64

- The project objective is pearOS **x86-64** on XNU.
- `xnu-12377.121.6` still contains the complete x86_64 kernel
  (`osfmk/x86_64/`, `osfmk/i386/`, `pexpert/i386/`) and
  `SUPPORTED_X86_64_MACHINE_CONFIGS = NONE` in `makedefs/MakeInc.def`, so a
  generic PC build needs no board-specific machine config.
- XNU's x86 platform is the PC platform: ACPI, APIC, PCI, serial, EFI. That is
  the hardware QEMU emulates.
- The development host is x86_64, so TCG is same-architecture and the
  toolchain can be validated without an arm64 detour.
- The reference project [`mikorist/xnulinux-x86_64`](https://github.com/mikorist/xnulinux-x86_64)
  demonstrates x86_64 XNU build and QEMU experiments on this generation of
  sources. It is research evidence, not a reusable product.

## What the loader must provide

### Link addresses

From `makedefs/MakeInc.def`:

| Segment | Address |
| --- | --- |
| `__HIB` | `0xffffff8000100000` |
| `__TEXT` (`-image_base`) | `0xffffff8000200000` |
| `__TEXT` page size | `0x200000` (2 MiB) |

`KERNEL_MIN_ADDRESS` is `0xffffff8000000000`; the static base adds
`KERNEL_BASE_OFFSET` (`0x100000`) and `__TEXT` another `0x100000`. The
`__TEXT` address is the classic non-slid Intel kernel base.

### Entry state

`osfmk/x86_64/start.s` defines `pstart`:

- entry is **32-bit protected mode**, flat segments, paging off;
- `%eax` points to the `kernbootstruct` (`boot_args` block);
- the code rebases `BootPML4`, switches to long mode and calls `vstart` with
  the boot args pointer in `%edi`.

A loader therefore cannot simply jump to a 64-bit Mach-O entry. It must load
the image at the physical addresses the kernel expects, enter 32-bit protected
mode, put the boot-args physical pointer in `%eax`, and jump to `pstart`.

### `boot_args`

`pexpert/pexpert/i386/boot.h` defines the 4096-byte `boot_args` structure
(version 2). The loader fills at least:

- `Revision` / `Version` / `efiMode`;
- `CommandLine`;
- `MemoryMap`, `MemoryMapSize`, `MemoryMapDescriptorSize`,
  `MemoryMapDescriptorVersion` (EFI memory map);
- `deviceTreeP` / `deviceTreeLength` (platform properties; x86 uses an
  `efi`-rooted tree with ACPI/configuration tables);
- `kaddr` / `ksize` (physical kernel range, used to find `physfree`);
- EFI runtime page range and `efiSystemTable`;
- `PhysicalMemorySize`, `FSBFrequency`;
- PCI config-space base and bus range;
- optional video information.

`vstart()` reads `Revision`, `Version`, `CommandLine`, `MemoryMap`, `kaddr`,
`ksize` and `PhysicalMemorySize`. The kernel-collection slide path only runs
when `Version >= 2 && Revision >= 1 && KC_hdrs_vaddr != 0`; a non-slid
`mach_kernel` boot can use `Revision = 0`.

## Boot chain candidates

### A. GRUB's `xnu` loader — evaluated and rejected

> **Outcome (ADR-0012):** GRUB cannot load this kernel. Its K64 path masks
> `startcode`/`endcode` for sizing but `do_load()` writes each segment to the
> unmasked `0xffffff8000…` address and faults inside GRUB. The BIOS/efiemu path
> additionally fails on an undefined `memset`. The product loader is
> [pearBoot](PEARBOOT.md); this section is retained as research evidence.

GRUB 2.12 ships an XNU loader (`grub-core/loader/i386/xnu.c`):

```
/usr/lib/grub/i386-pc/xnu.mod
/usr/lib/grub/x86_64-efi/xnu.mod
```

It provides `xnu_kernel`, `xnu_kext`, `xnu_kextdir`, `xnu_mkext`,
`xnu_ramdisk`, `xnu_devprop_load` and `xnu_resume`. The source is
`grub-core/loader/i386/xnu.c`; the boot-params definitions are in
`include/grub/i386/xnu.h`.

What GRUB already does:

- loads a 32/64-bit Mach-O XNU kernel and relocates it;
- allocates boot structures and a boot-args block;
- reads the EFI memory map and runtime-services ranges;
- builds a device tree with `model = "ACPI"`, `compatible = "ACPI"`, EFI
  firmware data, ACPI configuration tables and `FSBFrequency`;
- fills video information and a random seed;
- jumps through a 32-bit relocator with `%eax` = boot params, which is exactly
  `pstart`'s entry convention.

The GRUB v2 boot-params layout was inspected against the current XNU
`boot_args`:

| Field | GRUB v2 offset | XNU `boot_args` offset |
| --- | --- | --- |
| revision/version | 0 (as `verminor`/`vermajor`) | 0 (`Revision`/`Version`) |
| EFI mode/uintn bits | 4 | 4 |
| command line | 8 | 8 |
| EFI memory map | 1032 | 1032 |
| video V1 | 1048 | 1048 |
| device tree | 1072 | 1072 |
| kernel range | 1080 | 1080 |
| EFI runtime pages | 1088 | 1088 |
| EFI system table | 1104 | 1104 |
| physical memory | 1144 | 1144 |
| FSB frequency | 1152 | 1152 |
| total size | 4096 | 4096 |

The layouts align, but GRUB writes `Revision = 0`. This is acceptable for a
non-slid kernel; it is **not yet proven** with a `12377` Mach-O. Unknowns:

- whether the current Mach-O load commands and segment layout are accepted by
  GRUB's loader;
- whether `kaddr`/`ksize` (`heap_start`/`heap_size` in GRUB) produce a correct
  `physfree`;
- whether a kernel-collection-only build is produced, or a bare `mach_kernel`
  is still available;
- kext loading (`xnu_kext` expects the old mkext/kext layout).

GRUB is GPLv3. It stays a **separate boot component** in the boot image; it is
not linked into XNU, whose APSL 2.0 license is unaffected. The boot ISO must
carry the GPL source offer.

### B. A project loader (`pearBoot`) — implemented

> **Outcome:** implemented in `src/pearboot`; see [PEARBOOT.md](PEARBOOT.md).
> The design notes below describe the contract it implements.

If GRUB's loader cannot handle the modern image, write an MIT-licensed loader:

- UEFI application (or a BIOS 32-bit stage) that reads the Mach-O segments;
- builds the 4096-byte `boot_args` block and the EFI memory map;
- builds the minimal `efi` device tree (ACPI tables, FSB, random seed);
- drops to 32-bit protected mode and jumps to `pstart` with `%eax` set.

This is more work but gives full control and avoids depending on GPLv3 code in
the boot path. It can reuse the offsets and structures documented above.

### C. Rejected: Apple `boot.efi` / OpenCore

Apple's `boot.efi` is proprietary. OpenCore targets macOS installations and
kernel collections, not a from-source XNU bring-up. Neither is a licensed,
reproducible path for this project.

## Firmware and QEMU

First target:

```sh
qemu-system-x86_64 \
    -M q35 -m 2G -smp 1 \
    -nographic -monitor none -serial mon:stdio \
    -cdrom pearOS-xnu.iso
```

- SeaBIOS (the default) keeps the loader in the 16/32-bit BIOS path, which is
  the natural way to enter `pstart` in protected mode.
- OVMF/EFI64 is the second configuration; GRUB's EFI loader is available, but
  the 32-bit relocator path still has to be validated.
- Without `/dev/kvm`, QEMU runs under TCG. Boot tests must use serial markers
  and generous timeouts, not wall-clock performance.
- Use `scripts/build-pearos-iso.py` to package the project's UEFI loader as a
  UEFI El Torito ISO; it is easy to attach with `-cdrom` and publish for manual
  testing. GRUB is not part of this loader path.

## Platform kexts and the first boot

XNU's kernel is not a complete Mac OS. IOKit needs a platform expert and a
root nub. Candidate open-source kexts:

| Component | Repository | Notes |
| --- | --- | --- |
| `AppleI386GenericPlatform` | `apple-oss-distributions/AppleI386GenericPlatform` | Generic Intel platform expert. |
| `IOACPIFamily` | `apple-oss-distributions/IOACPIFamily` | ACPI family. |
| `AppleAPIC` | `apple-oss-distributions/AppleAPIC` | Local APIC driver. |
| `AppleACPIPlatform` | not published in `apple-oss-distributions` | Missing from the public GitHub set; a minimal replacement or the historical tarball is needed. |

The x86_64 research project reports that IOKit reached platform matching only
after adding a **restricted Legacy platform candidate** and initializing the
PRNG. That suggests the first pearOS boot may need a small in-tree platform
nub rather than a full Apple kext set. Keep that as a Phase 2 decision.

A first boot does not need a desktop. The milestone is serial output from XNU,
then `bsd_init`, then a minimal `init`/ramdisk. HFS+ is the simplest root
filesystem to try; APFS can come later.

## Milestones

1. Build a `DEVELOPMENT` `X86_64` kernel and inspect the Mach-O:
   `file`, `otool -l`, `__TEXT` at `0xffffff8000200000`.
2. Build a GRUB ISO with `xnu_kernel /mach_kernel` and verify GRUB loads it
   (load-only, no execution).
3. Boot and capture the first serial output. Likely early stops: page tables,
   TSC calibration, ACPI RSDP, CPU discovery, IOKit platform match.
4. Add GDB (`-s -S`) and QEMU exception logs; keep the serial log as evidence.
5. Add the minimal platform nub/kexts and a ramdisk/root image; reach a first
   userspace process.

## Sources

- XNU `makedefs/MakeInc.def` — x86_64 link addresses and flags.
- XNU `osfmk/x86_64/start.s` — `pstart` entry state.
- XNU `pexpert/pexpert/i386/boot.h` — `boot_args` v2.
- XNU `osfmk/i386/i386_init.c` — `vstart()` boot-args consumption.
- GRUB `grub-core/loader/i386/xnu.c`, `include/grub/i386/xnu.h`,
  `include/grub/xnu.h`.
- [`mikorist/xnulinux-x86_64`](https://github.com/mikorist/xnulinux-x86_64):
  `docs/build.md`, `docs/subsystems/boot-sequence.md`,
  `docs/subsystems/iokit.md`.
- [`apple-oss-distributions`](https://github.com/apple-oss-distributions):
  `AppleI386GenericPlatform`, `IOACPIFamily`, `AppleAPIC`.
- [UniXNU](https://github.com/UniXNU) and
  [macOS-DroidVM](https://github.com/Droid-VM/macOS-DroidVM): arm64 reference
  for platform-expert and prelink work, retained for comparison only.
