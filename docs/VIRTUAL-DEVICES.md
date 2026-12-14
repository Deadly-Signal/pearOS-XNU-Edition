# Virtual device driver plan

## Recommendation

Bring devices up in layers, using the x86_64 QEMU `q35` machine as the first
supported platform. Keep the device protocols and queue code independent from
the XNU-facing adapters. For first-generation kernel drivers, use C++ kexts:
the current XNU IOKit/KXLD build path is C/C++ and has no Rust driver ABI or
IOKit bindings. Keep unsafe DMA/MMIO access small, reviewed and behind typed
helpers rather than trying to put the whole driver in Rust.

The PCI resource provider and modern VirtIO split-ring transport are shared
by the block, network and 2D GPU drivers. They use MSI-X on q35.

## Order of implementation

1. **Framebuffer handoff first (RAMFB/GOP).** pearBoot now snapshots and
   validates UEFI GOP base, dimensions, format, stride and size, places the
   legacy-compatible fields in `Boot_VideoV1`, and publishes the full values at
   `/chosen/pearOS,framebuffer`. The QEMU smoke test confirms the active GOP
   range is outside usable RAM. Before supporting other firmware, ensure its
   framebuffer is reserved in the EFI memory map if the firmware reports it as
   ordinary RAM. This gives early display without guest writes to QEMU's
   `fw_cfg`. QEMU RAMFB is configured by firmware through `fw_cfg`; it is a
   simple boot framebuffer, not a mode-setting GPU. Add a graphical smoke test
   that paints a known pattern before changing modes.
2. **Establish PCI infrastructure.** pearBoot now validates ACPI RSDP/XSDT and
   MCFG checksums/ranges, passes MCFG allocations in `/chosen`, and the scanner
   maps segment-zero ECAM through IOKit (falling back to config mechanism 1).
   It follows validated bridge bus numbers and logs assigned BAR bases without
   writes. QEMU requires standard VGA (`1234:1111`), modern VirtIO network
   (`1af4:1041`) behind a PCIe root port, bridge traversal, and 64-bit BAR
   decoding. pearBoot also snapshots UEFI PCI root-bridge `Configuration()`
    lists (the active ACPI resource-template view), validates QWord address
    windows and preserves PCI bus addresses separately from host translations.
    XNU receives these in `/chosen/pearOS,pci-root-resources`; the scanner
    validates the BAR base addresses against those windows, and publishes
    identified PCI functions as IOKit `PearPCIDevice` nubs. This is discovery
     only. As the exclusive early config-space owner, it disables inherited
     bus mastering, probes only firmware-assigned BARs with decode disabled,
     restores BAR/decode state without returning DMA ownership, checks each full
     range against root windows and other claims, and publishes validated MMIO
     ranges as `IODeviceMemory`. Child drivers can use provider-mediated config
     reads/command updates and map BARs through IOKit. The nub exposes INTx
     pin/line metadata and MSI capability offsets. It publishes MSI-X resources
     only if the vector table and pending-bit array fit within claimed MMIO
     BARs and do not overlap.
     On x86, `osfmk/i386/trap.c` passes external interrupts to
     `PE_incoming_interrupt` with the CPU number above the low vector byte.
     `PearPlatformExpert` installs one shared dispatcher in that slot.
     It allocates external vectors from `0x90` through `0xcf`, targets the
     boot CPU's local APIC and tracks a sequence number per vector. The
     handler acknowledges the APIC and wakes waiters without calling a kext.
     `PearPCIDevice` masks the function while programming table entry zero,
     leaving unused entries masked. Each function gets its own vector;
     network RX and TX share one. The transport verifies the queue-vector
     register, waits for a new event and checks the used ring before reusing
     descriptors. Devices without MSI-X retain polling. A failed MSI-X wait
     fails the request rather than silently switching to polling.

     The `PearVirtIO` network adapter discovers/maps modern capabilities, negotiates
     `VIRTIO_F_VERSION_1` and `VIRTIO_NET_F_MAC`, and reads a stable MAC. It
     allocates DMA-backed split virtqueues with XNU `IODMACommand`, publishes
     receive buffers and enables bus mastering only after queue configuration.
     BSD handles Ethernet protocols; the driver does not assign IP addresses.
     The kext's second personality, `PearVirtIOBlock`, reuses that transport for
      read, write and flush requests. It reports capacity and write protection
      through `IOBlockStorageDevice`; IOStorageFamily publishes `IOMedia` and
      the BSD disk node. The boot test mounts a disposable disk and checks
      guest I/O, QEMU flush completion and host-image persistence. A third
     personality, `PearVirtIOGpu`, runs the 2D control path: modern
     capabilities, `GET_DISPLAY_INFO`, `RESOURCE_CREATE_2D`,
     `RESOURCE_ATTACH_BACKING` over a multi-segment DMA framebuffer, `SET_SCANOUT`
     and `RESOURCE_FLUSH`, verified against QEMU at 1280x800. `PearVGA` now
     preserves the GOP mode and its pixels, leaving the kernel's text console
     on the visible standard VGA display. The old 1280x800 Bochs DISPI paint
     test is available only with `pear_vga_test=1` and the GOP console disabled
     in custom boot arguments. `PearRamfb` locates `etc/ramfb` in the fw_cfg file
     directory through the fw_cfg DMA interface, allocates a physically
     contiguous framebuffer of QEMU's exact required size, and publishes a
     `RAMFBCfg` descriptor with a fw_cfg DMA write; a separate boot test asserts
     its pixels.

     Apple's `IOFramebuffer` belongs to IOGraphicsFamily, which is not in the
     kernel tree this project boots, so the driver publishes `PearFramebuffer`
     instead: a child display service that owns mode policy. `PearFBGetInfo`
     describes width/height/stride/depth/format/base, `PearFBGetModes` lists the
     advertised set (1280x800, 1024x768, 800x600, 640x480), `PearFBSetMode`
     rebuilds the 2D resource and switches `SET_SCANOUT` before retiring the old
     resource, and `PearFBMapPixels`/`PearFBPresent` hand a kernel client the
     mapped backing and push a rectangle with `TRANSFER_TO_HOST_2D` followed by
     `RESOURCE_FLUSH`. An in-bundle `PearFBTest` client negotiates 1024x768
     and verifies the mapped-pixel and presentation contract; on a primary GPU
     it also verifies visible console text.

     The primary VirtIO scanout also carries a text console. XNU's console has one active sink,
     so the fork adds a mirror hook in `_cnputc` and a helper that points the
     kernel video console (`iso_font`, VT100 handling, scrolling) at a
     driver-owned framebuffer. `PearGpuConsole` feeds every console character
     through a lock-free ring, renders it with `pear_video_console_putc` and
     presents the frame, so kernel logs, panics and the BSD console tty (the
     shell) appear on the scanout while the serial console keeps working.
     A valid linear GOP selected during `vcattach` takes precedence over a
     secondary VirtIO GPU. `pear_video_console_uses_gop()` prevents drivers
     from replacing its global video-console state. XNU replays its buffered
     messages and renders subsequent console characters using its own font
     and scrolling code directly into the firmware framebuffer. The VGA
     tests (`scripts/test-shell-qemu.sh` and
     `scripts/test-darwin-shell-qemu.sh`) use QMP screendumps and compare
     expected kernel and shell glyphs against the pinned XNU ISO font, rather
     than merely checking for lit pixels. Serial input is unchanged.
     `scripts/test-virtio-gpu-qemu.sh` boots the GPU as the only display,
     requires text pixels and the refresh marker at 1024x768, then waits for the
     shell prompt and requires the text area to grow.
     A userspace IOUserClient and the
     IOGraphicsFamily port (`WindowServer`/`SkyLight` ABI) remain.
     Direct AML `_CRS`
     evaluation is still needed when the UEFI root-bridge resource snapshot is
     unavailable.
3. **Implement a small modern VirtIO PCI transport/core.** Follow OASIS
   VirtIO 1.2 modern PCI, initially in split-ring mode and without legacy
   transitional devices. Negotiate only required features; implement status
   transitions, common/config capability mapping, queue-size discovery, queue
   allocation, descriptor ownership, memory barriers, notifications and
   interrupt completion. Initially disable packed rings, indirect descriptors,
   IOMMU/platform access, hotplug and reset recovery unless a device requires
   them. Do not assume guest virtual addresses are DMA addresses: define and
   test the physical/DMA mapping and cache-coherency contract first.
4. **VirtIO block.** `PearVirtIOBlock` serializes access to a single split
   queue and negotiates read-only media and cache flushing. Use
   `/sbin/pearmount [-r] /dev/disk0 /mnt` and `/sbin/pearmount -u /mnt` to
   mount and unmount an ext-family data disk through Darwin's `ext4` VFS.
   Root still boots from the RAM disk. Reset recovery and
   error-injection coverage remain.
5. **VirtIO network.** PCI matching can run before `dlil_init` initializes
   BSD's interface lists. A packet worker waits for `net_init_add` before
   allocating an Ethernet `ifnet`. One RX/TX pair shares a vector. Output
   copies an mbuf chain into a free TX slot and returns without waiting for
   completion. The worker reclaims TX slots, copies RX frames into mbufs,
   passes the Ethernet header separately to `ifnet_input` and reposts RX
   descriptors. The MTU is 1500, with checksum and segmentation offloads
   disabled. Multi-queue, link-change events and TAP testing remain.
6. **VirtIO GPU 2D.** Start with the control queue and a single software-backed
   2D resource: `GET_DISPLAY_INFO`, `RESOURCE_CREATE_2D`,
   `RESOURCE_ATTACH_BACKING`, `SET_SCANOUT`, `TRANSFER_TO_HOST_2D` and
   `RESOURCE_FLUSH`. Publish the scanout through `PearFramebuffer` with mode
   enumeration/switching, a mapped pixel view and rect presentation. Keep
   Mesa/virgl, blobs, host sharing and accelerated rendering out of this
   milestone; QEMU documents 2D as software-rendered in the guest.
7. **VGA compatibility/fallback.** QEMU standard VGA is useful as an early
   fallback and diagnostics path, but it is not the long-term graphics API.
   QEMU's PCI device exposes a framebuffer BAR and a Bochs VBE interface
   (`0x1ce/0x1cf` on x86); mode programming and legacy VGA ports need careful
   isolation. Prefer GOP handoff for boot display, then VirtIO GPU for a
   maintainable VM display path.

8. **PC console keyboard.** The kernel checks the ACPI FADT's IA-PC boot
   architecture flag before touching i8042. pearBoot opts in with
   `pear_ps2_keyboard=1`. The kernel owns the controller, configures keyboard
   set 2 with controller translation to set 1, and drains it alongside the
   UART on the existing console input thread. Polling is bounded and does not
   require the not-yet-implemented legacy ISA interrupt routing. The decoder
   translates make/break events, left/right modifiers, Caps/Num Lock,
   punctuation, keypad, navigation and function keys into US ASCII and
   terminal sequences; the BSD tty handles line editing and signals. No
   keyboard input is fabricated via the serial device. This is a text-console
   driver, not yet a general-purpose HID event service. IRQ routing, mouse
   sharing, keyboard LEDs, international layouts, USB and VirtIO input remain
   separate work. The host decoder test and QMP shell test exercise it.

The native driver remains in the kernel: a user-space-only block or network
driver cannot supply early root storage or a BSD interface without a kernel
transport. A future privileged user-space graphics server can own composition
and policy, while the kernel driver handles device discovery, DMA/queues,
interrupts and a minimal scanout interface.

## QEMU validation matrix

Use the same firmware, CPU and `q35` platform as the current smoke boot. Add one
device at a time and make the device model explicit:

```sh
# Modern VirtIO PCI (non-transitional) examples; attach a disposable disk.
-device virtio-blk-pci,disable-legacy=on,drive=vd0
-device virtio-net-pci,disable-legacy=on
-device virtio-gpu-pci,disable-legacy=on
-device ramfb
-vga std
```

Automate checks at each layer: PCI IDs/BARs and capabilities; negotiated
features and queue indices; block read/write/flush against a host-created test
image; network DHCP/UDP or an explicit packet loopback; GPU clear/blit and
framebuffer checksum; and no-device/unsupported-feature boot regressions.
Keep QEMU serial logs as CI artifacts and fail fast on XNU panic markers.

## Sources

- [OASIS VirtIO 1.2 specification](https://docs.oasis-open.org/virtio/virtio/v1.2/virtio-v1.2.html) — authoritative device, PCI transport, virtqueue, block, network and GPU protocol.
- [QEMU VirtIO GPU documentation](https://www.qemu.org/docs/master/system/devices/virtio/virtio-gpu.html) — QEMU 2D and accelerated backend behavior and launch options.
- [QEMU standard VGA specification](https://www.qemu.org/docs/master/specs/standard-vga.html) — QEMU PCI IDs, BARs, MMIO and Bochs VBE register interface.
- [QEMU fw_cfg specification](https://www.qemu.org/docs/master/specs/fw_cfg.html) and [QEMU RAMFB implementation](https://github.com/qemu/qemu/blob/master/hw/display/ramfb.c) — firmware-config access and RAM framebuffer setup.
- [Linux VirtIO driver documentation](https://docs.kernel.org/driver-api/virtio/virtio.html) — useful transport/virtqueue architecture reference, not an XNU API.
- [FreeBSD VirtIO GPU driver](https://cgit.freebsd.org/src/tree/sys/dev/virtio/gpu/virtio_gpu.c) and [FreeBSD virtio_gpu(4)](https://man.freebsd.org/cgi/man.cgi?query=virtio_gpu&sektion=4) — BSD-licensed reference for a 2D framebuffer frontend; adapt protocol ideas, not FreeBSD kernel glue.
- [XNU IOKit headers](https://github.com/apple-oss-distributions/xnu/tree/main/iokit/IOKit) — kernel service and memory abstractions relevant to kext integration.
- `scripts/virtio-net-test-peer.rs` — local framed-socket Ethernet peer for ARP and userspace UDP echo tests.

Reviewed 2026-12-14. Pin exact upstream revisions and audit each license before
copying implementation code into `third_party/`.
