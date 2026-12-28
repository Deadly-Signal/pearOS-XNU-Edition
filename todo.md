# pearOS XNU Edition — TODO

Status: **Phase 4 (platform, display and input; base desktop works in QEMU)**.
`[x]` = done and present in this repository,
`[ ]` = not done. Keep this file honest: only tick an item when the result is
committed and reproducible.

The **v0.1 boot target is met**: XNU boots in QEMU (x86_64, `-M q35`), starts
pearOS/Darwin userspace, and reaches an interactive serial shell.

---

## Phase 0 — Project infrastructure

- [x] Initialise the git repository with the `xnu/`, `src/`, `docs/`,
      `patches/`, `scripts/` and `tests/` layout.
- [x] Add dual licensing: MIT for this project's code, APSL 2.0 for XNU alone
      (`LICENSE`, `LICENSES/APSL-2.0.txt`).
- [x] Clone Apple's XNU as a git submodule pinned to **`xnu-12377.121.6`**.
- [x] Research how to cross-compile XNU on a Linux host and document it
      (`docs/KERNEL-BUILD-LINUX.md`, `docs/KERNEL-TOOLCHAIN.md`).
- [x] Create the meson userspace skeleton (`src/libpearos`, a hello app, tests).
- [x] Add host dependency check and Debian installer scripts.
- [x] Set up the light QEMU smoke test (`tests/qemu`, separate meson project).
- [x] Add GitHub Actions CI for userspace, QEMU smoke and cross-compile checks.
- [x] Document architecture, QEMU plan, licensing and docs index.
- [x] Add a manually dispatched full ISO build workflow on Blacksmith with a
      GitHub-hosted runner fallback, ISO artifact upload and opt-in tag/release
      creation (default off).
- [ ] Transfer the existing XNU fork into the pearOS organisation and update
      the submodule URL to the organisation-owned repository.
- [x] Maintain the project XNU branch (`pearos`), based on `xnu-12377.121.6`,
      and commit/push kernel changes there before updating the parent submodule.
- [ ] Add `CONTRIBUTING.md`, `CODE_OF_CONDUCT.md` and a DCO/sign-off check in
      CI (all commits must be made with `git commit -s`).
- [ ] Add `SECURITY.md` and a vulnerability-reporting address.
- [x] Pin the external toolchain repository by commit SHA in
      `scripts/bootstrap-xnu-toolchain.sh` and document it in
      `docs/KERNEL-TOOLCHAIN.md`.
- [ ] Decide the canonical build-entry command for kernel + userspace (a single
      `./build.sh` wrapper around meson and the kernel makefiles).

## Phase 1 — Linux cross toolchain and kernel build

- [x] Provision the missing host build tools without root: autoconf 2.72 and
      automake 1.17 into `.toolchain/host-tools`; the toolchain bootstrap
      builds tcsh, unifdef and lzfse itself.
- [x] Bootstrap [`xnu-linux-toolchain`](https://github.com/Allenwdk/xnu-linux-toolchain)
      into a project-local prefix: MIG, cctools-port ld64, libdispatch,
      BlocksRuntime, host compatibility library and shims.
- [x] Verify clang cross-compiles a Mach-O x86_64 object.
- [x] Verify cctools ld64 links x86_64 with XNU's kernel base
      (`-image_base 0xffffff8000200000`, `__HIB` at `0xffffff8000100000`).
- [x] Verify MIG processes the real xnu `.defs` files with the Linux build.
- [x] Apply and upstream the Linux portability patches
      (`linux-host-tools`, `portable-kalloc-type-builtins`,
      `llvm-clang-arm64-crypto-asm`, `iig-method-forwarders`,
      `linux-link-shims`).
- [x] Rebase `linux-host-tools` and `linux-link-shims` for
      `xnu-12377.121.6`; all five patches now apply in series.
- [x] Build `libfirehose_kernel` without `xcodebuild`
      (`scripts/build-libfirehose.sh`).
- [x] Build a `DEVELOPMENT` `X86_64` kernel as a Mach-O with `__TEXT` at
      `0xffffff8000200000` (`_pstart` in `__HIB`, `BUILD_LTO=0`).
- [ ] Build a `RELEASE` x86_64 kernel and the required kexts.
- [ ] Confirm the build is deterministic (two clean builds, same SHA-256).
- [x] Build XNU in GitHub Actions on `ubuntu-latest` as part of the bootable
      ISO workflow.
- [x] Decide 4K vs 16K page size: x86_64 is 4K (`PAGE_SIZE_FIXED`); recorded
      in `docs/DECISIONS.md` (ADR-0008).

## Phase 2 — Kernel boot in QEMU (x86_64)

- [x] Determine why GRUB's `xnu` loader cannot load `12377`: the K64 path
      masks the image base for sizing but copies segments to unmasked
      `0xffffff8000…` addresses, and the BIOS/efiemu path lacks `memset`.
      Recorded in ADR-0012.
- [x] Write the project's MIT Rust UEFI loader (`src/pearboot`): Mach-O
      parsing, masked physical run, `boot_args` v2, minimal device tree and a
      32-bit hand-off stub; host-tested against the real kernel.
- [x] Boot the embedded kernel under OVMF in QEMU with
      `scripts/run-pearboot-qemu.sh`: `pstart`, `vstart`, ACPI discovery,
      `pmap`, zones and BSD init all run (serial=1).
- [x] Pin the EFI system/runtime/configuration tables in low conventional
      memory, recompute the system-table CRC32, and extend `ksize` to cover the
      packed runtime VA window (OVMF keeps the originals above 1 GiB).
- [x] Fix the x86 bare-kernel boot: `KCFormatDynamic` kalloc parsing, the
      data-only kalloc fallback, the TSC bus-ratio fallback, and the libdispatch
      firehose build picking up the 32-bit user `mach_types.h`.
- [x] Load, link and start an executable booter kext: synthesize the
      `com.apple.kpi.*` interfaces from `__LINKINFO,__symbolsets`, match the
      kext's C++ vtable ABI with the kernel, and run `PearBootStub::start()`
      on `IOResources` (see `docs/KEXT-SUPPORT.md`).
- [x] Publish an `IOMedia` root device from a booter kext so the kernel leaves
      the root-device match: Apple's IOStorageFamily and PureDarwin's ext4 kext
      load as booter kexts, `md0` becomes the root and the ext2 image mounts
      (see `docs/KEXT-SUPPORT.md` layer 3b).
  - Note: `md0` is a memory device, so the boot path never creates an
    `IOMedia`; what the port proves is that the `IOMedia`/`IOBlockStorageDriver`
    *classes* exist, which is what the kernel's name lookups need. A real
    `IOMedia` provider arrives with the first block driver (virtio-blk/AHCI).
- [x] Add a ramdisk root disk: `scripts/build-rootfs.sh` builds the ext2 image
      and pearBoot publishes it as `/chosen/memory-map` `RAMDisk`/`rd=md0`.
- [ ] Replace the temporary panic-to-serial diagnostic in `debug.c` with a
      proper early-panic path (or drop it once panics are visible).
- [x] Build a bootable UEFI El Torito ISO containing `pearboot.efi` and its
      embedded kernel/kexts/root image (`scripts/build-pearos-iso.py`); booted
      the image in QEMU from `-cdrom` through the launchd prompt.
- [ ] Complete the platform-service stack for supported hardware. The current
      boot path uses PearPlatformExpert, resident ACPI AML and project PCI/APIC
      code rather than depending on the legacy Apple kext set.
- [x] Add VirtIO block, network and framebuffer support, plus standard VGA and
      RAMFB paths; QEMU tests cover their boot-time and userspace interfaces.
- [x] Keep the arm64 smoke payload as an environment check and run automated
      x86_64 XNU boot tests in the bootable ISO workflow, with timeouts and
      serial markers (the local runner supports `--smp COUNT`).
- [x] Upload QEMU serial logs as CI artifacts on success or failure; failing
      boot checks also print the guest serial tail.
- [ ] Link a bootable kernel collection once the bare kernel reaches
      `bsd_init`.

## Phase 3 — Darwin userspace

- [x] Boot an `init` from the mounted root filesystem. `load_init_program`
      execs `/sbin/launchd`; the bootstrap `pearinit` is installed there as a
      static Mach-O (`src/userspace/init`). See `docs/USERSPACE.md`.
- [x] Get a shell running on the serial console: static `pearsh`
      (`src/userspace/sh`) at `/bin/sh`, builtins `echo cd pwd help exit`, plus
      fork/exec/wait for external commands. `scripts/test-shell-qemu.sh` boots
      QEMU and asserts the whole path (`PASS: kernel -> pearinit -> pearsh ->
      builtins -> exec -> restart`).
- [x] Create a minimal root filesystem image with `/System`, `/usr`, `/etc`,
      `/var`, `/bin`, `/sbin` and a writable `/tmp` (`scripts/build-rootfs.sh`).

- [ ] Write the userspace ABI strategy: reuse open Darwin components
      (dyld, libSystem, libdispatch, libobjc, libc++) and the
      [pearOS BSD](https://github.com/pearOS-bsd) userland where ABI-compatible.
- [x] Get a real dyld + libSystem onto the image, taken from PureDarwin's
      binary cache rather than built (`scripts/fetch-puredarwin-userland.sh`);
      the fetch path installs the official single-user Nix client and enables
      flakes automatically when Nix is not already available.
      **Default approach: substitute the prebuilt artifact.**
      See `docs/DARWIN-USERLAND.md`.
- [x] Compile dyld/libSystem/bash/zsh from source in CI
      (`.github/workflows/darwin-userland-source.yml`, pinned PureDarwin rev,
      `--rebuild`). Verified: the job compiles ~1770 compiler/linker
      invocations, the outputs are x86_64 Mach-O, and the resulting image boots
      dyld to the same point as the cached artifact. Uploads a CI artifact.
- [x] Build pearOS's `launchd` from `pearOS-bsd/d` with our own toolchain
      (`scripts/build-launchd.sh`); all 16 of `d`'s Darwin daemons build.
- [x] Boot the real userland: dyld runs and resolves libSystem, libobjc and
      libc++/libc++abi, then loads launchd.
- [x] Fix launchd stopping after dyld sets the comm page: PID 1 had no open
      file descriptors, so launchd's own log writes failed with `EBADF`. It now
      opens `/dev/console` and `dup2`s it onto 0/1/2, answers `check_in2`, and
      starts notifyd + `/bin/bash`. Verified by
      `scripts/test-darwin-shell-qemu.sh` (interactive bash, builtins, exec).
- [x] Give the real image a reproducible shell toolbox: the from-source CI
      artifact carries PureDarwin's toybox plus its applet list, and the staging
      script links the applets. Confirmed with workflow run 49129806051: the
      downloaded artifact stages, and `ls`, `sed`, `grep` and `uname` work in
      the guest (`scripts/test-darwin-shell-qemu.sh --toybox`).
- [x] Bring up the rest of `d`'s daemons now that launchd serves look-ups:
      launchd scans `/usr/libexec/pearos/jobs` (and the Mac's
      `/System/Library/LaunchDaemons`) for job plists, starts a job on first
      look-up of its Mach service, and answers the legacy MIG `look_up2`
      (`bootstrap_look_up`) as well as the XPC look-up. `distnoted`,
      `opendirectoryd`, `runningboardd` and `tccd` (the libSystem-only daemons)
      are built by `scripts/build-pearos-daemons.sh` and staged; verified in the
      guest: `lookuptest` starts `opendirectoryd`, which checks both services in.
      The Foundation/CoreFoundation daemons wait for those frameworks.
- [x] Add CoreFoundation, Foundation and ICU runtime outputs to the
      PureDarwin userland cache and from-source CI artifact; stage their
      install-name dylibs into `/usr/lib`, preserving/deduplicating ICU aliases
      and providing framework executable paths used by Mach-O clients. Build
      `cfprefsd` with its CoreFoundation stub; verified from the expanded CI
      artifact in QEMU that the daemon starts and checks in. Full CFPreferences
      read/write protocol coverage remains future work. Dock startup diagnostics
      exposed that this root GUI session also needs its per-user agent. Staging
      now provides the root agent alongside the system daemon; a fresh ISO
      regression verifies both check-ins, successful agent notification,
      preference seeding, Dock wallpaper/icons, Finder readiness and the
      captured desktop screenshot.
- [x] Move notifyd and the serial console shell into launchd job plists.
      Keep built-in definitions as a fallback for older images without the
      packaged jobs; test plist startup and the shell environment in QEMU.
- [x] Make launchd PID 1 on the real image (it replaces `/sbin/launchd`);
      `pearinit` stays as the static fallback in `build-rootfs.sh`.
- [ ] Bring up the pearOS package tooling (`pkgbuild` / package-repo format).
      Initial host-side `.pkg.tar` creation and SHA-256 `Packages` indexing are
      implemented in `scripts/pkgbuild.sh` and `scripts/pkg-repo-index.sh`;
      package installation, dependency handling and signature trust remain.
- [ ] Build and stage the complete pearOS-bsd userland from pinned source:
      inventory every app/service/framework and dependency, provide a
      dependency-ordered cross-build recipe for each supported target, and
      verify Mach-O architectures, entry points, exports and runtime
      dependencies. The unified `scripts/build-pearos-userland.sh` entry point,
      app recipe inventory, staging and load-command verifiers are implemented
      and wired into the source-build and both ISO workflows. Both ISO builds
      require the full staged payload before packaging. The current inventory
      has 134 top-level directories: 132 app build targets, shared `common`,
      and Chess (explicitly skipped because its fallback requires unavailable
      Apple Metal/MetalKit/SceneKit/GameKit SDKs and providers). All 132
      supported app targets and the Automator/MapKit subsets compiled locally.
      AppServerSupport and BackgroundTaskManagement are explicitly weak loads
      because no open runtime providers are shipped.
      The manifest framework audit reports missing Mach-O providers before app
      compilation; presence does not establish symbol or behavioral support.
      PureDarwin source rebuilds for IOSurface, OpenGL, GLU, the virgl shim and
      LLVM passed. PureDarwin's signed OSS cache mirror is now the preferred
      source for the complete pearOS-bsd build, with `cache.nixos.org` and Hydra
      as fallbacks; the scheduled/manual userland workflow uses those prebuilt
      outputs and offers a separate opt-in full PureDarwin source rebuild. A
      cache dry-run for the pinned PureDarwin revision found only
      eight uncached derivations among the manifest targets. A local fallback
      build recovered the hash-invalid Swift toolchain substitute. External
      staged symbol and load-closure verification now passes for 315 binaries,
      including Cocoa/CoreData and AinuIM. A separate static binding audit now
      reads chained and legacy imports and checks ordinal-selected providers
      and re-exports. The baseline stable-stage scan found `_xpc_copy` missing
      from the designated libSystem provider for `distnoted` and `lsd-stub`.
      The patched provider now exports `_xpc_copy` from libxpc and re-exports it
      through libSystem; an audit of the exact latest provider reports
      `distnoted` 33/0, `lsd-stub` 48/0, and the XPC test 37/0
      resolved/unresolved imports. Process-context flat/weak lookups elsewhere
      remain explicitly indeterminate. The fresh-ISO guest test passes its
      array/scalar/error/cycle and copied-file-descriptor lifetime assertions.
      An isolated audit overlay with the rebuilt AppKit resolved every
      two-level import in AppKit, Finder, Dock, TopBar, Terminal, Calculator,
      TextEdit, Activity Monitor, Console, and Script Editor; process-context
      imports remain indeterminate in AppKit and several app bundles.
      PureDarwin TextKit 1 now has the selected NSFont metric/glyph methods and
      NSRangeArray implementation linked into AppKit; the GUI smoke passes
      guest selector, glyph-layout, and text-container-origin assertions. The
      three reported window selectors (`makeKeyWindow`, `setSubtitle:`, and
      `setTitlebarAppearsTransparent:`) were exercised by Finder, Activity
      Monitor, and Calculator startup without unrecognized-selector failures.
       The latest local fresh-ISO QEMU desktop run passed: File-to-Edit
       replacement and menu toggle with one popup, focused colored traffic
       lights, Terminal running/minimize/restore without a second launch, Finder
       readiness and populated-folder navigation; Calculator launch, digit entry
       and `2+2=4` evaluation without selector errors or startup crashes;
       TextEdit, Activity Monitor, Console and Script Editor launch/check-in.
       Console's Dock running state and visible source sidebar/message pane passed
       the direct GPU scanout check. The
       previous full-ISO CI run timed out waiting for a post-order log marker,
       although its uploaded failure screenshot showed Console rendered; the
       regression now checks the actual window pixels instead. A local
       fresh-ISO rerun passes with that assertion, and the bootable-ISO CI rerun
       passed. Subsequent ISO CI run 52211860467 and its rerun failed on
       intermittent Terminal startup before check-in; a later instrumented
       local run reached Console but lost its WindowServer connection before
       creating a window. Neither failure has a confirmed root cause; see
       `BUGLIST.md`. A later ISO CI run stalled after TextEdit check-in because
       launchservicesd handled peer requests concurrently on shared state;
       peer connections now target the daemon's serial queue (BUG-030), and
       ISO CI run 52342526714 passed the desktop regression and PS/2 keyboard
       test. Run 52349802245 subsequently stalled Calculator before AppKit
       registration; its root cause remains open. The initial screenshot
       visibly contains all seven pinned app icons.
       WindowServer/AppKit pixel and input smoke checks passed before opening
       the extra foreground apps. AppKit TextKit runtime smoke and Automator/
       MapKit framework tests also passed. The managed stage and root image
       passed all 315 dependency closures; the patched XPC guest test passed
       with status 0. A fresh UEFI ISO embeds that root image.
      The full userland checks for Clang 19's generic bit-count builtins before
      building against PureDarwin libc++.
- [x] Define the `macdeps` policy: no Apple binaries in the repository; users
      may supply their own system disk. **Policy documented** in
      `docs/LICENSING.md` and `docs/ARCHITECTURE.md`; any future helper must
      remain local-only and must never package or publish Apple binaries.

- [x] Runtime-validate the shared libxpc `xpc_copy` provider and independent
      array/handle ownership with `tests/xpc/copy.c` on the fresh ISO; the guest
      prints `xpc-copy: PASS` and exits with status 0.

## Phase 4 — pearOS desktop

- [x] Bring up `WindowServer` + `SkyLight` from the pearOS BSD stack.
      The pinned upstream software compositor and SkyLight handlers now build
      reproducibly as x86_64 Mach-O; the PearFramebuffer scanout adapter,
      PearHID consumer, loadable SkyLight client framework, launchd job, and
      window-color/key-input QEMU regression are implemented. QEMU confirmed
      the server listens on its per-user
      `/tmp` socket after the root-image directory-mode fix. QEMU now confirms
      WindowServer connects to the published PearHID service and handles an
      externally changed framebuffer mode; fixes publish a dedicated
      `PearHIDService`, allow its root launchd client before a console user
      exists, and release the exact old scanout mapping on mode changes. The
      end-to-end QEMU regression now passes: a Darwin client loads the SkyLight
      framework and exercises its connection/window/bounds/level/order calls,
      draws a visible window swatch on the VirtIO GPU, and receives a QEMU key
      event through PearHID. CI builds and runs the same desktop regression.
- [ ] Bring up `AppKit`, `QuartzCore` and `CoreGraphics` equivalents.
      Finder list rows now render after a locally verified shared NSView
      autoresizing change. Outline double-click folder navigation also passed
      a rebuilt-ISO live check. Finder folder navigation has also passed
      live checks in icon and column views.
      `scripts/build-desktop-frameworks.sh` cross-builds all pinned BSD
      QuartzCore sources and AppKit implementation modules, and links an AppKit
      GUI smoke application. The standalone duplicate
      `NSSliderAccessoryBehavior.m` is excluded because `NSSliderAccessory.m`
      also implements that class. PureDarwin's cached CoreGraphics/CoreText/
      Onyx2D/Foundation outputs and their runtime dependencies are staged as
      versioned frameworks; downstream compatibility patches are in `patches/`.
      A local all-source build linked AppKit with no unresolved `ws_*` imports,
      and QuartzCore has no unresolved CoreGraphics type-ID imports. The AppKit
      GUI regression checks CoreGraphics view pixels, a QuartzCore layer, and
      keyboard input. A fresh staged QEMU regression passes those scanout and
      input assertions with the source-built Onyx2D/CoreGraphics pair. Optional
      source-build scripts link patched Onyx2D and 24 selected CoreGraphics
      translation units into x86-64 Mach-O frameworks. The selected AppKit and
      QuartzCore source sets also compile and link against those overlays.
      Downstream patches add the software renderer, x86-64 ABI/geometry
      compatibility, named color-space APIs, and geometry symbols needed by
      AppKit. The current implementation is a GUI-tested subset, not complete
      AppKit/CoreGraphics API coverage, profile-accurate color management, or a
      full desktop session; keep this item open.
- [x] Pass a validated UEFI GOP framebuffer to XNU's `Boot_VideoV1` fields and
      `/chosen/pearOS,framebuffer`; QEMU verifies an active framebuffer outside
      usable RAM. RAMFB-specific support and explicit framebuffer carve-outs
      for firmware that reports it as usable RAM remain open.
- [x] Add read-only q35 PCI discovery, validated ACPI MCFG handoff and segment
      zero ECAM mapping; QEMU verifies bridge traversal, VGA and modern VirtIO.
- [x] Publish PCI device identity, validated BAR extents, serialized config
      access, INTx pin/line metadata and MSI-X table/PBA resources on the IOKit
      nubs; QEMU validates the VirtIO MSI-X regions against assigned BARs.
- [x] Dispatch XNU external interrupts and route MSI-X for the VirtIO block,
      network and GPU control queues on q35.
- [x] Implement direct AML `_CRS` discovery as a fallback to UEFI PCI root
      resources for the supported single-root q35 platform. pearBoot loads
      DSDT/SSDT, evaluates root IDs and resources with the pinned interpreter,
      validates producer windows and hands them to the existing PCI provider.
- [x] Preserve independent PCI root bus ranges and segment identities; retain
      ECAM mappings. QEMU tests an additional root and host tests cover
      nonzero segments and MCFG start buses.
- [x] Add bounded AML execution and validated read-only ACPI memory and
      PCI configuration operation regions, with host tests for rejected
      operations and execution limits.
- [x] Resolve AML `_PRT` and interrupt links, bridge swizzling and shared
      level-triggered IOAPIC INTx for VirtIO. QEMU disables MSI-X and verifies
      shared block/network delivery, GPU, disk persistence and shell restart.
- [x] Extend AML with Match, CopyObject, checked arithmetic and resource
      concatenation, validated FADT timer reads, Timer, Sleep and Stall.
- [x] Support device-specific PCI INTx filters and MADT ISA overrides; QEMU
      EDU shares a line with VirtIO GPU, acknowledges events and unregisters.
- [x] Implement opt-in fixed power-button SCI delivery; QEMU acknowledges
      two power-button events without shutting down or losing keyboard input.
- [x] Validate the MCFG and AML table pointers with a shared EFI memory map;
      support legacy RSDT and hardware-reduced ACPI discovery.
- [x] Implement read-only DataTableRegion, bounded discovery-time Load and
      LoadTable, scalar AccessAs, bank/index fields and custom region
      backends. Host fixtures exercise table validation, fail-closed partial
      loads and a mock indexed device.
- [x] Exercise nonzero segments through the production scanner with host ECAM;
      replay captured ThinkPad X230 firmware tables with simulated reads.
- [x] Test dynamic AML rollback, field locking, region-owner overrides,
      GPE/Notify, link programming, eject callbacks and EC/SMBus transactions
      on the host. Parse VT-d DRHD units and IOAPIC source scopes.
- [x] Track committed dynamic AML definitions and support reverse-order
      host unloading without reverting stores to existing objects.
- [x] Link the resident AML interpreter into XNU and dispatch SCI/GPE on its
      worker. QEMU verifies two PCI insertions via q35 SystemIO and Notify.
- [x] Serve q35 Device Check and Eject Request from the resident worker:
      allocate reserved bridge BAR windows, attach a verified MMIO test
      driver, quiesce and release it, then confirm QEMU ejected the slot and
      reuse its BAR on the next insertion.
- [x] Harden AML package, method and operand decoding against malformed input;
      host-test bounded EC transactions, firmware EC discovery, `_Qxx` dispatch,
      IRQ link candidate selection and DMAR requester ID resolution/handoff encoding.
- [x] Integrate EC-hosted SMBus transactions into the resident AML interpreter
      and mediate PCIConfig reads through the PCI provider; exercise BufferAcc,
      Store results, resource ownership and exact EC cycles on the host.
- [x] Wire the validated DMAR handoff and opt-in interrupt-only VT-d path
      through pearBoot and XNU activation. The PCI scanner waits for the
      platform-ready gate before route preflight, GSI reservation, nub
      publication and AML hotplug registration, so it cannot race IOAPIC or
      interrupt-remapper initialization. Hosted KVM reports the validated
      handoff and enabled remapping; remapped SCI/GPE hotplug and fixed-SCI
      delivery pass, as do the VT-d Darwin-shell checks for all 128 firmware
      routes, 96 EDU interrupt-registration lifetimes and VirtIO MSI-X
      GPU/network/disk completions.
- [x] Implement bounded, conflict-aware AML link batch planning and verified
      _SRS programming with rollback; exercise exclusive/shared IRQ constraints,
      occupied GSIs, stale plans and failed programming in host fixtures.
- [x] Extend resident AML SystemIO ownership with validated read-only FADT PM
      timer access; reject overlap with SCI, EC and platform-owned ports.
- [x] Implement versioned multi-domain/segment VT-d handoff, resolve endpoint
      and IOAPIC requester paths through validated PCI bridges, and select the
      owning remapping domain per route. Host-test multiple DRHDs and nonzero
      segments; retain single-unit QEMU boot/hotplug compatibility.
- [x] Reclaim LAPIC vectors after remapping-cache drain and target-CPU
      IRR/ISR checks, keeping retired remapping handles invalid. QEMU EDU
      passed 96 interrupt registration lifetimes with the full VirtIO set.
- [x] Instrument ext4 reads/page-in and Mach-O loader I/O failures with
      error-only diagnostics; the instrumented full-device QEMU boot passed.
- [x] Replay checksum-verified physical X230 firmware offline; report MCFG
      segments, DRHD scopes and EC/SMBus candidates without hardware access.
- [x] Quiesce reachable PCI sources before nub publication and reserve
      firmware-described GSIs under the global IRQ route lock; reject
      incompatible modes, unowned roots and live firmware routes.
- [x] Hold the old/new GSI union through AML transactions; verify group
      readback and rollback, quarantining uncertain assignments. Host tests
      and the isolated XNU/QEMU _SRS fixture exercise commit and rollback.
- [x] Preserve real _PRT link provenance (canonical AML path and descriptor
      index) through loader handoff and PCI nub publication; reject conflicting
      or malformed identities.
- [x] Independently re-evaluate firmware _CRS link assignments in a
      read-only kernel AML namespace before reservation. Verify matching
      GSI/flags, reject stale claims, and check all 128 Q35 linked routes.
- [x] Finish live link batch programming: integrate chipset-specific writable
      region owners and publish revised routes only after verified _SRS and
      full affected-source quiescence.
      Q35's writable ICH9 PIRQ links only control legacy PIC routing; the
      opt-in test exercises them with readback and restoration before the
      independently verified, fixed APIC routes are reserved.
      The Q35 APIC SSDT and host-side qtest owner verify writable
      `D29IR`/`D28IR` links, both-source quiescence, failed-batch rollback
      without publication, and delivery on the committed inputs.
      The kernel has a host-tested staging helper which expands each link
      change to all route users, rejects stale or conflicting batches, and
      holds the staged old/new union.
      The opt-in Q35 guest fixture connects the RCBA owner, staged hold and
      pre-publication metadata; the full boot regression observed rollback,
      the verified retry, delivery on both revised GSIs, and userspace
      services. It is emulated test hardware, not a general firmware owner.
- [x] Extend AML region ownership and PCI drivers with the bounded ICH9
      PIRQ and Q35 APIC-selector policies, authenticated PCI source
      quiescence across MSI, MSI-X and INTx teardown, and validated requester
      identities. Arbitrary AML hardware regions and unsupported chipsets
      remain denied.
- [x] Resolve nested DMAR subtree scopes and select the closest matching
      bridge on the PCI provider's validated requester path.
- [x] Support conventional PCI bridge requester aliases, x2APIC and safe
      reuse of retired remapping handles. Conventional endpoints directly
      below validated PCIe-to-PCI bridges use a one-bus IRTE source range;
      unsupported topologies fail closed. x2APIC uses EIME with full 32-bit
      destinations and requires ECAP EIM. Retired IRTE indices are recycled
      only on the PCI provider's authenticated source-quiescence proof; an
      unproven release remains permanently invalid. DMA translation remains
      separate; see `docs/VIRTUAL-DEVICES.md`.
- [x] Reproduce intermittent launchd EIO with the full VirtIO device set and
      use the added diagnostics to identify and fix its root cause. The hold
      regression reproduced EIO after ext4 readiness; stage tracing identified
      PID 1 namei returning EIO before Mach-O loading, and ext4 inode/vnode
      creation diagnostics pinned it to inode 33 (valid mode 0100755) rejected
      as `VNON`. Kexts were built without `-mno-red-zone`, so an interrupt
      handler clobbered the leaf function's red-zone local on the kernel
      stack. All kexts now compile with `-mno-red-zone`; the full VirtIO set
      with the VT-d/link fixture boots cleanly.
- [x] Publish VirtIO block media via IOStorageFamily `IOMedia` and verify an
      ext2 data disk mount, read, write, flush and persistence in QEMU.
- [x] Attach VirtIO Ethernet as a BSD `ifnet`; QEMU verifies ARP resolution
      and 24 userspace UDP round trips through both split rings.
- [x] Add VirtIO reset recovery, error injection, link-change events and
      multi-queue networking; test both TAP and framed-socket backends. QEMU
      verified block and network reset/recovery, two queue pairs, link down/up,
      24 TAP UDP echoes and 24 framed-socket UDP round trips.
- [x] Publish the VirtIO GPU scanout as the `PearFramebuffer` display service
      with mode enumeration/switching, mapped pixel access and rect
      presentation; QEMU verifies a 1280x720 mode switch and its pixels.
- [x] Mirror the kernel console (kernel log, panics and the BSD console tty, so
      the shell) onto the VirtIO GPU scanout through the kernel video console;
      QEMU verifies text before and after the shell prompt.
- [x] Add a userspace `PearFramebuffer` IOUserClient and C client API for the
      pearOS display server: mode queries/changes, generation-safe writable
      mapping and rectangle presentation. Keep it distinct from Apple's
      IOGraphicsFamily ABI.
- [x] Complete the userspace client QEMU regression on a staged Darwin
      userland; verify mode switching, mapping and the presented scanout marker.
- [x] Verify the default standard VGA GOP text console end to end in QEMU:
      buffered kernel messages, subsequent console output, and shell prompt
      visible in QMP screendumps, with serial input still working. The shell
      tests recognize glyphs from the pinned XNU ISO font.
- [x] Extend the QEMU standard VGA driver with the `PearVGAFramebuffer`
      display-service contract and privileged user client; the userspace
      framebuffer client falls back to it only when VirtIO's `PearFramebuffer`
      is absent. The latest VGA-only ISO passed desktop startup, mapping,
      presentation, and separate QMP wallpaper and immediate client-marker
      screenshots.
- [x] Add a VMware SVGA II (`15ad:0405`) GOP scanout path using validated PCI
      BAR metadata, SVGA-II v2 negotiation, checked geometry/offsets, and the
      shared VGA framebuffer user-client ABI and BAR2 update FIFO. The QEMU
      emulated ISO regression passes; physical VMware validation remains
      deferred.
- [x] Add RAMFB support through `fw_cfg` and its DMA setup; QEMU verifies the
      published scanout pixels.
- [x] Verify the default ACPI-gated PS/2 keyboard on the QEMU console,
      including shell editing, modifiers and coexistence with serial input.
      QMP tests cover real key events, Backspace, Left, Delete, Ctrl-U,
      Ctrl-C, Caps Lock and history. The console-shell launcher establishes
      a controlling tty for Bash, and inputrc maps PC editing keys.
- [x] Route PC keyboard IRQ1 through IOAPIC and buffer scan codes for the
      console thread; retain bounded polling and UART fallback.
- [x] Add PS/2 mouse packets, buttons and wheel negotiation; publish normalized
      events through the bounded kernel HID stream and read-only IOUserClient.
- [x] Add VirtIO input event-queue support for keyboards, relative mice and
      absolute pointers; route keyboard events through the console poll thread.
      QEMU verifies shell input with i8042 disabled, relative mouse events and
      absolute tablet event delivery.
- [x] Implement the base pearOS desktop shell with the upstream Dock, Finder,
      Terminal and menu bar, plus the bundled wallpaper. QEMU verifies Dock
      launching, visible upright Terminal output/PTY input, Finder artwork,
      menu-bar text and clock, WindowServer drawing, AppKit and QuartzCore.
      The desktop regression asserts exclusive File/Edit switching and
      dismissal, focused traffic lights, minimized-window restoration, Calculator
      startup, and artwork for all seven pinned icons. The latest local fresh-ISO
      regression passes all six behaviors, including Console's two-pane scanout.
      The previous CI failure screenshot showed Console visible despite its
      missing post-order log marker; the regression now checks the actual
      scanout. ISO CI uses a separate Dock fixture for the pinned-app checks
      because the production layout changed. WindowServer/AppKit pixel
      checks run before opening foreground test apps so their scanout
      assertions remain unobstructed.
      A 1280×720 QEMU retest verified scrollable Finder dropdowns above
      the Dock and multiple Open With handlers on hover.
- [ ] Integrate and runtime-validate Control Center and Spotlight in the desktop
      session. The fresh-ISO local desktop regression separately verifies Dock
      startup/crash assertions and pinned launches for TextEdit, Activity
      Monitor, Console and Script Editor. Spotlight now starts with the session
       and displays indexed applications. A two-vCPU ISO boot displayed a
       complete Notes query and results, and published all 139 Apps icons;
       Selective workspace icon decoding reduced Apps startup to about 25 s;
       expanded-search rasterization remains slow under TCG.
       Control Center remains unintegrated.
- [ ] Connect InputMethodKit's in-process controllers to desktop text clients
      across processes and verify AinuIM marked text, editing and commit in QEMU.
- [ ] Validate the staged PureDarwin Carbon/HIToolbox keyboard-layout subset
      with the pearOS input path; its fixed layouts do not discover input methods.
- [ ] Expand the Automator subset beyond loss-preserving observed workflow
      plist handling: action loading/execution and editing connected workflows
      are explicitly unsupported.
- [ ] Add a real MapKit data provider and rendering/interaction; the current
      view retains validated coordinate state and remains transparent without
      map data.
- [x] Dock Liquid Glass (`Solarium`) on XNU. QEMU verified the upstream
       backdrop, SDF shape and glass filter inputs in WindowServer, with
       independent Dock and wallpaper contexts. Wallpaper pixels are retained
       and referenced by ID in later commits; unchanged trees are not sent at
       every transaction flush. QEMU pointer movement over Dock did not add a
       context commit or paint.
- [x] Port PureDarwin `NSGlassEffectView` to WindowServer glass slots in the
       open AppKit backend. A fresh-ISO QEMU launch of Screenshot UI verified
       slot geometry (550×50, radius 25) and a PPM capture showed the live
       rounded backdrop under the toolbar; child controls remain above it.
- [ ] Extend Solarium to other desktop surfaces and support additional
       QuartzCore layer types, masks and SDF effects. The AppKit bridge and
       Dock are covered, but Control Center is not integrated and the strict
       QuartzCore encoder intentionally rejects unsupported state.
- [ ] Installer and first-boot experience (auto-login for the VM image).

## Phase 5 — Quality, CI and release

- [x] Configure a full XNU/Darwin bootable ISO build on main and manual
      dispatch, with QEMU payload testing and Actions artifact upload only.
      Hosted builds, non-VT-d boot/input/AML coverage and both VT-d KVM test
      paths pass. KVM exposed the AMD host's `AuthenticAMD` vendor to QEMU's
      Haswell guest, so the Intel-only regression now explicitly identifies
      that guest as `GenuineIntel`. The PCI kmod also deferred route preflight,
      GSI reservation and nub publication until the platform expert's IOAPIC
      and VT-d initialization completed; SCI/GPE hotplug, remapped VirtIO
      MSI-X, the EDU generic-INTx lifetime test and the Darwin shell now pass.

- [x] Add the desktop-shell smoke test to the existing userspace → kernel →
      QEMU pipeline. When the open Darwin userland is available, CI builds the
      desktop and verifies Dock/Finder, wallpaper, menu bar, Terminal text and
      input, WindowServer, AppKit and QuartzCore; it uploads the QEMU screenshot.
      The GPU test isolates QMP sockets and default screenshot names per run;
      this removes host resource collisions but does not fix guest startup stalls.
- [ ] Reproducible-build verification in CI.
- [ ] Publish versioned QEMU images and a kernel/kext kit.
- [ ] Document a hardware bring-up guide (Apple Silicon and non-Apple arm64).
- [ ] Website and release notes at pearos.xyz.
- [ ] Security policy and update mechanism.

---

## Deferred — physical hardware required

These validation tasks are intentionally deferred until suitable physical
hardware is available. They do not block the QEMU and host-testable work.
Offline firmware replay does not establish live hardware correctness.

- [ ] Boot and validate live physical ACPI firmware, including nonzero PCI
      segments and multiple VT-d remapping units.
- [ ] Validate exclusive EC ownership and native EC/SMBus transactions on
      physical hardware, including interrupt/query delivery and arbitration.
- [ ] Verify physical interrupt remapping, source identities and vector
      reclamation on supported hardware.
- [ ] Validate VMware SVGA-II scanout, FIFO update delivery and mode behavior
      on physical VMware hardware; QEMU `vmware-svga` is the emulated coverage.

## Deferred — AMD x86_64 CPU support

- [ ] Audit XNU's Intel-only CPU checks and vendor-specific x86 initialization;
      define the AMD families and CPU features supported by pearOS before
      changing the current fail-fast behavior.
- [ ] Implement AMD CPUID family/model identification and safe feature,
      cache/topology, and MSR initialization for the selected AMD CPUs.
- [ ] Add QEMU/KVM regressions for AMD CPUID identities and boot paths without
      spoofing the guest vendor as Intel.
- [ ] Validate boot, interrupt routing, power management, and device operation
      on physical AMD hardware; QEMU coverage alone does not establish hardware
      compatibility.

## Current blockers / notes

- **Build resources:** the kernel build is CPU- and memory-bound. Use
  `JOBS=$(nproc)` on a normal machine; CI should do the heavy builds.
- **No Apple SDK:** the kernel path must use generated headers (`installhdrs`),
  a fakeroot, and the host-compat shims. No Xcode/KDK.
- **No root needed:** `scripts/install-deps-debian.sh` uses sudo when present;
  the autotools fallback builds into `.toolchain/host-tools` without root.
- **Fork:** the `xnu` submodule tracks the pearOS fork
  (`git@github.com:Deadly-Signal/xnu.git`, branch `pearos`, based on tag
  `xnu-12377.121.6`). Kernel changes are commits there, not local patches.
- **LTO:** `ld64` from cctools-port aborts on the pre-LTO link
  (`reference to symbol (which has not been assigned an address) _strnlen`).
  Build with `BUILD_LTO=0` until the LTO path is fixed or the kernel is linked
  without the `PRE_LTO` step.
- **Firehose:** `libfirehose_kernel.a` is built from libdispatch sources by
  `scripts/build-libfirehose.sh`. `-lcc_kext` is still resolved from the
  compiler's own runtime (profile instrumentation); it links only when LTO is
  enabled.
- **QEMU acceleration:** use KVM for x86_64 guests where the host and runner
  expose it; TCG remains the portable fallback. Desktop responsiveness under
  two-vCPU TCG remains a work in progress; see `BUGLIST.md`.
- **GUI is the hard part:** WindowServer/SkyLight, PearFramebuffer/PearHID,
  and the staged AppKit/QuartzCore smoke path pass the QEMU pixel/input
  regression with the source-built Onyx2D/CoreGraphics pair. The verified path
  is a functional subset, not full API coverage or a complete desktop session.
  See
  `docs/DARWIN-DESKTOP.md`.
