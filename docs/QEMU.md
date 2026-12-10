# QEMU testing

QEMU is the first target because it is free, scriptable and available in CI.
Two levels are planned:

1. **Toolchain smoke test** (implemented): a freestanding arm64 payload boots on
   `qemu-system-aarch64 -M virt` and prints over the PL011 UART. It proves the
   cross-compiler, linker, QEMU and CI runner all work before XNU is involved.
   This remains a generic environment check; it is not the product target.
2. **XNU x86_64 boot test** (Phase 2): boot a real XNU `mach_kernel` from a
   GRUB ISO on `qemu-system-x86_64 -M q35`, then scan the serial log for
   markers. The boot path is documented in [X86-64-BOOT.md](X86-64-BOOT.md).

## Current smoke test

Files:

```
tests/qemu/
├── meson.build       standalone meson project
├── hello.c           freestanding payload
├── linker.ld         loads at 0x40000000
└── run-smoke.sh      runs QEMU with a timeout and checks the output
```

Build and run:

```sh
meson setup build-qemu tests/qemu
meson compile -C build-qemu
meson test -C build-qemu --print-errorlogs
```

Under the hood the payload is compiled with:

```
clang -target aarch64-none-elf -ffreestanding -nostdlib -fno-stack-protector \
      -fuse-ld=lld -Wl,-T,linker.ld -Wl,--build-id=none -o hello.elf hello.c
```

and booted with:

```
qemu-system-aarch64 -M virt -cpu cortex-a53 -m 128M -nographic -monitor none \
                    -kernel hello.elf
```

The payload writes `pearOS QEMU smoke OK` to the PL011 UART at `0x09000000`.
`run-smoke.sh` uses `timeout` because a bare-metal payload has no poweroff;
success is the marker in the captured serial output.

## x86_64 XNU boot target

### Machine and firmware

```
qemu-system-x86_64 -M q35 -m 2G -smp 1 -nographic -monitor none \
                   -serial mon:stdio -cdrom pearOS-xnu.iso
```

- `-M q35` is the modern Intel chipset (PCIe, AHCI, IOAPIC).
- SeaBIOS is the default and keeps the GRUB path in 16/32-bit BIOS mode, which
  is the natural environment for XNU's `pstart` 32-bit entry.
- OVMF (`/usr/share/OVMF/OVMF_CODE_4M.fd`) is the second configuration, for
  GRUB's EFI64 loader.
- Prefer an **ISO** built with `grub-mkrescue`; attach it with `-cdrom`.

### Boot chain

```
QEMU q35 + SeaBIOS
  └─ GRUB ISO
       └─ xnu_kernel /mach_kernel (+ xnu_kext …)
            └─ pstart (32-bit) → vstart (64-bit) → PE_init_platform
                 └─ IOKit → bsd_init → init / ramdisk
```

GRUB's `xnu` module loads the Mach-O, builds the v2 boot-args block, EFI memory
map and device tree, and jumps to `pstart` with `%eax` set to the boot args.
This is the first attempt. If GRUB cannot handle the current image, the
fallback is a small MIT loader; see [X86-64-BOOT.md](X86-64-BOOT.md).

### Devices

| Device | Why |
| --- | --- |
| 16550 UART (`-serial`) | Serial console |
| LAPIC / IOAPIC | Interrupts and timebase |
| AHCI + raw disk, or virtio-blk | Root disk image |
| e1000 or virtio-net | Networking |
| std VGA / ramfb | Display; framebuffer first, acceleration later |
| PS/2 keyboard/mouse | Input, before USB |

### TCG on this host

There is no `/dev/kvm` on this host, so x86_64 guests run under TCG too. It is
same-architecture emulation, which is faster than arm64-on-x86_64 but still not
a desktop. CI boot tests should use short timeouts and serial markers, not
wall-clock performance assertions.

## Debugging

```sh
qemu-system-x86_64 \
    -M q35 -cpu max -m 2G -smp 1 \
    -nographic -monitor none -serial mon:stdio \
    -cdrom pearOS-xnu.iso \
    -d int,cpu_reset,guest_errors -D qemu.log
```

For GDB:

```sh
qemu-system-x86_64 ... -s -S
gdb -ex 'target remote :1234' -ex 'set architecture i386:x86-64'
```

Serial output is the source of truth. The test harness should:

- set a hard timeout (e.g. 120 s for a kernel boot attempt);
- capture the full serial log to a file;
- fail on `panic`, `double fault`, `watchdog` or timeout without the expected
  marker;
- print the last N lines on failure.

## CI integration

Current CI jobs:

- `userspace` — meson build/test on `ubuntu-latest`;
- `qemu-smoke` — build the arm64 payload, boot it, check the marker;
- `cross-check` — assert clang emits Mach-O x86_64;
- `host-check` — run `scripts/check-host.sh`.

Later:

- `kernel` — nightly/manual x86_64 kernel build with a cached toolchain;
- `boot` — build the GRUB ISO, boot it under QEMU and scan the serial log.

The smoke test is intentionally independent of the kernel build so a toolchain
or kernel failure cannot hide a broken QEMU/CI environment.
