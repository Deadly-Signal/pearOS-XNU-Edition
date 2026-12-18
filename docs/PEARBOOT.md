# pearBoot — minimal UEFI loader

`src/pearboot` is the project's MIT-licensed UEFI boot loader for the x86_64
XNU kernel. It replaces the GRUB `xnu` path, which cannot load a K64 image:
`grub_cmd_xnu_kernel64()` masks the image base with `0x0fffffff` when sizing and
computing the entry point, but `do_load()` writes each segment to
`ctx->offset + hdr->vmaddr` with the **unmasked** `0xffffff8000…` address. The
copy lands in unmapped memory and faults inside the loader before `pstart`.

> **Status:** the loader boots the real kernel into BSD init and mounts the
> ext2 RAM disk as root. `pstart` runs in 32-bit protected mode, `vstart` parses
> `boot_args`, ACPI is found through the pinned EFI tables, the kernel reaches
> the zone allocator and the kext subsystem, Apple's IOStorageFamily and
> PureDarwin's ext4 kext load as booter kexts, and `md0` mounts. Boot then
> stops in `load_init_program` because the image carries no `/sbin/launchd`.
> See [BUILD-LOG.md](BUILD-LOG.md) for the current serial log.

## What it does

1. Embeds the `mach_kernel` Mach-O at build time (`build.rs` copies
   `PEARBOOT_KERNEL` into `OUT_DIR`), so the loader needs no filesystem or
   firmware protocols at run time. Only the `efi` binary embeds an image, so
   host builds of the core library (`cargo test`) need no kernel;
   `PEARBOOT_ALLOW_MISSING_KERNEL=1` relaxes the requirement for the UEFI build
   too and produces a compile-only, non-bootable loader for CI.
2. Parses `LC_SEGMENT_64` and `LC_UNIXTHREAD` (`src/macho.rs`), validating every
   offset against the file slice.
3. Plans the physical run (`src/plan.rs`): each `vmaddr` is masked with
   `0x0fffffff`, matching the boot page tables `pstart` builds. For the current
   kernel that is `__HIB` at `0x00100000` (`pstart` at `0x00101000`) and
   `__TEXT` at `0x00200000`; the end of the segment run follows the kernel size,
   so only the fixed addresses are asserted in tests.
4. Reserves the structures after the segments, copies the segments and
   zero-fills BSS. OVMF keeps boot-services data and ACPI NVS inside the low
   physical range the kernel is linked against, so `AllocateAddress` cannot
   take the whole run; in that case pearBoot reserves only the structures tail
   and copies the segments after `ExitBootServices`.
5. Builds the 4096-byte `boot_args` v2 block (`src/bootargs.rs`) with
   `Revision = 0`, `Version = 2`, `efiMode = 64`, the command line, the EFI
   memory map, `kaddr`/`ksize`, the device tree, FSB frequency and physical
   memory size. Field offsets are asserted at compile time.
6. Builds the minimal flattened device tree (`src/devtree.rs`): `/model`,
   `/compatible`, `/chosen/random-seed`, `/efi/platform/FSBFrequency`,
   `/efi/platform/BusFrequency` and `/efi/platform/TSCFrequency`,
   `/efi/platform/InitialTSC`, `/efi/configuration-table/<GUID>` with
   `alias = ACPI_20`, and `/efi/runtime-services/table`. String values include
   their NUL terminator: XNU compares node names with `strcmp`.
   The firmware SMBIOS Type 1 UUID is published as `/efi/platform/system-id`.
   If firmware omits it, pearBoot creates a version-4 UUID with EFI RNG (using
   firmware timing only when RNG is unavailable) and persists it in a
   pearOS-owned NVRAM variable when writes are supported. This keeps
   `IOPlatformUUID` and by-host preferences stable across boots; read-only
   firmware still gets a per-boot UUID.
   `/chosen/memory-map` carries the booter payloads: one `Driver-<bundle id>`
   entry per kext (`IOStorageFamily`, the stub, `ext4`) plus `RAMDisk` when a
   root image is embedded, and `rd=md0` is appended to the command line (see
   [KEXT-SUPPORT.md](KEXT-SUPPORT.md) layer 3b).
   The measured clocks are what XNU turns into every timer conversion: virtual
   firmware reports a nominal 100 MHz FSB even though the TSC runs at about
   2.5 GHz and QEMU's LAPIC timer counts nanoseconds. Only properties whose
   measurement succeeded are written, so XNU keeps its own fallback otherwise.
7. Copies the EFI system table, runtime services and configuration table into
   one pinned low page, points `RuntimeServices` at a kernel physmap VA and
   recomputes the system-table CRC32. OVMF keeps the originals above 1 GiB in
   runtime-services pages that XNU cannot reach through its physmap.
8. Packs every runtime descriptor into a contiguous **kernel VA** window just
   above pearBoot's run and extends `ksize` so the window stays below
   `physfree`, where XNU keeps bootstrap page tables and can `pmap_map_bd`
   the runtime pages. It exits boot services, calls `SetVirtualAddressMap`,
   then copies the converted runtime table back into the pinned page.
9. Leaves long mode into 32-bit protected mode with a flat GDT, clears
   `CR0.PG`, `EFER.LME` and `CR4.PAE`, sets `%eax` = `boot_args`, `%esp`, and
   jumps to `pstart` (`src/arch.rs`).

## Layout

```
src/pearboot/
├── Cargo.toml            cargo project (bin + lib)
├── build.rs              embeds the kernel Mach-O
├── src/
│   ├── lib.rs            pure core (no_std, host-testable)
│   ├── macho.rs          Mach-O 64 parser
│   ├── plan.rs           masked physical-run planner
│   ├── bootargs.rs       boot_args v2 writer (offset asserted)
│   ├── clock.rs          clock measurement math and sample consensus
│   ├── devtree.rs        XNU flattened device-tree writer
│   ├── arch.rs           long-mode -> 32-bit protected-mode hand-off
│   └── main.rs           UEFI application
└── tests/
    ├── core.rs           synthetic-image unit tests
    └── real_kernel.rs    plan check against the built kernel
```

## Build and test

```sh
scripts/build-xnu.sh             # produces the Mach-O to embed
scripts/build-kexts.sh           # build/kexts/{IOStorageFamily,ext4,PearBootStub}.kext
scripts/build-rootfs.sh          # build/kexts/ramdisk.ext4
scripts/test-pearboot.sh         # host tests of the pure core
scripts/build-pearboot.sh        # build/pearboot/pearboot.efi
scripts/build-pearos-iso.py      # build/pearos-x86_64.iso (UEFI El Torito)
```

`scripts/build-pearboot.sh` writes `build/pearboot/pearboot.efi` (the kernel and
the kexts are embedded). It requires nightly Rust for the ACPI interpreter
(`rustup toolchain install nightly --profile minimal`, then
`rustup target add --toolchain nightly x86_64-unknown-uefi`). The pure core
still builds on stable with its default features; enable `aml` with nightly
for the interpreter tests. The UEFI application uses the `efi` feature.

`scripts/build-pearos-iso.py` wraps that EFI application in a dynamically sized
FAT ESP and a UEFI El Torito ISO. It requires `mtools` and `xorriso`; the ISO
can be attached directly with QEMU's `-cdrom`.

Environment:

| Variable | Meaning |
| --- | --- |
| `PEARBOOT_KERNEL` | kernel Mach-O to embed |
| `PEARBOOT_KEXT_DIR` | directory holding the core `.kext` bundles to embed |
| `PEARBOOT_EXTRA_KEXTS` | `:`-separated extra `.kext` bundles or directories to embed after the core kexts |
| `PEARBOOT_EXTRA_KEXT_DIR` | one extra directory to scan for `.kext` bundles |
| `PEARBOOT_ROOTFS` | RAM-disk image to embed (default `build/kexts/ramdisk.ext4`) |
| `CARGO_TARGET_DIR` | cargo build directory |
| `PEARBOOT_FEATURES` | `efi` by default; `force-aml` bypasses UEFI PCI windows; `intx-routes` retains UEFI windows and opts into validated AML interrupt routing; `pci-irq-test` embeds the optional EDU test kext; `fixed-sci` enables fixed power-button SCI delivery |

## OpenCore-style kexts and boot arguments

At run time pearBoot reads an optional OpenCore-style XML `config.plist` from
`/EFI/pearboot/config.plist` or `/EFI/OC/config.plist` on the ESP:

- `Kernel/Add` entries (`BundlePath`, `PlistPath`, `ExecutablePath`, `Arch`,
  `Enabled`) load kext bundles from `/EFI/OC/Kexts` (falling back to
  `/EFI/pearboot/Kexts`). `Arch` accepts `x86_64` or `Any`; other values are
  skipped. If no `Kernel/Add` array is present, pearBoot scans both
  `/EFI/OC/Kexts` and `/EFI/pearboot/Kexts` for `*.kext` bundles.
- Every ESP kext's `Info.plist` is parsed and validated with the same core
  rules as the embedded kexts. Universal Mach-O executables are narrowed to
  their x86_64 slice, and duplicate bundle identifiers are skipped. Embedded
  pearOS system kexts (`IOStorageFamily`, `ext4`, PCI/VirtIO/VGA/RAMFB and the
  stub) remain the base set; ESP bundles add drivers such as Lilu,
  WhateverGreen, AppleALC, AMFIPass, BlueToolFixup, DebugEnhancer and
  ECEnabler. All kexts are ordered by `OSBundleLibraries` dependencies before
  being placed; dependency problems are logged but do not reject a load.
- `NVRAM/Add/<7C436110-AB2A-4BBB-A880-FE41995C9F82>/boot-args` overrides the
  boot arguments and `NVRAM/Delete/<same GUID>` containing `boot-args` clears
  them. Without a config value, pearBoot reads the Apple `boot-args` NVRAM
  variable. The selected user arguments are composed over compile-time
  feature defaults (`-v keepsyms=1 serial=3 startup_debug=1
  pear_gop_console=1 pear_ps2_keyboard=1`, plus the enabled test feature and
  `pear_root_ext4=1 rd=md0` when a RAM disk is embedded): a user key replaces
  the default token with the same key, and duplicates are removed. The source
  and final command line are logged.
- Memory-map `Driver-*` property names are kept within the 31-byte device-tree
  limit using deterministic hashed names when a bundle identifier is too long.

## Next steps (boot pass)

- Copy `pearboot.efi` to `/EFI/BOOT/BOOTX64.EFI` on an ESP and boot
  `qemu-system-x86_64 -M q35 -m 2G -bios OVMF_CODE_4M.fd` with a serial log.
- Verify the hand-off stub; the first likely stops are `pstart` entry, boot
  page tables, and `vstart`'s `pal_serial_init()`.
- Add `AppleI386GenericPlatform`, `IOACPIFamily` and `AppleAPIC` only after the
  bare kernel prints.

## GRUB artifact

The earlier GRUB-based experiments are documented in
[X86-64-BOOT.md](X86-64-BOOT.md). GRUB is not linked into XNU and is no longer
in the boot path.
