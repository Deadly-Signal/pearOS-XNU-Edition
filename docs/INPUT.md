# Keyboard, pointer and HID events

pearOS has one normalized kernel event stream for PC input sources:

- The ACPI-FADT-gated i8042 driver initializes the keyboard and auxiliary
  mouse ports. IRQ1 and IRQ12 drain bounded byte rings; the console poll thread
  decodes keyboard input and PS/2 mouse packets. If IRQ setup is unavailable,
  keyboard input retains its bounded polling fallback.
- The VirtIO input PCI driver (`1af4:1052`) configures the event virtqueue with
  DMA-backed writable buffers. It translates Linux input keycodes to USB HID
  keyboard usages and forwards relative/absolute axes and buttons. Input is
  polled when the PCI provider cannot supply an interrupt.
- Both paths publish `PearHIDEvent` records through
  `xnu/EXTERNAL_HEADERS/pearos/pear_hid.h`. The platform expert keeps a bounded
  sequence-numbered event history. While WindowServer owns the desktop HID
  connection, keys go to the GUI and the UART remains independent. Closing
  that connection restores console keyboard input. Event consumers can open the platform expert's
  `PearHIDUserClient` and invoke external-method selector 0: one scalar input
  is the last consumed sequence, and the fixed-size output is a
  `PearHIDEventBatch`. Overflow is reported in the batch flags; consumers
  resume from `nextSequence`.
  Userspace includes the matching wire-ABI mirror at
  `src/include/pearos/pear_hid.h`, allowing host Meson builds without the XNU
  submodule. Keep its constants and layouts synchronized with the kernel
  header.

Keyboard event values are 1 (down), 0 (up) and 2 (repeat). Pointer events use
relative or absolute axes and button-page usages. Timestamps are
`mach_absolute_time()` ticks. The history is intentionally bounded; a consumer
must drain it regularly and handle the overflow flag.

## Build and QEMU checks

Build the kernel first so the exported HID header and kernel symbols are
current, then build the PCI and VirtIO kexts and embed them in pearBoot:

```sh
XNU_SKIP_PATCHES=1 ./scripts/build-xnu.sh --jobs 2
./scripts/build-kexts.sh --force --only PearPCIScan
./scripts/build-kexts.sh --force --only PearVirtIO
PEARBOOT_BUILD_KEXTS=0 ./scripts/build-pearboot.sh
```

With OVMF and the staged Darwin shell available:

```sh
python3 scripts/test-ps2-keyboard-qemu.py --require-irq --timeout 240
python3 scripts/test-ps2-keyboard-qemu.py --virtio-input --timeout 240
```

The first test exercises PS/2 editing, serial coexistence, and QMP mouse
packets. The second disables i8042, attaches QEMU VirtIO keyboard, mouse and
tablet devices, then verifies shell input, relative mouse events and absolute
tablet events. `pear_ps2_mouse=0`
disables the auxiliary port; `pear_ps2_poll=1` forces the keyboard polling
fallback.
