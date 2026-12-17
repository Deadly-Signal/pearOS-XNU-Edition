# Darwin desktop bring-up

## Current desktop

The initial desktop session uses the pinned, open pearOS BSD applications:
Dock, Finder, Terminal and TopBar. The bundled image in `wallpapers/` is staged
as the desktop picture. Dock is the launchd-managed shell and wallpaper owner;
Finder provides the desktop process, and Terminal is launched from the Dock.
TextEdit is intentionally not in the initial app set.

The apps are built from [`pearOS-bsd/apps`](https://github.com/pearOS-bsd/apps)
in `third_party/pearOS-apps`, not reimplemented here.
`scripts/build-desktop-apps.sh` applies the tracked compatibility patches in a
temporary source tree and builds separate x86_64 Mach-O executables.
`scripts/build-desktop-icons.py` uses the pinned pearOS glyph renderer for
the split-face Finder artwork. Launchd runs TopBar for the clock alongside
the SkyLight application menu (WindowServer opset 26). Inter is the UI font;
DejaVu Sans Mono provides fixed-pitch Terminal cells.

The GUI stack uses the pinned
[`pearOS-bsd/WindowServer`](https://github.com/pearOS-bsd/WindowServer),
[`SkyLight`](https://github.com/pearOS-bsd/SkyLight),
[`QuartzCore`](https://github.com/pearOS-bsd/QuartzCore), and
[`AppKit`](https://github.com/pearOS-bsd/AppKit) projects, plus PureDarwin's
open-source framework sources/runtime. `scripts/build-windowserver.sh` builds
the software compositor with PearFramebuffer scanout and PearHID input
adapters.
`scripts/build-skylight-client.sh` builds the client framework. Since the
current QuartzCore does not provide the upstream `CAContext` presenter path,
the Dock compatibility patch renders its layer tree into the WindowServer
backing buffer and redraws after QuartzCore layer changes. AppKit and
CoreGraphics expose the tested open-backend subset; this is not full Apple API
coverage.

## Build and stage

Initialize the pinned sources, fetch the PureDarwin open-source SDK/userland,
and build the base userland and kernel payload as described in
[BUILDING.md](BUILDING.md) and [DARWIN-USERLAND.md](DARWIN-USERLAND.md). Then
build the desktop stack in dependency order. The Debian dependency installer
provides `fonts-inter` (default UI) and `fonts-dejavu-core` (fallback and
Terminal monospace). Other hosts can set `PEAROS_INTER_DIR`,
`PEAROS_INTER_LICENSE`, `PEAROS_DEJAVU_DIR` and `PEAROS_DEJAVU_LICENSE` for
the fonts and notices.

```sh
git submodule update --init --recursive
./scripts/fetch-puredarwin-userland.sh
./scripts/build-kexts.sh --force
./scripts/build-userland.sh
./scripts/build-rootfs.sh --force
./scripts/build-launchd.sh --force
./scripts/build-pearos-daemons.sh --force
./scripts/build-pearframebuffer-client.sh --force
./scripts/build-windowserver.sh --force

SDK_ROOT=$(nix build --no-link --print-out-paths \
  third_party/PureDarwin#legacyPackages.x86_64-linux.toolchain.apple-sdk | tail -1)
export PEAROS_DARWIN_SDK="$SDK_ROOT/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"
export PEAROS_BUILD_ONYX2D_FROM_SOURCE=1
export PEAROS_BUILD_COREGRAPHICS_FROM_SOURCE=1
./scripts/build-desktop-frameworks.sh

export PEAROS_ONYX2D_ROOT="$PWD/build/darwin/onyx2d-source"
export PEAROS_COREGRAPHICS_ROOT="$PWD/build/darwin/coregraphics-source"
./scripts/build-desktop-dependencies.sh
./scripts/build-desktop-apps.sh
./scripts/stage-darwin-userland.sh
PEARBOOT_FEATURES=intx-routes ./scripts/build-pearboot.sh
```

These scripts keep generated frameworks, apps, and root images under `build/`.
The AppKit/CoreGraphics/Onyx2D overlays are built from open-source sources,
not Apple binaries. See [LICENSING.md](LICENSING.md) for third-party notices
and the no-Apple-binaries policy.

## QEMU regression and screenshot

Run the complete GUI test against the freshly embedded userland:

```sh
PEAROS_APPKIT_QEMU_TEST=1 PEAROS_DESKTOP_QEMU_TEST=1 \
  scripts/test-virtio-gpu-qemu.sh --timeout 240
```

The test verifies WindowServer/SkyLight drawing and keyboard input, AppKit and
QuartzCore rendering/input, the Dock and Finder startup, the bundled wallpaper,
and a real Dock click that launches Terminal and sends keyboard input through
its PTY. It checks the application menus and clock, then waits for upright
shell output in the `-terminal.ppm` capture. Nested AppKit views reflect
their coordinates only when the parent and child have different orientations.
The test saves a desktop screenshot automatically to
`build/test-artifacts/desktop-qemu.ppm`; override this with
`PEAROS_DESKTOP_SCREENSHOT`. CI runs the same regression when the open Darwin
userland is available and uploads the screenshot and serial logs as artifacts.

WindowServer's launchd job owns the display only after its first scene is
presented; the QEMU check confirms that the kernel console marker is gone from
the wallpaper. The direct-client smoke test also exercises SkyLight connection,
window, bounds, level, ordering, and PearHID keyboard delivery. The desktop
test uses a 1024x768 VirtIO GPU mode.

## Scope and limits

This is the basic desktop session, not a complete pearOS release.
Control Center, Spotlight, TextEdit, broad application compatibility, login
experience, and physical-hardware validation remain future work. The first
WindowServer transport is the upstream Darwin stream-socket path, not native
Mach IPC; PearFramebuffer and PearHID are project-owned adapters, not Apple's
IOGraphicsFamily or IOHIDFamily.

AppKit, CoreGraphics, and Onyx2D currently implement the APIs exercised by the
desktop and GUI regression, not the full Apple frameworks or profile-accurate
color management. Compilation and QEMU success do not establish support for
untested classes, services, hardware, or applications.
