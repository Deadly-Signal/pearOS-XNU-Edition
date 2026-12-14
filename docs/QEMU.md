# QEMU testing

QEMU is the first target because it is free, scriptable and available in CI.
Two levels are planned:

1. **Toolchain smoke test** (implemented): a freestanding arm64 payload boots on
   `qemu-system-aarch64 -M virt` and prints over the PL011 UART. It proves the
   cross-compiler, linker, QEMU and CI runner all work before XNU is involved.
   This remains a generic environment check; it is not the product target.
2. **XNU x86_64 boot test** (Phase 2): boot a real XNU `mach_kernel` through
   the in-tree [pearBoot](PEARBOOT.md) UEFI loader on
   `qemu-system-x86_64 -M q35` with OVMF, then scan the serial log for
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
- OVMF (`/usr/share/OVMF/OVMF_CODE_4M.fd`) is required: pearBoot is a UEFI
  application. `pstart`'s 32-bit entry is reached by pearBoot's own hand-off
  stub, not by firmware mode.
- Prefer an **ISO** containing an ESP with `EFI/BOOT/BOOTX64.EFI`; attach it
  with `-cdrom`.
- GRUB is no longer in the boot path; it cannot load this K64 kernel (see
  ADR-0012).

## Booting the loader

`scripts/run-pearboot-qemu.sh` builds an ESP from `build/pearboot/pearboot.efi`,
boots it with OVMF and prints the serial log:

```sh
scripts/build-pearboot.sh
scripts/run-pearboot-qemu.sh --timeout 30 --log /tmp/pearboot-serial.log
```

To make a distributable UEFI El Torito ISO (the kernel, kexts and root image
are already embedded in pearBoot), run:

```sh
scripts/build-pearos-iso.py
qemu-system-x86_64 -M q35 -m 2G \
    -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
    -cdrom build/pearos-x86_64.iso -nographic
```

The script needs `mtools` and `xorriso`. It creates a dynamically sized FAT
EFI System Partition, writes `EFI/BOOT/BOOTX64.EFI`, and includes both the ESP
El Torito entry and a visible EFI file tree in the ISO. The regular CI job
packages and inspects a UEFI ISO using its compile-only EFI loader; the local
QEMU boot has been verified with the complete embedded pearBoot image.

Use `--smp COUNT` to select the guest CPU count. For example, this checks that a
four-CPU boot reaches pearOS's launchd with the real Darwin userland staged:

```sh
scripts/run-pearboot-qemu.sh --smp 4 --timeout 90 \
    --expect 'launchd: serving the bootstrap port' --log /tmp/pearboot-smp4.log
```

Notes:

- The CPU model matters. XNU only accepts known Intel families, so `-cpu max`
  panics with `Unsupported CPU`. The script defaults to `Haswell`, which is in
  `cpuid_set_cpufamily()` and uses the `FSBFrequency` device-tree property.
- QEMU/TCG does not implement `MSR_PLATFORM_INFO`'s bus ratio, so a kernel patch
  (`patches/xnu/...-tsc-granularity`) falls back to a granularity of 1 when it
  reads zero.
- pearBoot boots with `serial=3 pear_gop_console=1 pear_ps2_keyboard=1`.
  UART input and PC keyboard input feed the same BSD console tty; XNU also
  acquires a validated linear GOP framebuffer as
  text, replays buffered kernel messages, and mirrors the console stream.
  With no usable GOP, the serial path and VirtIO-only console remain available.
  For a visible standard VGA boot, use a window instead of `-nographic`:

  ```sh
  qemu-system-x86_64 -M q35 -cpu Haswell -m 2G -smp 2 -vga std \
      -drive if=pflash,format=raw,unit=0,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
      -cdrom build/pearos-x86_64.iso -serial stdio -monitor none
  ```

  Click the QEMU window and type directly into the shell using the default
  PS/2 keyboard. The console uses a US layout and supports modifiers, terminal
  editing keys, and ordinary Ctrl shortcuts. Serial input remains available
  independently; boot with `pear_ps2_keyboard=0` to disable the PC keyboard
  transport in custom boot arguments. Early messages emitted exclusively to
  the UART may not appear on the display.

  With a staged Darwin userland image, run
  `python3 scripts/test-ps2-keyboard-qemu.py` to exercise the actual emulated
  keyboard through QMP (not through serial), verify shell output and check
  that UART input still works.
- Spacebar/Ansi escapes in the log come from OVMF's text console; the script
  strips them.

### Boot chain

```
QEMU q35 + OVMF
  └─ ISO ESP → EFI/BOOT/BOOTX64.EFI (pearBoot, kernel embedded)
       └─ pstart (32-bit) → vstart (64-bit) → PE_init_platform
            └─ IOKit → bsd_init → init / ramdisk
```

pearBoot copies each Mach-O segment to its masked physical address, builds the
v2 `boot_args` block, EFI memory map and minimal device tree, exits boot
services and jumps to `pstart` with `%eax` set to the boot args. OVMF keeps
boot-services data and ACPI NVS inside the low physical range the kernel is
linked against, so the loader reserves only its structures tail up front and
copies the segments after `ExitBootServices`. See [PEARBOOT.md](PEARBOOT.md).

### Devices

| Device | Why |
| --- | --- |
| 16550 UART (`-serial`) | Serial console |
| LAPIC / IOAPIC | Interrupts and timebase |
| AHCI + raw disk, or virtio-blk | Root disk image |
| e1000 or virtio-net | Networking |
| std VGA / ramfb | Display; framebuffer first, acceleration later |
| PS/2 keyboard/mouse | Input, before USB |

### TCG

Without `/dev/kvm`, guests run under TCG. x86_64-on-x86_64 is faster than
arm64-on-x86_64 but still not a desktop. CI boot tests should use short
timeouts and serial markers, not wall-clock performance assertions.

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
- `pearboot` — cargo test of the loader core and build of `pearboot.efi`;
- `cross-check` — assert clang emits Mach-O x86_64;
- `host-check` — run `scripts/check-host.sh`.

Later:

- `kernel` — nightly/manual x86_64 kernel build with a cached toolchain;
- `boot` — boot `pearboot.efi` under OVMF and scan the serial log.

The smoke test is intentionally independent of the kernel build so a toolchain
or kernel failure cannot hide a broken QEMU/CI environment.
