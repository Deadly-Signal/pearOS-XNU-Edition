# Darwin desktop bring-up

## Current desktop

The initial desktop session uses the pinned, open pearOS BSD applications:
Dock, Finder, Terminal and TopBar. The bundled image in `wallpapers/` is staged
as the desktop picture. Dock is the launchd-managed shell and wallpaper owner;
Finder provides the desktop process. Dock seeds its default pinned apps from
`scripts/lib/pearos-dock-default.plist`: Terminal, Calculator, TextEdit,
Activity Monitor, Console and Script Editor, with Finder added automatically.
Applications missing from disk are skipped when the default layout is seeded.

The apps are built from [`pearOS-bsd/apps`](https://github.com/pearOS-bsd/apps)
in `third_party/pearOS-apps`, not reimplemented here.
`scripts/build-pearos-userland.sh` uses the established desktop recipes for
Dock, Finder, Terminal and TopBar, then builds the remaining app inventory with
the upstream BSD recipes or each app's supported build entry point. It applies
tracked compatibility patches to private source copies and verifies the
resulting x86_64 Mach-O binaries before staging.

The pinned `dyld`, `open`, and `darwinator` repositories primarily provide the
FreeBSD compatibility path. XNU natively executes Mach-O and uses PureDarwin's
open-source dyld/libSystem runtime, so the FreeBSD `darwinator` kernel module,
`machrun`, and AppKit load-command patcher are not part of the XNU runtime
closure. IOKit, SDK, and CoreText sources remain build inputs where the
supported pearOS recipes require them.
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
`scripts/build-skylight-client.sh` builds the client framework. Dock binds
separate QuartzCore contexts to the bar and wallpaper windows. The bitmap
presenter is used only if context setup or binding fails. AppKit and
CoreGraphics expose the tested open-backend subset; this is not full Apple API
coverage. Staging replaces PureDarwin's cached `libCoreGraphicsObjC.dylib` with
the matching source-built compatibility library so desktop clients receive its
additional CoreGraphics APIs. The LaunchServices build also supplies the
bounded `xpc_copy` implementation needed for independent record snapshots,
because the pinned open `libxpc` declares but does not export that API.
`NSScreen` queries the primary display bounds from the open WindowServer backend,
so clients position windows against the active framebuffer rather than its
synthetic off-server fallback.
The `NSWindow.contentViewController` compatibility setter loads a controller's
view when it is installed and preserves the window's existing content size;
otherwise a newly created, lazy controller can leave the window's placeholder
view on screen. This path is covered by the Finder and Console startup checks.
The shared AppKit compatibility layer also supplies the open outline-view
data-source/expansion/selection path and lays out view-based outline cells;
the window API installs delegate-built toolbar items into a toolbar host over
full-size content, with item actions routed back through their targets. These
common APIs let Finder's sidebar and browser controls render without Finder-
specific code in the window server. Shared image-view drawing uses the image
cell's scaling/alignment settings, and outline hit-testing converts through
scroll-view bounds so sidebar selection remains correct after scrolling. Finder
also gives an empty Recents view an explicit message rather than leaving the
main browser pane indistinguishable from a failed draw. AppKit now links nested
views into the responder chain, forwards clicks from non-editable labels to
their parent controls, and converts between flipped and unflipped view
coordinates. The open backend serializes redraws per window because each window
shares one bitmap graphics context. A fresh QEMU ISO verified visible Recents
controls and empty state, sidebar navigation into populated folders, and Dock
reactivation without the earlier concurrent-draw crash.
Modal menu cleanup restores the previously key visible window before dispatching
an untargeted menu action. A fresh 1024×768 QEMU run verified Finder's
Window → Zoom transition to display bounds and restoration to its original frame.
The backend also preserves right-button mouse events and presents a view's
`menuForEvent:` result through the same AppKit popup path; QEMU verified the
Finder desktop context menu appears at the pointer.
The shared flipped-coordinate conversion also keeps Finder's drag-selection
marquee aligned with the absolute pointer from press through release.
Controls use that same view/window point conversion for mouse-up hit checks,
and backend key events pass through `NSApplication -sendEvent:` before
responder delivery. A fresh ISO verified Calculator's `2` button and keyboard
digit entry update its display.
Console uses XNU's `proc_kmsgbuf` history when the unified log tool is absent.
Start polls for changed snapshots without consuming the legacy log device.
Dock activation restores a retained primary window when no window is visible
and the delegate permits default reopening. During live lower-right resizing,
AppKit keeps the original WindowServer ID for pointer capture while replacing
the displayed surface. Button-up releases the hidden capture surface.

Dock Liquid Glass uses the upstream `DockView` tree. Build the desktop
frameworks before Dock, then stage the daemons and launchd jobs together.
`com.apple.CARenderServer` receives word-aligned `0x9c42` commits and grows
its receive buffer for inline images. WindowServer decodes `CABackdropLayer`,
`glassBackground` parameters and the `CASDFLayer` / `CASDFElementLayer` shape
and composites the live backdrop below the icons. QuartzCore sends top-down
BGRA pixels once, references retained images on subsequent commits and skips
unchanged contexts at transaction flush. Unsupported filters, masks and SDF
effect objects reject the commit.

For diagnostics, enable `CA_RENDER_DEBUG` on Dock and `WSD_CA_DEBUG` and
`WSD_GLASS_RECTS` on WindowServer in a staged image. A 1024×768 ISO boot
verified two bound contexts, a 473×70 glass rectangle at (276,693) with
radius 22, and one wallpaper-context paint during icon loading and Terminal
launch. The Dock sent icon additions as commits and reused retained image IDs
instead of retransmitting their pixels. Moving the pointer over the Dock caused
no additional context commit or WindowServer paint.

AppKit's PureDarwin `NSGlassEffectView` uses the open backend's native
WindowServer glass slots rather than a translucent imitation. AppKit publishes
each rounded rectangle in window coordinates, updates it after layout changes,
and leaves ordinary child views painting above the effect. A fresh UEFI ISO
boot launched the staged Screenshot UI directly: `OPEN_GLASS_DEBUG=1` reported
slot 0 at 550×50 with radius 25, and a QMP PPM capture showed the rounded
backdrop beneath its toolbar. This validates the AppKit bridge and Dock CA
path; it does not imply that Control Center or every upstream surface is
integrated.

For an incremental Liquid Glass rebuild, keep this dependency order:

```sh
scripts/build-desktop-frameworks.sh
scripts/build-desktop-apps.sh
scripts/build-pearos-daemons.sh --force

WINDOWSERVER_OUT="$PWD/build/darwin" PEAROS_PD_OUT="$PWD/build/darwin-pd" \
  scripts/stage-pearos-userland.sh --output "$PWD/build/darwin/stage"
USERLAND_BIN="$PWD/build/darwin/bootstrap/bin" ROOTFS_SIZE_MB=auto \
  ROOTFS_STAGE_DIR="$PWD/build/darwin/stage" scripts/build-rootfs.sh --force
scripts/stage-pearos-userland-image.sh \
  --tree "$PWD/build/darwin/stage" --image "$PWD/build/kexts/ramdisk.ext4"
scripts/build-pearboot.sh
scripts/build-pearos-iso.py --output build/pearos-x86_64.iso
```

The framework step must precede the Dock build because Dock binds QuartzCore
contexts. The daemon step rebuilds `carender-stub`, whose growable receive
buffer is required for commits carrying inline layer images; staging installs
its launchd job with the other desktop services.

When building CoreGraphics from source, `build-onyx2d.sh` pairs it with
PureDarwin's current `O2Font` interface and FreeType implementation in a
private generated source tree; the software-renderer overlay removes only the
unused GLES font-atlas hooks. The pinned third-party source checkouts remain
unchanged.

For repaint diagnosis, set `OPEN_RENDER_STATS=1` in an AppKit application's
environment to log its synchronous view-raster and WindowServer-flush times
once per second. `WSD_FPSLOG=1` reports WindowServer frame composition and
presentation time. Set `PEAR_PRESENT_TRACE=1` in the WindowServer job before
staging a diagnostic ISO to log each actual framebuffer rectangle, screen
size and return code. Compare the rectangle to the screen size, including
when a partial request is promoted to a full transfer. Disable this trace
for timing runs because synchronous serial output can skew frame times.

The Dock draws into a full-screen transparent window. Its SkyLight event
shape limits pointer interception to the bar, independently of the backing
damage rectangle used for animation. AppKit hands title-bar drags to
WindowServer with a window-local grab point and reads back the final origin
on release.

To run the host composition checks against the pinned
WindowServer sources, use a temporary copy:

```sh
ws=$(mktemp -d)
bash scripts/test-windowserver-damage.sh
git -C third_party/pearOS-WindowServer archive HEAD | tar -x -C "$ws"
git -C "$ws" apply "$PWD/patches/windowserver/0003-composition-tests.patch"
make -C "$ws" SKYLIGHT="$PWD/third_party/pearOS-SkyLight" test_compose bench_compose
"$ws/test_compose"
"$ws/bench_compose"
```

The host-only `bench_compose` target compares a cursor-only
damage update, small and full-window application-surface redraws, and full
scene composition, including average presentation-area coverage, without
starting a guest or display backend; set `BENCH_OUT` to keep its executable
outside the checkout. Software cursor bounds are tracked as overlay damage, so
moving the pointer alone normally restores and presents the bounding box
of the old and new cursor. Concurrent window damage and overlapping effects
can enlarge that box. The compositor promotes damage covering at least 60%
of the screen to a full redraw.

## Build and stage

Initialize the pinned sources and build the complete userland as described in
[BUILDING.md](BUILDING.md) and [DARWIN-USERLAND.md](DARWIN-USERLAND.md). The
unified entry point resolves PureDarwin's open-source SDK/runtime dependencies
and builds the pearOS components in dependency order. The Debian dependency installer
provides `fonts-inter` (default UI) and `fonts-dejavu-core` (fallback and
Terminal monospace). Other hosts can set `PEAROS_INTER_DIR`,
`PEAROS_INTER_LICENSE`, `PEAROS_DEJAVU_DIR` and `PEAROS_DEJAVU_LICENSE` for
the fonts and notices.

```sh
git submodule update --init --recursive
./scripts/build-pearos-userland.sh
```

The builder inventories all 134 top-level app directories at the pinned
revision: 132 build targets, the shared `common` directory, and Chess. Chess is
explicitly skipped because its upstream fallback still requires the unavailable
Apple Metal, MetalKit, SceneKit, and GameKit SDK/runtime stack. The daemons and
system services have separate recipes. The symbol verifier checks architectures,
global symbols, executable entry points and declared service exports; staging
verifiers check Mach-O files and their runtime load-command closure.
Use `--inventory` to review app recipe coverage or `--from-source` to rebuild
the PureDarwin dependency manifest before building pearOS.

These scripts keep generated frameworks, apps, and root images under `build/`.
The AppKit/CoreGraphics/Onyx2D overlays are built from open-source sources,
not Apple binaries. See [LICENSING.md](LICENSING.md) for third-party notices
and the no-Apple-binaries policy.

The selected AppKit build links PureDarwin's TextKit 1 layout/storage
implementation with the matching `NSRangeArray` and CoreText-backed `NSFont`
selectors. Its AppKit smoke binary checks those runtime selectors and the
legacy text-container-origin coordinate contract; the ISO QEMU run remains
necessary to validate guest behavior.

## QEMU regression and screenshot

Run the complete GUI test against the freshly embedded userland:

```sh
PEAROS_ISO=build/pearos-x86_64.iso \
  PEAROS_APPKIT_QEMU_TEST=1 PEAROS_DESKTOP_QEMU_TEST=1 \
  scripts/test-virtio-gpu-qemu.sh --timeout 240
```

The test verifies WindowServer/SkyLight drawing and keyboard input, AppKit and
QuartzCore rendering/input, the Dock and Finder startup, the bundled wallpaper,
and a real Dock click that launches Terminal and sends keyboard input through
its PTY. It switches and toggles menu-bar dropdowns, checks focused window
control colors and dragging, then minimizes Terminal into a Dock tile and
restores that same window from the tile. It launches Calculator and reactivates
Finder, then starts TextEdit, Activity Monitor, Console and Script Editor from
their pinned Dock tiles. Each app must check in with LaunchServices, appear as
running in the Dock, and remain free of selector errors or crashes; Console
must additionally render both its source sidebar and message pane in the GPU
scanout. This checks the visible window directly instead of depending on a
post-order diagnostic log, which can be delayed while AppKit finishes ordering.
A scanout capture is saved for each. Finder navigation also captures populated
`/Applications` and `/Applications/pearOS` folders. The initial screenshot
checks the artwork of every default pinned app.
It checks the application menus and clock, then waits for upright shell output
in the `-terminal.ppm` capture. Nested AppKit views reflect their coordinates
only when the parent and child have different orientations.
WindowServer and AppKit pixel/input smoke clients run before the regression
opens the additional foreground apps, so their fixed scanout sample regions
remain unobstructed.
The desktop framebuffer-client check requests the active mode without resizing
the live GUI; the separate non-desktop QEMU test still exercises alternate-mode
switching, which can otherwise race clients handling display-reconfiguration
events. The same regression executes the staged Automator workflow-preservation
and MapKit state tests.
The test saves a desktop screenshot automatically to
`build/test-artifacts/desktop-qemu.ppm`; override this with
`PEAROS_DESKTOP_SCREENSHOT`. On a desktop assertion failure it also attempts a
best-effort sibling `*-failure.ppm` capture before stopping QEMU. CI runs the
same regression when the open Darwin userland is available and uploads the
screenshots and serial logs as artifacts.

WindowServer's launchd job owns the display only after its first scene is
presented; the QEMU check confirms that the kernel console marker is gone from
the wallpaper. The direct-client smoke test also exercises SkyLight connection,
window, bounds, level, ordering, and PearHID keyboard delivery. The desktop
test uses a 1024x768 VirtIO GPU mode.

## Reading captured boot logs

The serial shell prompt is not a desktop-ready marker: launchd starts the
console shell and GUI jobs independently. A launchd `started` message does not
prove an application finished initialization; a capture without an explicit
ready or failure marker is inconclusive if it ends while startup is still in
progress. The desktop regression therefore waits for
`dock: wallpaper loaded` and `finder: desktop ready` rather than treating the
shell prompt or job launch as success.

Dock and Finder use the per-user `com.apple.cfprefsd.agent` service for
synchronous CFPreferences reads; starting only the system
`com.apple.cfprefsd.daemon` is not enough. The current image runs its GUI jobs
as root in launchd's system domain, so staging also installs a root-scoped
agent job there. The desktop regression checks that both services check in
and that the agent notification completes before it accepts Dock/Finder
readiness. A fresh ISO boot verified the preference seed, Dock wallpaper and
icons, Finder readiness, TopBar clock, WindowServer composition, and the
userspace framebuffer client. The desktop also requires a stable
`IOPlatformUUID` for by-host preferences. pearBoot passes the SMBIOS Type 1 UUID
when present and otherwise generates and persists a UUID in UEFI NVRAM; the
regression intentionally boots without injecting a QEMU SMBIOS UUID.

The VGA-only ISO regression exercises WindowServer's fallback to the distinct
`PearVGAFramebuffer` service, user-client mapping and framebuffer presentation
when no VirtIO GPU is present. VMware SVGA II (`15ad:0405`) is implemented in
the same kext using validated PCI BAR metadata, BAR2 FIFO updates and the
virtual adapter's selected scanout. VMware hardware validation remains
deferred; the QEMU SVGA-II path is checked separately when firmware and PCI
resource discovery permit the device to start.

Run the VGA-only fallback and VMware SVGA-II paths against the same bootable
ISO:

```sh
PEAROS_ISO=build/pearos-x86_64.iso PEAROS_QEMU_VGA_ONLY=1 \
  scripts/test-darwin-shell-qemu.sh --root-source uefi --timeout 240
PEAROS_ISO=build/pearos-x86_64.iso PEAROS_QEMU_VMWARE_SVGA=1 \
  scripts/test-darwin-shell-qemu.sh --root-source uefi --timeout 240
```

Both paths require the serial shell and desktop readiness, exercise the
`PearVGAFramebuffer` mapping/presentation API, and save QMP screenshots under
`build/test-artifacts/`. The client-marker capture is taken immediately after
presentation; a later compositor redraw is allowed to replace that framebuffer
content, while the final capture verifies the desktop remains visible.

## Scope and limits

This is the basic desktop session, not a complete pearOS release.
Control Center, Spotlight, broad application compatibility, login
experience, and physical-hardware validation remain future work. The first
WindowServer transport is the upstream Darwin stream-socket path, not native
Mach IPC; PearFramebuffer and PearHID are project-owned adapters, not Apple's
IOGraphicsFamily or IOHIDFamily.

AppKit, CoreGraphics, and Onyx2D currently implement the APIs exercised by the
desktop and GUI regression, not the full Apple frameworks or profile-accurate
color management. Compilation and QEMU success do not establish support for
untested classes, services, hardware, or applications.
