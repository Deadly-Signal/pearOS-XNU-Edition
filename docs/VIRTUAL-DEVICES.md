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
   maps segment-specific ECAM through IOKit (config mechanism 1 fallback
   is permitted only on segment zero).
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

     The `PearVirtIO` network adapter discovers/maps modern capabilities,
     negotiates `VIRTIO_F_VERSION_1`, MAC/status and multiqueue features, and
     reads a stable MAC. It allocates DMA-backed split virtqueues with XNU
     `IODMACommand`, publishes receive buffers and enables bus mastering only
     after queue configuration. It reports link transitions to BSD, recovers
     from device reset requests and round-robins transmit traffic over up to
     two queue pairs. A test-only boot argument injects reset recovery. BSD
     handles Ethernet protocols; the driver does not assign IP addresses.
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
     advertised set (1280x800, 1280x720, 1024x768, 800x600, 640x480), `PearFBSetMode`
     rebuilds the 2D resource and switches `SET_SCANOUT` before retiring the old
     resource, and `PearFBMapPixels`/`PearFBPresent` hand a kernel client the
     mapped backing and push a rectangle with `TRANSFER_TO_HOST_2D` followed by
     `RESOURCE_FLUSH`. An in-bundle `PearFBTest` client negotiates 1280x720
     (the light 16:9 desktop default for the software compositor under
     emulation) and verifies the mapped-pixel and presentation contract; on a
     primary GPU it also verifies visible console text.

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
      The standard VGA fallback publishes a distinct `PearVGAFramebuffer`
      class to avoid a duplicate IOKit metaclass with the VirtIO kext. Both
      implement the same privileged user-client ABI; the userspace client tries
      the VGA service only when `PearFramebuffer` is absent. GOP remains
      firmware-owned, so only the active mode is advertised and set-mode
      requests must preserve it. Mode-generation changes invalidate stale
      mappings, and platform-function calls serialize with service teardown.
      The VGA-only ISO test checks WindowServer fallback, desktop readiness and
      mapped-client presentation. It captures the client marker immediately
      after the present call; later compositor redraws may legitimately replace
      that ordinary framebuffer content.
      The same kext matches VMware SVGA II (`15ad:0405`): it checks validated
      I/O BAR0 and memory BAR1 metadata, negotiates SVGA version 2, validates
      BGRX geometry and framebuffer offsets against the assigned BAR, and
      initializes BAR2's command FIFO with space reserved for the device's
      extended FIFO registers when advertised. `SVGA_CMD_UPDATE` rectangles
      notify the host after CPU scanout writes; changing framebuffer memory
      alone is insufficient. The QEMU `vmware-svga` test exercises legacy
      FIFO updates through the shared framebuffer
      user client and verifies an immediate QMP marker capture, with a separate
      final screenshot check for continued desktop scanout, where firmware and
      PCI resource discovery permit the device.
      Register and FIFO behavior follows the
      [open SVGA-II interface reference](https://github.com/prepare/vmware-svga)
      and Linux's `vmwgfx` legacy update path. 3D acceleration, modesetting and
      cursor support are not implemented.
      `scripts/test-virtio-gpu-qemu.sh` boots the GPU as the only display,
      requires text pixels and the refresh marker at 1280x720, then waits for the
      shell prompt and requires the text area to grow. The display-server path
      is also exposed through `PearFramebufferUserClient`: the C API in
      `src/display/pear_framebuffer_client.h` discovers the service, queries
      mode information, maps the writable scanout, changes modes with
      generation-safe remapping, and presents bounded rectangles. Its narrow
      IOKit bridge is built from XNU's `device.defs` MIG interface, avoiding a
      dependency on the unstaged IOKit.framework:

      ```sh
      ./scripts/build-pearframebuffer-client.sh
      ```

      This produces `build/darwin/libpearframebuffer.a` and the Darwin
      `pear-framebuffer-test` integration client. When a real Darwin userland
      is staged, `scripts/test-virtio-gpu-qemu.sh` runs that client and checks
      its presented green marker in QMP screendumps. The service restricts
      writable connections to administrators; the in-kernel contract test
      remains available for boot-time validation.
      The Darwin shell regression exercises the default `-vga std` path over
     both QEMU's framed-socket peer and TAP. The TAP multiqueue run checks two
     negotiated queue pairs, injected block/network reset recovery, QMP link
     down/up notifications, serial shell input and 24 UDP echoes; the framed
     socket run independently checks serial shell interaction and 24 UDP
     round trips.
      This is a pearOS display-server interface, not Apple's
      `IOFramebuffer`/IOGraphicsFamily ABI; it does not by itself make Apple's
      `WindowServer` or `SkyLight` compatible.
     When UEFI root-bridge Configuration() is unavailable or incomplete,
     pearBoot now loads the checksummed DSDT and SSDTs through the pinned
     Rust `acpi` 6.1.1 interpreter (MIT/Apache-2.0). It checks table pointers
     against the EFI memory map, discovers active PNP0A03/PNP0A08 roots via
     `_HID`/`_CID` and `_STA`, checks `_SEG`/`_BBN`, and evaluates `_CRS`
     as a buffer or method. Word/DWord/QWord producer windows are validated;
     fixed consumer I/O descriptors never authorize BARs. Bus and host
     address ranges remain separate, overlaps and RAM aliases are rejected,
     and root bus ranges and segment IDs are preserved in the XNU device-tree
     handoff. The firmware
     snapshot is preferred; `PEARBOOT_FEATURES=force-aml` exercises direct
     discovery independently. Host tests execute real AML methods referencing
     SSDT data, and the QEMU PCI-only test asserts the actual resource source
     before exercising BARs and VirtIO drivers.

     Multiple PCI roots have independent bus ranges and BAR windows. MCFG
     addresses are bus-zero-relative, including nonzero start buses; ECAM
     mappings stay alive for provider calls. QEMU validates an additional
     PCIe root at bus 64 and a device behind its bridge at bus 65. Nonzero
     segment handling is covered by host tests, not a physical platform.
     Both MCFG discovery and AML use the same bounded EFI memory-map
     validation. ACPI 1.0 RSDT and valid extended RSDP with no XSDT are
     supported, and ECAM ranges overlapping RAM are rejected before handoff.
     Discovery no longer constructs PM1/FACS mappings, allowing
     hardware-reduced ACPI and memory-backed fixed registers.
     The vendored AML interpreter limits execution steps, method nesting
     and allocations, implements Match and CopyObject, and checks arithmetic,
     buffer fields, resource-template concatenation and package boundaries.
     Scalar AccessAs, BankField and IndexField use the same checked field
     machinery. Custom region handlers receive the owning region, byte
     offset and access width; a mock indexed device exercises their reads
     and writes. No custom hardware backend is installed by pearBoot.
     DataTableRegion uses immutable checksummed table snapshots. Bounded
     Load and LoadTable support validated definition blocks from buffers,
     memory regions and the firmware catalog. Failed dynamic definitions
     restore namespace structure, aliased objects, event counters, queued
     notifications and table snapshots. `install_definition_block` returns
     a unique host handle; `installed_tables` also lists committed AML
     `Load`/`LoadTable` blocks. After draining notifications and detaching
     drivers, the worker can call `unload_definition_block` in reverse
     installation order. Foreign children block removal. Existing object
     values and the bounded immutable table cache survive unload. This is
     a host API, not the deprecated AML `Unload` opcode.
     The single-worker interpreter
     serializes complete field transactions, including nested bank/index
     selection and LockRule. The OS must provide mutexes and FACS for
     hardware arbitration. Read-only operation regions
     can access validated ACPI reclaim/NVS memory, PCI configuration through
     ECAM, and the FADT PM timer. Timer uses calibrated TSC time; Sleep and
     Stall have bounded individual and cumulative delays. OS handlers can
     mediate memory, ports and PCI config; their errors never fall through
     to raw access. `scripts/test-acpi-ec.sh` tests the EC and SMBus engines
     with scripted port cycles. These are not installed in pearBoot.
     The experimental `acpi-ec` feature installs a bounded EC region owner
     in the resident kernel interpreter for one firmware-described exclusive
     controller on ports 0x62/0x66, with an unclaimed level GPE, `_REG` and
     `_Qxx` dispatch. It rejects ambiguous resources, `_GLK` ownership and
     conflicts with existing GPE methods. The same owner discovers supported
     EC-hosted SMBus children, reserves their register ranges, and executes
     BufferAcc reads/writes as serialized 34-byte status/length/data
     transactions, including PEC and process calls. Host tests exercise AML
     Store results, returned buffers, malformed operands and exact port
     cycles. The resident PCIConfig reader uses the enumerator's lock and
     function inventory; arbitrary PCI writes remain denied. Physical EC/SMBus
     validation and platform-wide resource arbitration remain required.

     Legacy VirtIO INTx is available through AML `_PIC(1)`, `_PRT` and
     direct or interrupt-link `_CRS` routes, bridge swizzling, validated
     MADT IOAPIC ranges and a shared level-triggered vector. The kernel
     reserves ISA, SCI and NMI routes from PCI allocation and dispatches each
     registered VirtIO ISR byte or device-specific filter separately. MSI-X is
     preferred; shared INTx is validated by disabling MSI-X in QEMU and
     exercising block, net and GPU, including persistence and shell restart.
     An optional EDU test kext validates non-VirtIO filter registration,
     shared interrupt delivery, acknowledgement, and teardown. Filters must
     not sleep or re-enter interrupt registration. The ISA API resolves MADT
     source overrides; the PS/2 console exercises IRQ1. The opt-in fixed SCI
     service acknowledges PM1 power-button events on its own vector and logs
     them from a worker thread. `aml-runtime` additionally passes full
     checksummed DSDT/SSDT data in `/chosen/pearOS,aml-tables`. The SCI
     worker owns a persistent Rust interpreter. The filter masks active GPEs
     and acknowledges edge events before evaluation. The worker acknowledges
     level events afterward and only re-enables successful sources. The q35
     SystemIO handler permits 32-bit PCIU/PCID reads plus 32-bit BNUM and
     B0EJ writes; other hardware access is denied. Eject register writes are
     gated in Rust on a single-slot permit for the resolved bridge. Device
     Check rescans through firmware `_ADR`, allocates unassigned BARs only
     from reserved bridge/root windows, and publishes a nub synchronously.
     Eject Request asks every client to verify quiescence, disables DMA and
     interrupts, terminates the nub, then runs `_EJ0` and releases BAR claims
     only after config space confirms the endpoint disappeared. QEMU exercises
     insert, driver attach, eject and slot reuse. With UEFI windows available,
     `PEARBOOT_FEATURES=intx-routes` opts into AML route discovery; `force-aml`
     tests AML windows and routes together. The interpreter can run `_Lxx`,
     `_Exx` and `_Qxx`, queue Notify, and coordinate `_EJ0`/`_STA` with a host
     quiesce/rescan callback. `program_link` checks a single IRQ descriptor
     against `_PRS`, invokes `_SRS`, verifies `_CRS` and attempts restoration
     on failure. Host-tested batch link planning accounts for occupied GSIs,
     exclusive/shared constraints and stale plans, prefers usable assignments,
     and rolls back earlier changes if programming fails. The kernel now
     reserves firmware-described PCI GSIs in one batch before device nub
     publication, under the shared IRQ route lock. Unsupported controllers,
     reserved lines, live firmware routes and conflicting electrical/sharing
     modes are refused; rejected explicit routes never fall back to swizzling.
     Existing ISA/SCI owners and future allocations respect these reservations.
     A separate PCI preflight scans every reachable root before publishing any
     nub, masks INTx and inherited bus mastering, and verifies command-register
     readback. Unreachable roots cannot authorize link updates. The XNU hold
     state machine reserves the union of old/new GSIs, blocks other allocators
     while AML executes, and keeps uncertain rollback results quarantined.
     AML verifies the entire link set after programming, detecting a later
     _SRS that changes an earlier link. The opt-in `aml-link-test` fixture
     exercises actual kernel reservation, _SRS rollback and commit on an
     isolated namespace with no hardware region owner. It does not change
     firmware routes. The loader preserves each real _PRT source's canonical
     absolute AML path and resource index alongside its electrical assignment
     in the parallel `pearOS,pci-intx-source` property. The scanner rejects
     malformed or inconsistent identities and publishes linked nubs'
     `pci-intx-link` and `pci-intx-source-index`. When the AML snapshot is
     present, XNU reloads it into an isolated discovery namespace, selects
     APIC routing, independently evaluates link _CRS descriptors, and checks
     the same decoder's GSI and electrical flags before IRQ reservation.
     That namespace has no writable operation-region owner; denied access
     or an exhausted execution budget cannot authorize a route. The opt-in
     PCI kmod can start before PearPlatformExpert has initialized IOAPIC and
     VT-d routing; its worker now waits for an explicit platform-ready gate
     before preflighting routes, reserving GSIs, publishing nubs or registering
     AML hotplug callbacks.
     The Q35 test uses a separate namespace with a byte-only ICH9 owner for
     PIRQ E/F. It runs firmware `_SRS` with the PCI functions quiesced, the
     corresponding IOAPIC inputs held and both old and new PIC inputs
     masked, verifies the entire batch in `_CRS` and PCI config space, then
     restores the original bytes before APIC route reservation. Q35's
     firmware `LNK*` methods select legacy PIC IRQs; the stock APIC `_PRT`
     uses fixed `GSI*` links. The same chipset has writable per-device
     routing in its Root Complex Register Block. Run
     `python3 tests/qemu/q35-apic-routing.py` to verify that `D29IR` and
     `D28IR` move two EDU interrupts from IOAPIC input 16 to 17/18 and back.
     Add `--aml` (requires `iasl` and nightly Rust) to inject the two-link
     SSDT and run QEMU's DSDT and SSDT together in the pearOS interpreter.
     The test masks both PCI sources, checks IOAPIC quiescence and verifies
     `_CRS` against real register readback. It suppresses the second write
     once, then checks that both sources still deliver on GSI 16 and that
     no route was published by the test owner. The successful retry
     publishes to the test owner and verifies delivery on 17 and 18.
     XNU's batch-staging helper maps a planned link change to every route
     sharing its source identity and rejects stale claims or conflicts with
     unchanged routes. Its `beginLinks` operation stages and holds that same
     complete old/new route union under the caller's route lock.
     A quarantined hold blocks the union but does not authorize further PIRQ
     fixture accesses.
     An opt-in Q35 fixture connects these boundaries to a narrowly scoped
     RCBA owner and pre-publication PCI metadata update. The full guest
     regression observed failed-second-write rollback, a verified retry,
     interrupt delivery on both revised GSIs, and a complete boot through
     ext4, the shell and the launched userspace services. This fixture does
     not authorize arbitrary chipset routing or post-publication updates.
     The resident SystemIO owner also permits exact 32-bit reads of
     a validated, non-overlapping FADT PM timer. Every other AML hardware
     region remains denied; only the validated ICH9 PIRQ owner and the opt-in
     Q35 APIC selector owner may write, and neither grants general chipset
     routing authority. `vtd-remap` is an opt-in interrupt-only
     VT-d implementation. The versioned DMAR handoff carries up to eight DRHD
     domains across PCI segments, validated endpoint and IOAPIC requester
     paths, and include-all or nested PCI subtree scopes rooted at a validated
     PCI root bus. Exact endpoint scopes take precedence, then the nearest
     matching bridge, then the segment-local include-all unit. Conflicting
     definitions fail closed. Each unit owns a wired interrupt table, queued invalidations
     and completion page (explicit cache flushes on noncoherent units). The
     kernel checks QI/IR capability, quiescent IOAPICs and inactive firmware
     translation. Remappable IOAPIC entries use directed EOI, and MSI-X entries
     verify exact requester IDs, including endpoints behind validated PCIe
     ports. A conventional endpoint directly below a validated PCIe-to-PCI
     bridge uses an IRTE bus-range source check limited to its own bus;
     unsupported topologies fail closed. x2APIC destinations use extended
     interrupt mode (`IRTA.EIME` and full 32-bit destination IDs), require
     the unit's ECAP EIM capability, and match the kernel's active APIC mode.
     Multi-domain encoding, nonzero segments, alias ranges and extended mode
     are host-tested; live tests use a single QEMU unit. After IEC drain, a
     released LAPIC vector is reclaimed only when its target CPU reports
     neither pending nor in-service state. A retired IRTE index is recycled
     only when the PCI provider attests full source quiescence (clients
     stopped, bus mastering disabled, MSI/MSI-X/INTx masked with config
     readback); unproven releases leave the handle permanently invalid.
     QEMU EDU exercised 96 registration lifetimes on one reclaimed vector.
     DMA translation is deliberately disabled; this is not DMA isolation.
     QEMU verifies remapped SCI/GPE hotplug, fixed power-button delivery,
     VirtIO MSI-X GPU control, 24 UDP echoes through a PCIe root port, disk
     reads, cache flushes and persisted filesystem writes. Hosted KVM VT-d
     tests explicitly identify the Haswell guest as Intel so the AMD host's
     CPUID vendor is not exposed to XNU. An earlier
     full-device run failed loading launchd with EIO. A later instrumented
     boot reproduced the failure in PID 1 namei, before Mach-O loading.
     VFS lookup and ext4 inode/vnode creation diagnostics pinned the failure
     to PID 1 namei `VNOP_LOOKUP` returning EIO for `/sbin/launchd`: the ext4
     kext rejected inode 33 (valid mode 0100755) as `VNON`. The kext build
     omitted `-mno-red-zone`; a leaf function kept the decoded vtype in the
     red zone of the shared kernel stack and an interrupt handler overwrote
     it. Compiling every kext with `-mno-red-zone` (matching XNU's `-mkernel`)
     fixed the EIO; the full VirtIO device set and the link/VT-d fixture boot
     cleanly.
     QEMU validates the EC-enabled build on firmware without an EC, including
     PCI hotplug, eject, BAR reuse and fixed SCI; this is not a hardware EC test.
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
   set 2 with controller translation to set 1, and receives IRQ1 through the
   IOAPIC. A bounded single-producer/single-consumer buffer moves scan codes
   from interrupt context to the console input thread, which also drains the
   UART. Bounded polling remains a fallback (`pear_ps2_poll=1` forces it).
   The decoder
   translates make/break events, left/right modifiers, Caps/Num Lock,
   punctuation, keypad, navigation and function keys into US ASCII and
   terminal sequences; the BSD tty handles line editing and signals. No
   keyboard input is fabricated via the serial device. This is a text-console
   driver, not yet a general-purpose HID event service. Mouse sharing,
   keyboard LEDs, international layouts, USB and VirtIO input remain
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
