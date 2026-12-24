# Building

End-to-end build on a Linux x86_64 host, from an empty checkout to an x86_64
Mach-O kernel. The rationale and references are in
[KERNEL-BUILD-LINUX.md](KERNEL-BUILD-LINUX.md); the evidence for each step is in
[BUILD-LOG.md](BUILD-LOG.md).

Everything is built under `build/`, `.cache/` and `.toolchain/`, all
git-ignored. No Apple SDK or KDK is used.

The initial host-side package archive and repository index tools are described
in [PACKAGES.md](PACKAGES.md).

## 0. Host packages

```sh
./scripts/install-deps-debian.sh     # needs sudo
# or, without root:
./scripts/check-host.sh --kernel
```

`clang`, `git`, `make`, `cmake`, `flex`, `bison`, `pkg-config`, `perl`, `m4`,
`curl` and `tar` are enough for the kernel path. `autoconf`/`automake` are
built into `.toolchain/host-tools` if missing.

For the full userland, install `clang-19` or newer alongside the default
compiler. The build probes Darwin Objective-C++ support before fetching
dependencies. To select a compiler explicitly, run `export DARWIN_CC=clang-19`.
The pinned PureDarwin libc++ headers require `__builtin_clzg` and
`__builtin_ctzg`, which Clang 18 lacks.

## 1. Toolchain

```sh
./scripts/bootstrap-xnu-toolchain.sh --jobs 2
```

This clones the pinned `xnu-linux-toolchain` into `.cache/xnu-linux-toolchain`,
applies `patches/xnu-linux-toolchain/*.patch`, and installs MIG, cctools `ld64`,
libdispatch, host-compat headers and the shims into `.toolchain/xnu-linux`.

Check it:

```sh
source scripts/xnu-env.sh
migcom -version
ld -v
```

## 2. Kernel patches

The submodule is pinned to Apple's `xnu-12377.121.6`. Apply the tracked series
to the submodule working tree:

```sh
for p in "$PWD"/patches/xnu/0*.patch; do
    git -C xnu apply "$p" || break
done
```

All five apply cleanly in order.

## 3. Fakeroot and libfirehose

```sh
./scripts/stage-xnu-fakeroot.sh --jobs 2
```

This builds Apple's pinned `AvailabilityVersions`, stages the TrustCache and
KDK-shim headers, generates the pthread typedef headers, and runs
`make installhdrs` to stage Mach headers and MIG definitions. It then builds
`libfirehose_kernel.a` against those files. Re-run it after changing header lists.

Resulting layout:

```
build/xnu/fakeroot/
├── usr/local/include/                                    XNU public headers
│   ├── TrustCache/                                       from third_party/trustcache
│   ├── CoreEntitlements/V2/                              shims
│   ├── CodeSignature/                                    shims
│   └── os/                                               libdispatch + shims
├── usr/local/libexec/availability.pl
├── usr/local/lib/kernel/libfirehose_kernel.a
└── System/Library/Frameworks/Kernel.framework/Versions/A/PrivateHeaders/
```

## 4. Kernel

The kernel links a freestanding Rust AML interpreter. Install the sources
for `core` and `alloc` before running the wrapper:

```sh
rustup toolchain install nightly --profile minimal --component rust-src
./scripts/build-xnu.sh --jobs 2
```

The wrapper builds `src/kernel/aml` with the Mach-O soft-float kernel target
(no red zone or SIMD), then passes its archive to XNU. To rerun just the
kernel make step after building that archive:

```sh
cd xnu
source ../scripts/xnu-env.sh
export OBJROOT=$PWD/../build/xnu/obj \
       SYMROOT=$PWD/../build/xnu/sym \
       DSTROOT=$PWD/../build/xnu/fakeroot
make -j2 build \
    PEAR_AML_ARCHIVE="$PWD/../build/kernel-aml/x86_64-pear-kernel/release/libpear_aml.a" \
    ARCH_CONFIGS=X86_64 KERNEL_CONFIGS=DEVELOPMENT \
    MACHINE_CONFIGS=NONE \
    ARCH_STRING_FOR_CURRENT_MACHINE_CONFIG=x86_64 \
    BUILD_WERROR=0 BUILD_LTO=0 \
    RC_DARWIN_KERNEL_VERSION=12377.121.6 \
    MAKEJOBS=-j2
```

`BUILD_LTO=0` is required: the cctools-port `ld64` pre-LTO link cannot assign
addresses to bitcode symbols. `MACHINE_CONFIGS=NONE` is the generic PC
configuration. `scripts/build-xnu.sh --release` selects `RELEASE`.

The link output is `build/xnu/obj/DEVELOPMENT_X86_64/kernel.development`
(after strip), with the unstripped Mach-O next to it.

## 5. Verify

```sh
file build/xnu/obj/DEVELOPMENT_X86_64/kernel.development*
otool -l build/xnu/obj/DEVELOPMENT_X86_64/kernel.development | grep -A2 'segname __TEXT'
```

Expect `Mach-O 64-bit x86_64` and `__TEXT vmaddr 0xffffff8000200000`.

## 6. Kexts and root image

Build the booter kexts against the kernel from step 4. The MSI-X transport
needs the matching `PearPlatformExpert` external-interrupt dispatcher:

```sh
./scripts/build-kexts.sh --force
```

This produces `PearPCIScan`, `PearVirtIO` (network and storage),
`PearVirtIOGpu`, VGA and RAMFB bundles alongside `build/kexts/PearBootStub.kext`,
`build/kexts/IOStorageFamily.kext` (vendored Apple storage family) and
`build/kexts/ext4.kext` (vendored PureDarwin ext4). Each is an
`MH_KEXT_BUNDLE` whose undefined symbols KXLD resolves against the running
kernel. The GOP text-console mirror and display ownership query require the
matching pinned XNU commit; rebuild the kernel and all kexts before embedding
an updated loader. The IOStorageFamily `Info.plist` is unifdef'd and gets the pearOS
`PearIOStorageBootstrap` anchor at build time; the vendored sources are not
edited. Requires the kernel build (step 4) for `EXPORT_HDRS`.

Separate `--only` invocations for different bundles can run concurrently.
Each uses private temporary sources and objects and checks for `_kmod_info`
before reporting success. Wait for all builds before embedding the bundles.

The bootstrap root image defaults to 128 MiB. The complete staged userland is
larger; size its image from the verified staging tree so additional frameworks
and their runtime dependencies fit:

```sh
USERLAND_BIN="$PWD/build/pearos-userland/bootstrap/bin" \
ROOTFS_SIZE_MB=auto \
ROOTFS_STAGE_DIR="$PWD/build/pearos-userland/stage" \
    ./scripts/build-rootfs.sh --force
./scripts/stage-pearos-userland-image.sh \
    --tree "$PWD/build/pearos-userland/stage" \
    --image "$PWD/build/kexts/ramdisk.ext4"
```

`scripts/build-rootfs.sh` builds `build/kexts/ramdisk.ext4` with `mkfs.ext2` and
populates the Darwin directory tree with `debugfs`.

## 7. pearBoot UEFI loader

The loader is a cargo subproject under `src/pearboot`; see
[PEARBOOT.md](PEARBOOT.md) for the design. It embeds the kernel Mach-O and the
kext bundles from step 6, so build those first.

Add the UEFI target to the nightly Rust installation from step 4:

```sh
rustup target add --toolchain nightly x86_64-unknown-uefi
```

The other Rust userspace programs still use stable. pearBoot's crate and
transitive dependency versions are pinned by Cargo.lock.

Test the pure core and build the loader:

```sh
./scripts/test-pearboot.sh
cargo +nightly test --locked --manifest-path src/pearboot/Cargo.toml \
    --target x86_64-unknown-linux-gnu --features aml
./scripts/build-pearboot.sh
```

`scripts/build-pearboot.sh` writes `build/pearboot/pearboot.efi`. Rebuild the ISO
after changing the kernel, loader or display drivers:

```sh
./scripts/build-pearos-iso.py
```

To validate the text console on the bootstrap root image, run
`./scripts/test-shell-qemu.sh`. On a staged Darwin userland image, pass the
bootable ISO to the shell and display tests to exercise primary VGA and
VirtIO-only displays respectively:

```sh
PEAROS_ISO="$PWD/build/pearos-x86_64.iso" \
    ./scripts/test-darwin-shell-qemu.sh --timeout 240
PEAROS_ISO="$PWD/build/pearos-x86_64.iso" \
    ./scripts/test-virtio-gpu-qemu.sh --timeout 240
```

Test the PC keyboard's shared kernel decoder through Meson (with the XNU
submodule checked out), then boot the real Darwin image and inject keyboard
events over QMP:

```sh
meson setup build-keymap
meson test -C build-keymap ps2-keymap --print-errorlogs
python3 scripts/test-ps2-keyboard-qemu.py
python3 scripts/test-ps2-keyboard-qemu.py --serial-only
```

Build the Darwin framebuffer client after the XNU cross-toolchain and fakeroot
are available. This generates the narrow client MIG stubs from the pinned XNU
`device.defs`, then builds a static client library and Mach-O QEMU regression
executable. When the PureDarwin runtime is staged, the VirtIO-only QEMU test
launches the executable from the shell and verifies its visible scanout marker:

```sh
./scripts/build-pearframebuffer-client.sh --force
PEAROS_ISO="$PWD/build/pearos-x86_64.iso" \
    ./scripts/test-virtio-gpu-qemu.sh --timeout 240
```

The QEMU VT-d interrupt-remapping tests use `eim=on`, which QEMU requires to
run with KVM and `kernel-irqchip=split`. They are skipped by CI runners that do
not expose an accessible `/dev/kvm`; the scripts report this prerequisite
directly when `--vtd` is requested.

Test the direct AML resource fallback with a staged Darwin image, including
PCI bridge traversal, BAR mapping, MSI-X, VirtIO network/block/GPU and VGA:

```sh
PEARBOOT_FEATURES=force-aml ./scripts/build-pearboot.sh \
    --output build/pearboot/pearboot-aml.efi
PEARBOOT_EFI="$PWD/build/pearboot/pearboot-aml.efi" \
    ./scripts/test-darwin-shell-qemu.sh --pci-only --root-source aml
PEARBOOT_EFI="$PWD/build/pearboot/pearboot.efi" \
    ./scripts/test-darwin-shell-qemu.sh --pci-only --root-source uefi
```

The forced image is for tests; the ordinary build prefers UEFI Configuration()
and falls back to direct AML only when that snapshot is unavailable or invalid.
To test additional PCI roots and shared INTx (MSI-X disabled), use:

```sh
PEARBOOT_EFI="$PWD/build/pearboot/pearboot-aml.efi" \
    ./scripts/test-darwin-shell-qemu.sh --pci-only --multi-root --root-source aml
PEARBOOT_EFI="$PWD/build/pearboot/pearboot-aml.efi" \
    ./scripts/test-darwin-shell-qemu.sh --intx --root-source aml --timeout 180
PEARBOOT_FEATURES=intx-routes ./scripts/build-pearboot.sh \
    --output build/pearboot/pearboot-intx-auto.efi
```

The last build prefers UEFI resource windows but also evaluates AML interrupt
routes, accepting them only when the root topology matches. The regular
`efi` build does not opt into this extra evaluation.

To test a generic PCI interrupt filter (QEMU EDU shares the GPU's INTx
line), and fixed-event SCI and keyboard interrupt delivery:

```sh
./scripts/build-kexts.sh --only PearPCIIRQTest
PEARBOOT_FEATURES=force-aml,pci-irq-test ./scripts/build-pearboot.sh \
    --output build/pearboot/pearboot-generic-irq-test.efi
PEARBOOT_EFI="$PWD/build/pearboot/pearboot-generic-irq-test.efi" \
    ./scripts/test-darwin-shell-qemu.sh --intx --generic-intx --root-source aml
PEARBOOT_FEATURES=force-aml,fixed-sci ./scripts/build-pearboot.sh \
    --output build/pearboot/pearboot-fixed-sci.efi
./scripts/build-pearos-iso.py --efi build/pearboot/pearboot-fixed-sci.efi \
    --output build/pearos-fixed-sci.iso
python3 scripts/test-ps2-keyboard-qemu.py \
    --iso build/pearos-fixed-sci.iso --require-irq --fixed-sci
```

The SCI test acknowledges two QMP power-button events; it deliberately does
not shut down the guest. The test kext is excluded from normal images.

For the q35 resident interpreter, build the kernel from step 4, stage the
Darwin shell ramdisk, then enable the AML handoff and run the GPE test:

```sh
PEARBOOT_FEATURES=aml-runtime,intx-routes ./scripts/build-pearboot.sh \
    --output build/pearboot/pearboot-runtime.efi
./scripts/test-aml-runtime-qemu.sh --efi build/pearboot/pearboot-runtime.efi
```

QMP adds two endpoints on a conventional PCI bridge. The test requires a
distinct firmware Device Check notification for each, plus fixed SCI delivery.

The experimental EC owner can be compiled into the resident runtime with
`PEARBOOT_FEATURES=force-aml,acpi-ec` and checked with the same QEMU test.
QEMU q35 has no supported EC; this checks the no-controller path and existing
SCI/hotplug regressions. Host tests exercise actual EC command sequences via
mock I/O. Do not enable the experimental feature on production hardware
until exclusive ownership and firmware resource arbitration are validated.

The interrupt-only VT-d mode is experimental and opt-in. Rebuild XNU and
PearPCIScan together, then test on the emulated Intel remapper:

```sh
PEARBOOT_FEATURES=force-aml,vtd-remap ./scripts/build-pearboot.sh \
    --output build/pearboot/pearboot-vtd.efi
./scripts/test-aml-runtime-qemu.sh --efi build/pearboot/pearboot-vtd.efi --vtd
PEARBOOT_EFI="$PWD/build/pearboot/pearboot-vtd.efi" \
    ./scripts/test-darwin-shell-qemu.sh --vtd --pci-only --root-source aml
```

Both runners add QEMU's
`intel-iommu,intremap=on,dma-translation=off,eim=on`; `eim=on` is required
because XNU enables x2APIC under the emulated VMM, and the IRTE/IRTA mode
must match. The first checks real remapped SCI delivery; the second requires
remappable MSI-X messages and VirtIO queue completions. The kernel enables
extended interrupt mode when its local APIC is x2APIC, requiring ECAP EIM;
validated PCIe-to-PCI bridge aliases use a one-bus IRTE source range.
Retired IRTE indices are recycled only after authenticated PCI source
quiescence; an unproven release keeps the handle permanently invalid. To
exercise vector retirement and reclamation with 96 separate EDU interrupt
registrations, build the optional test kext and loader:

```sh
./scripts/build-kexts.sh --only PearPCIIRQTest
PEARBOOT_FEATURES=force-aml,vtd-remap,aml-link-test ./scripts/build-pearboot.sh \
    --output build/pearboot/pearboot-vtd-reuse.efi
PEARBOOT_EFI="$PWD/build/pearboot/pearboot-vtd-reuse.efi" \
    ./scripts/test-darwin-shell-qemu.sh --vtd --generic-intx --link-fixture --pci-only --root-source aml
```

The link fixture additionally requires verified pre-publication PCI source
masking and tests isolated AML link methods through the real kernel IRQ
hold/rollback boundary. It also runs the real Q35 `LNKE`/`LNKF` methods
against ICH9 PIRQ E/F, checks both AML `_CRS` and PCI byte readback, and
requires exact restoration before APIC route reservation. Rebuild XNU
and `PearPCIScan` together before building the EFI image.
Keep VirtIO on MSI-X for this test so EDU releases its own route. The
versioned firmware handoff supports multiple domains; QEMU still tests a
single live unit. This does not enable DMA translation or claim physical
platform support.

For the separate Q35 APIC link transaction regression, compile the EDU test
kext and use an EFI built with the guest APIC-link transaction support and
forced AML discovery:

```sh
./scripts/build-kexts.sh --only PearPCIIRQTest
PEARBOOT_FEATURES=q35-apic-link-test ./scripts/build-pearboot.sh \
    --output build/pearboot/pearboot-apic-link-test.efi
PEARBOOT_EFI="$PWD/build/pearboot/pearboot-apic-link-test.efi" \
    ./scripts/test-darwin-shell-qemu.sh --apic-link-fixture --pci-only --root-source aml
```

This mode requires `iasl`, injects `tests/qemu/q35-apic-links.asl` and adds
two EDU devices at 00:1c.0 and 00:1d.0. The SSDT replaces the APIC `_PRT`,
so VirtIO must use MSI-X. The test requires the committed routes to be GSI 18
and 17 respectively, a verified failed-batch rollback, and both EDU interrupt
lifetime tests to complete. The dedicated EFI embeds the required
`pear_q35_apic_link_test=1` and `pear_q35_link_inject=1` boot arguments. It is
an emulated test topology, not a firmware table for real hardware.

The forced-AML regression can additionally inject self-checking ACPI tables
with `--aml-fixtures` to exercise the real firmware catalog and definition
block loading, without installing an ASL compiler:
```sh
PEARBOOT_EFI="$PWD/build/pearboot/pearboot-generic-irq-test.efi" \
    ./scripts/test-darwin-shell-qemu.sh --aml-fixtures --intx --generic-intx --root-source aml
```
See [QEMU.md](QEMU.md) for the visible window command.

To build the loader
through the main meson project instead:

```sh
meson setup build -Dpearboot=true \
    -Dpearboot_kernel=$PWD/build/xnu/obj/DEVELOPMENT_X86_64/kernel.development
meson compile -C build
```

`pearboot` defaults to `false`, so the normal userspace build does not require
Rust.

The pure core can also be checked by hand:

```sh
cd src/pearboot
cargo test --target x86_64-unknown-linux-gnu
```

`tests/real_kernel.rs` validates the plan against the built kernel and skips
when the artifact is absent.

## Build and stage the complete pearOS userland

With the pinned pearOS-bsd projects checked out and the PureDarwin outputs
available, build every supported daemon, framework, service, and app, then
verify and stage the result without booting an image:

```sh
./scripts/build-pearos-userland.sh
```

The script resolves or fetches the PureDarwin package manifest from the signed
OSS cache mirror first, then the official Nix and PureDarwin Hydra caches,
building only outputs not available there. It then builds the
bootstrap tools, pearOS daemons, display stack, frameworks, services and
upstream app inventory in dependency order, verifies x86_64 Mach-O symbols and
entry points, stages the deployable tree, verifies the staged binaries, and
resolves their Mach-O load commands against that tree.
It also builds pearOS-bsd LaunchServices' `opentool` and stages the client as
`/usr/bin/open`, so command-line application launches use the same
LaunchServices service as Finder and Dock launches.
When staging is enabled, one combined symbol pass checks build outputs and the
staged tree; the independent staged dependency-closure check runs alongside it.
`--no-stage` runs only the build-output symbol check and skips filesystem staging.
`./scripts/build-pearos-userland.sh --from-source` additionally rebuilds every
listed PureDarwin output and compares it with an existing pinned reference;
this is an opt-in, potentially hours-long source audit.
It selects PureDarwin's `apple-sdk-xcode` SDK variant, which removes the
upstream RISC-V target from TAPI stubs unsupported by the x86_64 host linker.
The fetched Security.framework runtime is staged with its public dependencies
for Keychain Access and other Security clients.
Add Printer's compile-time CUPS headers come from the pinned pearOS SDK's
provenance-tracked Apple CUPS headers; its Mach-O link uses PureDarwin's open
`libcups` from the app-framework package.
Carbon and its nested HIToolbox come from PureDarwin's source-built package.
Its text-input-source implementation currently covers three fixed keyboard
layouts; input-method discovery and cross-process composition remain unverified.
`scripts/build-pearos-frameworks.sh` builds open Automator and MapKit framework
subsets after AppKit. Automator preserves observed workflow plist fields and
unresolved actions, but refuses edits that would invalidate nonempty connector
graphs and does not execute actions. MapKit stores and validates coordinate
state but draws no map because no map-data provider is configured. Their
cross-compiled runtime tests run as part of the desktop ISO regression; these
subsets are not full Apple framework implementations.

Before building the app inventory, `app-framework-audit.log` lists each
manifest's declared framework and any x86-64 Mach-O provider found in the
build and PureDarwin outputs. This diagnostic does not check nested bundles,
symbols, implementation completeness or runtime behavior; the build and
staged dependency checks remain mandatory.

The app builder compiles InputMethodKit against the pearOS SDK before linking
AinuIM. To rebuild just this pair with the toolchain variables set, run
`scripts/build-pearos-apps.sh --only ainuim`. Staging installs AinuIM under
`/System/Library/Input Methods` and verifies both framework class exports.

For a Security source reproducibility audit, apply the generator ordering
patch in a detached worktree so the normal cache lookup keeps its pinned hash:

```sh
audit=$(mktemp -d)
git -C third_party/PureDarwin worktree add --detach "$audit/pd" HEAD
git -C "$audit/pd" apply "$PWD/patches/puredarwin/0002-deterministic-security.patch"
PEAROS_PD_FLAKE="$audit/pd" ./scripts/build-pearos-userland.sh --from-source
git -C third_party/PureDarwin worktree remove --force "$audit/pd"
rmdir "$audit"
```

The runtime manifest includes the audio/video, IOSurface, OpenGL, Mesa, LLVM,
and virgl-shim outputs required by the transitive load-command closure. Staging
copies only frameworks and dylibs reached from the finished binaries, rather
than every SDK compatibility stub or every Mesa driver. The LaunchServices
support library weak-links AppServerSupport and
BackgroundTaskManagement: PureDarwin supplies their SDK declarations, but this
build does not redistribute Apple private-framework binaries. The dependency
verifier permits these explicitly weak loads and fails on unresolved strong
loads.

Use `./scripts/build-pearos-userland.sh --inventory` to review app recipe coverage
without compiling. App builds use a private source copy and the shared open-SDK
compatibility overlay at `scripts/lib/compat/Cocoa/Cocoa.h`; upstream
submodules are not edited. Logs are written outside the repository (default
`$TMPDIR/pearos-userland`), and outputs are under `build/pearos-userland`.
Before compiling clients, the unified build reapplies the tracked Foundation KVC
and `NSNumberFormatter` rounding patches to the pinned PureDarwin derivation,
rebuilds the shared provider, and updates its rooted store path in
`build/darwin-pd/store-paths.env`. Neither this command nor its staging verifier
runs QEMU.

## CI bootable ISO

The **Bootable x86_64 ISO** workflow runs on pushes to main and manual
dispatches. It checks out the pinned XNU submodule, builds the cross-toolchain,
kernel, kexts and Darwin root filesystem. Both ISO workflows run
`bash scripts/build-iso-userland.sh` after building the kexts. This fetches
the pinned runtime, builds and verifies the complete pearOS-bsd app inventory
and userland, then installs the staged tree over the bootstrap tools on an
auto-sized root image. A failed fetch, build, verification or install stops
packaging; neither workflow publishes a bootstrap-only ISO.
The bootable workflow embeds the result in pearBoot, packages a UEFI ISO, and tests
the loader payload in QEMU. After a successful test,
download the `pearos-x86_64-uefi` artifact (ISO and SHA-256 checksum) from the
Actions run. The lightweight CI workflow separately checks ISO packaging with
a placeholder loader; that image is not a bootable OS and is not distributed.
Neither workflow creates a GitHub release automatically.

The bootable workflow enables `PEAROS_XPC_COPY_QEMU_TEST=1` for its ISO build
and Darwin shell regression. That opt-in stages the XPC copy test, checks its
two-level binding (and the `distnoted`/`lsd-stub` bindings) against the
designated provider, then requires the guest to print `xpc-copy: PASS` and exit
successfully. The test is off by default for local ISO builds.

The **Manual Build ISO** workflow runs only on manual dispatch and performs the
same full kernel, kext, userland and ISO build without the automatic QEMU test
suite. It defaults to the `blacksmith-2vcpu-ubuntu-2604` Blacksmith runner and
offers `ubuntu-24.04` as the GitHub-hosted fallback (plus larger Blacksmith
sizes). It uploads the `pearos-x86_64-uefi` artifact and has opt-in
`create_tag` and `create_release` inputs (both off by default; the release
requires an existing tag, created by `create_tag` or supplied as `tag_name`).

The **Darwin userland from source** workflow builds pearOS-bsd sources against
cached PureDarwin dependencies by default and uploads the staged pearOS tree.
Its manual `rebuild_puredarwin` input opts into rebuilding and uploading
PureDarwin runtime outputs too.

## Clean rebuild

```sh
rm -rf build/xnu build/kexts
```

Then repeat from step 3. Step 1 only needs to be repeated if the toolchain or
its patches change.
