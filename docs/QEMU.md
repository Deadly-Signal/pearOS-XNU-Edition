# QEMU testing

QEMU is the first target because it is free, scriptable and available in CI.
Two levels are planned:

1. **Toolchain smoke test** (implemented): a freestanding arm64 payload boots on
   `qemu-system-aarch64 -M virt` and prints over the PL011 UART. It proves the
   cross-compiler, linker, QEMU and CI runner all work before XNU is involved.
2. **XNU boot test** (Phase 2): boot a real kernel collection with a virtual
   platform expert and a UEFI payload, then scan the serial log for markers.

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

Why this is useful even though it is not XNU:

- it validates `clang -target aarch64-none-elf` and `ld.lld` on the host;
- it validates QEMU and the CI runner's ability to run arm64 guests;
- it gives the boot test a place to grow without waiting for the kernel.

## Plan for booting XNU

### Platform

QEMU `virt` is not a Mac. XNU needs a **platform expert** that understands:

- the device tree passed by QEMU;
- the arm64 generic timer and GIC;
- PSCI CPU startup;
- the QEMU memory map;
- virtio devices (block, network, input, GPU).

Candidates:

- [UniXNU `ArmVirtPlatform`](https://github.com/UniXNU/ArmVirtPlatform) — a
  platform expert explicitly for QEMU `virt`, used by UniXNU's offline kernel
  and GPU instruments;
- the macOS-DroidVM / `xnulinux` platform code and virtio kexts;
- a minimal custom platform expert written for this project.

The first two are the pragmatic choices; the third is a fallback if both carry
too much device-specific baggage.

### Boot chain

```
QEMU virt
  └─ UEFI (edk2 QEMU_EFI.fd) or direct -kernel
       └─ DarwinBoot / UEFI payload
            └─ kernel collection (kernel + kexts, prelinked)
                 └─ launchd / pearOS init
                      └─ WindowServer / shell
```

Modern XNU boots a **kernel collection**, not a bare `mach_kernel`. Linking one
is part of Phase 2. The `xnulinux` project's `scripts/kclink` and
`scripts/apple-kc/link.sh` are useful references, as is UniXNU's prelink
tooling.

### QEMU device choices

| Device | Why |
| --- | --- |
| PL011 UART | Serial console; already used by the smoke test |
| GICv2/v3 + generic timer | Interrupts and timebase |
| virtio-blk | Root disk image |
| virtio-net | Networking |
| virtio-keyboard / virtio-tablet | Input (with the right kexts) |
| virtio-gpu / ramfb | Display; framebuffer first, acceleration later |

### Page size

QEMU `virt` supports 4K and 16K guest pages. macOS uses 16K; iOS and the
`xnulinux` stack use 4K. For the first boot, **4K is the lower-risk choice**
because the available platform/kext code targets it. The decision is recorded
in [DECISIONS.md](DECISIONS.md) and can be revisited for a macOS-like
configuration.

### TCG on this host

This host is x86_64, so arm64 guests run under TCG (no KVM). That is adequate
for boot-to-console tests but not for a desktop. The desktop milestone needs:

- an arm64 Linux host with KVM, or
- Apple Silicon with KVM (e.g. `krunkit`), or
- bare-metal arm64 hardware.

CI boot tests should use short timeouts and serial markers, not wall-clock
performance assertions.

## Debugging

Useful QEMU flags once XNU runs:

```sh
qemu-system-aarch64 \
    -M virt -cpu cortex-a72 -m 4G -smp 4 \
    -nographic -monitor none \
    -serial mon:stdio \
    -kernel kernel.elf \
    -d int,cpu_reset,guest_errors -D qemu.log
```

For GDB:

```sh
qemu-system-aarch64 ... -s -S
gdb-multiarch -ex 'target remote :1234' ...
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
- `qemu-smoke` — build the payload, boot it, check the marker;
- `cross-check` — assert clang emits Mach-O arm64.

Later:

- `kernel` — nightly/manual kernel build with a cached toolchain;
- `boot` — boot the kernel collection under QEMU and scan the serial log.

The smoke test is intentionally independent of the kernel build so a toolchain
or kernel failure cannot hide a broken QEMU/CI environment.
