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

For early startup diagnostics, build the ISO userland with
`PEAROS_DYLD_STARTUP_TRACE=1`. The debug build of PureDarwin dyld4 writes
`pear-dyld:` markers to stderr after loader bootstrap, at process configuration
and around initializers. Match the PID to AppKit's run hook and registration.
The trace build has a separate cache entry and does not change AMFI policy.
The bootable-ISO workflow's manual `trace_desktop_loader` input installs that
loader only in the disposable desktop regression image; the release ISO keeps
the normal loader.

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
`patches/appkit/0070-nsview-autoresizing-layout.patch` adds shared
springs-and-struts layout when an NSView's bounds size changes. The pinned
core previously retained masks without applying them. Finder constructs its
list and column content at zero size, so their inner views depend on this
layout path. A rebuilt ISO verified populated list rows after this change;
folder double-click coverage remains open in `BUGLIST.md`. Column view also
requires the NSBrowser item/selection/rendering contract: the pinned core
currently only tracks column counts.

### Finder appearance measurements

Compared against the pearOS BSD `icon-light.webp` reference (920×520 window),
using window-relative coordinates rather than screen position:

| Element | Reference | Before shared adjustments |
| --- | --- | --- |
| Toolbar glyph centerline | 26 pt below top | 30 pt |
| Sidebar first row / row pitch | 68 pt / 32 pt | 68 pt / 32 pt |
| Source-list heading inset | 24 pt | 20 pt |
| Section heading typography | 11 pt semibold, secondary ink | forced 13 pt regular |
| Sidebar material right edge | about 200 pt | about 176 pt |
| Traffic-light leading center | 26 pt | 16 pt |

Unified toolbar controls now center in their full chrome host. Shared text-field
drawing uses the application's font and text color, and source-list outlines use
the measured 24 pt cell inset. Rebuilt ISO `verify63` visually verified these
changes; `verify76` boots with rounded source-list selection backgrounds.
Pillow measured the Favorites heading's ink bounds changing from
(201,224)–(254,233) to (205,225)–(252,232): four pixels right and from ten to
eight pixels high. These are not a claim of full visual parity.
Unified-window traffic-light positions now match the measured 26 pt leading
center; the drawing clip and pointer hit areas follow the same inset. Sidebar
preferred/restored sizing, material variation and grouped toolbar bezels remain
open. The reference sidebar varies from approximately RGB (243,249,254) near
the top to (249,249,249) near the bottom; the current material is nearly flat
(245,250,254). Main content is white in both. Finder's shorter default window
is application-owned and must not be “fixed” by globally resizing AppKit windows.
The `verify79` shared-layout update gives sidebar panes a 208 pt preferred
minimum (subject to app thickness limits), insets their material, and gives
toolbar item groups rounded backing. Finder's List button and Activity Monitor's
Memory segment both remained interactive. This is not full appearance parity:
spatial sampling reveals substantially more blue near the reference sidebar's
left edge than in the current nearly uniform material.
The shared table header preserves header-cell alignment and draws a sort
chevron; the `verify83` Activity Monitor capture shows the sorted CPU heading.
Finder's expanded search no longer overlaps the title in that build.
The reference-recreation appearance batch adds the 920×520 Finder geometry,
an 18 pt inset sidebar material with a measured pale-cyan-to-neutral vertical
wash, rounded per-row gradient bands (the current Onyx2D path clip remains
rectangular), sidebar content framed inside the material, and a 10 pt overlay
scrollbar thumb. Shared toolbar capsules have grouped lighting, no light-mode
hairline outline, and a soft downward-spread shadow with host overscan to
avoid clipping. Toolbar search fields are created with an editable cell so the
collapsed magnifier expands to a working native text editor. Titled windows
use the reference's ~20 pt window corners and the measured traffic-light
geometry/title spacing. Live QEMU captures
`/tmp/opencode/pearos-finder-shadow-spread.ppm` and
`/tmp/opencode/pearos-finder-search-final.ppm` verify Finder's rounded window,
sidebar clipping, grouped controls, and search entry; Activity Monitor still
needs a fresh visual parity pass after its table-view selector gaps.
`scripts/build-skylight-client.sh` builds the client framework. Dock binds
separate QuartzCore contexts to the bar and wallpaper windows. The bitmap
presenter is used only if context setup or binding fails. AppKit and
CoreGraphics expose the tested open-backend subset; this is not full Apple API
coverage. Staging replaces PureDarwin's cached `libCoreGraphicsObjC.dylib` with
the matching source-built compatibility library so desktop clients receive its
additional CoreGraphics APIs. The LaunchServices build also supplies the
bounded `xpc_copy` implementation needed for independent record snapshots,
because the pinned open `libxpc` declares but does not export that API.
Its document registry retains all registered handlers for Finder’s Open
With submenu while keeping the existing default first.
Long AppKit dropdowns stay between the menu bar and the Dock. The wheel or
the arrows at the menu edges scroll the rows without moving the popup.
Staged system metadata keeps the pearOS `ProductVersion` separate from
`PearOSMacOSCompatibilityVersion`, which LaunchServices uses for macOS bundle
minimum-version checks. `PEAROS_MACOS_COMPAT_VERSION` selects that target at
staging time (default `26.0`, matching the previous LaunchServices fallback);
it is not a guarantee of complete macOS API support.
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

### Desktop compatibility repair plan

The repair remains report-ordered, but its implementation is shared-layer first.
`build-pearos-userland.sh` is the master build/staging orchestrator; it must not
pretend that building an app can repair a missing framework behavior. Extend
that orchestrator only for deterministic dependency, symbol, resource, and
diagnostic coverage. Keep guest interaction in QEMU MCP rather than adding
another test harness.

1. **Establish the report and upstream baseline.** For each unchecked report,
   reproduce the exact gesture on the current staged ISO, capture the screen,
   and preserve the full serial evidence. Check current upstream pearOS-bsd and
   PureDarwin source for an existing fix before editing. Record the first
   failing shared selector, symbol, event conversion, or state transition and
   assign it to its owner; do not infer a fix from a screenshot alone.
2. **Make the master build describe the whole installed product.** Use the
   existing bundle inventory and dependency order to build shared frameworks
   before clients, then stage every supported application bundle and its
   `Info.plist`, executable, icon, and other declared resources without
   flattening bundle-relative paths. Resolve each strong Mach-O import against
   the exact staged provider, including re-exports, load commands, and run
   paths; distinguish weak/optional imports, and print unresolved symbol,
   consumer, and provider diagnostics. Keep headers, implementations, exported
   symbol lists, and staged dylibs in sync. A missing symbol must lead to the
   real implementation in its owning framework (or an upstream fix), never a
   no-op export added merely to make linking succeed.
3. **Keep app discovery and artwork in shared services.** Check LaunchServices
   registration and `open`/workspace launch behavior for every installed,
   including unpinned, bundle. The pinned apps already share the upstream
   `DockIcons.m` IconServices client: Dock tiles, Finder file views, Trash and
   minimized-window tiles use `ISBundleIcon`, `ISTypeIcon` and `.icns` loading
   with point-size/scale descriptors. `iconservicesagent` is the recipe and
   cache owner; its ImageIO `.icns` fallback selects an adequate representation.
   Preserve this canonical path and bridge it into AppKit/NSWorkspace rather
   than copying the app's Dock implementation into AppKit. The current
    `NSWorkspace -iconForFile:` implementation is a stub. The SDK's legacy
    `WorkspaceIcons.m` hook is built only by its FreeBSD compatibility
    `build-compat.sh`, not by this XNU userland orchestrator, so it cannot repair
    this runtime.

   Audit the complete metadata and resource chain centrally. LaunchServices
   preserves `CFBundleIconFile` and `CFBundleIconName`, but the IconServices
    fallback only resolves `CFBundleIconFile`; named `Assets.car` images,
    modern `CFBundleIcons`/`CFBundleIconFiles` fallback variants, and
    `CFBundleTypeIconFile` claims need to reach the shared resolver. Add
    provider/resource-aware invalidation to the IconServices cache and preserve
    all available representations. Upstream already contains the flat-recipe
    retry and `.icns` fallback fix. Do not change individual app metadata until
    the shared lookup, staging, decode, and drawing path is traced. Preserve
    Finder's
    [column-view reference](https://pearos.xyz/assets/images/bsd/column-light.webp)
    and compare Activity Monitor against its
    [pearOS app reference](https://pearos.xyz/assets/images/bsd/apps/activitymonitor-pearos.webp).
    First normalize the Dock comparison: the reference shows about 17 apps plus
    Downloads and Trash, while this image has six persistent pins plus Finder;
    that lineup difference dominates the overall visual mismatch. The pinned
    ISO currently supplies only Terminal, Keyboard Setup Assistant, and UITest
    ICNS files, and most other upstream app manifests declare no icon resource.
    Generic glyphs are not complete app artwork; the glyph catalog is
    GPL-3.0-only, and the separate icons-gpl collection has unaudited
    per-file provenance, so neither should be reused without preserving and
    verifying its licensing. A central artwork generator/resolver should use
    only license-clear pearOS assets and preserve multiple representations.
    The Dock's current bundled-image preference can select a fixed 128-pixel
    PNG/ICNS representation before IconServices' scale-aware fallback. For
    higher backing scales, select the smallest source at least
    `ceil(pointSize × scale)` pixels, or the largest available source below
    that size, then rasterize to the requested physical dimensions.

    The first baseline trace narrowed this report to three common boundaries:
    the existing pearOS `CoreGlyphs.car` is not installed at the CoreServices
    path that Finder's shared `CCSymbols.m` looks up; Finder's file-entry path
    creates `NSImage` objects with `initWithCGImage:size:` but the source-built
    AppKit `NSImage` implementation does not provide that initializer; and
    Activity Monitor asks `NSRunningApplication` for every process icon while
    the current implementation rejects foreign PIDs and returns `nil` for
    `icon`. The shared AppKit drawing adapter also selects only the first
    bitmap representation and ignores source-rectangle/fraction arguments.
    Address those provider/resource contracts centrally. The staged runtime
    does not currently contain `IconServices.framework` or `CoreUI.framework`,
    so neither can be a required provider. Stage the licensed pearOS glyph
    catalogue with its license, use the already-built CoreUI catalogue/BVG
    readers in AppKit for system symbols, decode bundle-local `.icns`/image
    resources through the existing CoreGraphics ImageIO implementation, and
    resolve process executable/bundle identity in `NSRunningApplication`.
    `NSWorkspace` may use IconServices when present, but must retain these
    runtime-compatible fallbacks. Finder already falls back from its optional
    CoreUI client to AppKit's symbol API, so avoid an app-specific icon patch.
    The live baseline screenshot showed generic square glyphs in Finder's
    sidebar and no process images in Activity Monitor; validate populated
    Finder file views after the shared fixes.
4. **Repair the owning interaction layer.** Prefer Foundation/AppKit API
   completeness, AppKit hit-testing/responder/menu/window behavior,
   SkyLight/WindowServer event and geometry contracts, and Dock/LaunchServices
   shared state over app-specific workarounds. Specifically trace the remaining
   reports through these acceptance paths:

   | Report | Shared path to inspect | Live acceptance |
   | --- | --- | --- |
   | Finder restore/close | folder-state Foundation APIs; AppKit window lifecycle | Repeat two-window minimize, restore, and one-click close |
   | Calculator result | Foundation number formatting/decimal behavior | Enter an expression and evaluate it without losing the app |
   | Unpinned apps crash | bundle inventory, LaunchServices, dyld closure, shared APIs | Launch each installed non-pinned app and inspect its window/log |
   | Missing window icons | bundle resources, LaunchServices lookup, AppKit image rendering | Check Finder and all affected content-window icons |
   | Finder folder double-click | AppKit click count, outline/table selection, Finder navigation action | Double-click a visible directory and verify its contents |
   | Dock right-click selection | AppKit menu tracking and coordinate transforms | Hover and select Open, Keep in Dock, and Show in Finder |
   | Window resize | AppKit edge hit-testing, SkyLight capture, WindowServer geometry | Drag all tested edges/corners and verify the settled frame |
   | Terminal unfocused artifact | shared window focus, damage, backing-surface composition | Switch focus repeatedly and check the unfocused window pixels |
   | Activity Monitor scrolling | wheel event translation and scroll-view propagation | Scroll in both directions and verify table rows move |
   | Dock Quit indicator | app termination notification and Dock running-state update | Quit from Dock; verify process exit and indicator removal |
   | Nested dropdowns | AppKit tracking window, submenu aim/hit tests, event routing | Open nested menus by hover and click, then dismiss them |
   | Dock Trash action | LaunchServices/Finder URL routing and volume/trash support | Activate Trash and verify Finder opens its contents |

   The matrix is a checklist, not permission to mark a report fixed based on a
   neighboring report or a static build check.
5. **Shared-fix master plan (from the remaining user reports).** Every item
   below is anchored to a shared provider so no per-app workaround is needed;
   each lands with its upstream-style patch, a fresh ISO, and live QEMU
   acceptance before `USERBUGLIST.md` is ticked:
   - **CoreGraphics geometry ABI:** keep `CGConversions.h` converting
     `CGAffineTransform` (double) to Onyx2D's `O2AffineTransform` (float) by
     value (`patches/coregraphics/0027-*`), so every path/clip/transform user
     (symbols, rounded clips, Finder icons) gets correct geometry.
   - **AppKit image + symbol providers:** `patches/appkit/0047-*` (NSWorkspace/
     NSRunningApplication icons), `0048-*` (PureDarwin Auto Layout provider),
     `0049-*` (view-based table cell artwork), `0050-*` (NSControl -init builds
     its cell), plus the CoreGlyphs SVG reader in `appkit_window_api.m`. The
     SVG reader is a fallback until upstream `car_symbols()` learns SVG
     renditions; it selects nearest weight and draws through the same CoreUI
     path. The staged `CoreGlyphs.car` and its GPL-3.0 data license travel
     together.
   - **Click count and double-click:** `patches/appkit/0052-open-backend-click-count.patch`
     ports upstream `back-wsd/WsdServer.m`'s press series (same button/window,
     ≤0.5 s, ≤5 pt) into `OpenBackend` so `NSEvent.clickCount` reaches Finder.
     A follow-up shared patch teaches `NSTableView`/`NSOutlineView`/`NSBrowser`
     (`appkit_outline_compat.m`, `OpenControls.m`) to record `clickedRow` and
     send `doubleAction` on clickCount ≥ 2; Finder's existing `openItem:` then
     works in every view mode.
   - **Window resizing:** generalize `PearTrackResize` in
     `appkit_window_controls.inc` from the single bottom-right 12 px corner to
     an 8-direction edge mask with opposite-edge anchoring and
     `ws_cursor_set_shape` feedback; keep the same window identity while
     dragging instead of recreating it per motion event.
   - **Menu tracking (Dock context menu + submenus):** one shared menu-tracking
     loop in `OpenMenuBar.m` (parent menu stays visible, hover opens submenus
     beside the row, keyboard/escape handling) that also calls `NSMenu`
     delegate callbacks (`menuNeedsUpdate:`, `menuWillOpen:`, `menuDidClose:`)
     and item validation. Dock's own context menu tracks hover through the same
     coordinate convention and receives drag event types in `DockInput.m`.
   - **Dock Quit and running-state:** replace the stub `AESendMessage`
     (`procNotFound`) path with the existing `notify(3)` app-delivery channel
     used for `org.puredarwin.appkit.reopen`; AppKit's LaunchServices bootstrap
     receives a per-PID quit notification and calls `[NSApp terminate:]`, so
     `applicationShouldTerminate:` can veto. `NSRunningApplication -terminate`
     / `-forceTerminate` use the same path, fixing Force Quit too. Dock resolves
     a tile's bundle identifier from `Info.plist` when prefs lack it.
   - **Dock Trash / folder URLs:** `NSWorkspace -openURL:` (and
     LaunchServices `copyHandlerForURL`) must deliver folder URLs to the
     already-running Finder via the existing `com.wsbsd.finder.open`
     notification instead of spawning a second Finder; create `~/.Trash` on
     demand (or in rootfs staging) so the path exists.
   - **Scroll wheel delivery:** trace `NSEvent` scroll wheel from
     WindowServer's `ws_event` through AppKit to `NSScrollView`/`NSTableView`;
     implement `scrollWheel:` propagation and clip-view bounds scrolling
     centrally in AppKit.
   - **Unfocused Terminal artifact:** after the shared focus/damage fixes,
     reproduce by switching focus and inspect window pixels; fix in the shared
     window backing-surface/damage path rather than Terminal.
6. **Build-entry guard:** `build-pearos-iso.py` now rebuilds `pearboot.efi`
   whenever `ramdisk.ext4` or the kernel is newer, because pearBoot embeds the
   root filesystem at link time. `stage-pearos-userland-image.sh` prints a
   freshness note; keep the note and the automatic rebuild in place so a stale
   rootfs cannot silently produce another verification cycle.
7. **Build and verify one change set at a time.** Rebuild the lowest affected
   shared provider and all dependent clients, verify the actual staged
   executable/provider hashes and complete strong-symbol closure, then produce
   a fresh ISO. Run one QEMU VM at a time with no more than two vCPUs. Drive
   real input through QEMU MCP, save automatic screenshots, correlate visible
   state with detailed serial evidence, and repeat flaky paths. Re-run earlier
   interactions affected by a shared change. Check `[x]` only after the live
   acceptance path passes; keep `USERBUGLIST.md` uncommitted. Push no changes
   until all user reports pass.

The first reproduced folder-state failure was an unsupported Foundation KVC
collection operator (`@min.self`), not a Finder-only selector issue. The next
report reproduced in Calculator is another shared Foundation gap:
`NSNumberFormatter -setRoundingMode:` was absent when `CalcEngine` formatted
the result. The formatter repair exposes Apple's seven rounding modes and uses
Foundation decimal operations rather than a Calculator-specific workaround.
The fresh 1024×768 UEFI QEMU retest evaluated `2+2` to `4` and left Calculator
running. The orchestrated build applies the maintained KVC and formatter
patches to the pinned PureDarwin Foundation derivation before building
frameworks or apps, then updates the generated package manifest so every client
links and runs against the same provider.

The named unpinned-app report was checked from the visible Terminal on fresh
UEFI ISO boots, executing the Calendar, Mail, and Maps bundle binaries directly.
Each checked in and reached a running Dock state; Calendar rendered its month
view, Mail its read-only Inbox, and Maps its Places window with the documented
no-provider placeholder. This separates application launchability from the
still-deferred MapKit data-provider work. The upstream LaunchServices `open`
client is staged as well, but its weak private-API import is not a substitute
for testing the user's direct-executable route.
AppKit's event-loop diagnostic records the exception name, reason, event/window
IDs and stack before preserving the original exception behavior.
For intermittent Terminal startup stalls, run
`PEAROS_TERMINAL_TRACE=1 scripts/build-desktop-apps.sh` before staging and
rebuilding the ISO. Correlate `terminal-launch` PTY and window milestones
with `terminal-watch` samples by PID. The sampler starts before AppKit's
`run`, captures the main thread after 250 ms and then roughly every 10 s
for up to eight samples. Stack frames are best-effort because the thread
continues running. A single wait frame does not establish a deadlock.
Rebuild the apps without the flag to remove the sampler.

The Dock CAContext patch is applied by `build-desktop-apps.sh` after its
Dock-only backing patches, not by the raw-upstream app patch series; its context
depends on that generated renderer state.

### Dock Liquid Glass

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
scripts/build-patched-puredarwin-foundation.sh \
  --manifest "$PWD/build/darwin-pd/store-paths.env"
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

The ISO workflow copies the RAM disk and replaces the Dock defaults with
`tests/qemu/dock-regression-layout.plist` before embedding it in a separate
desktop test ISO. The click-through regression uses this fixed set of pinned
apps; the uploaded ISO uses the production Dock defaults.

The framework step must precede the Dock build because Dock binds QuartzCore
contexts. The daemon step rebuilds `carender-stub`, whose growable receive
buffer is required for commits carrying inline layer images; staging installs
its launchd job with the other desktop services.

The root image provisions the live user's Desktop before Finder starts.
Desktop staging adds Photos, Projects, Documents Archive, and sample text,
CSV, and PNG files under `/var/root/Desktop`.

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
The test saves a desktop screenshot automatically to a per-process
`build/test-artifacts/desktop-qemu-<pid>.ppm`; override this with
`PEAROS_DESKTOP_SCREENSHOT`. Each run uses a private QMP Unix socket;
`GPU_QMP_PORT` optionally selects a TCP port instead. On a desktop assertion
failure it also attempts a best-effort sibling `*-failure.ppm` capture before
stopping QEMU. CI runs the
same regression when the open Darwin userland is available and uploads the
screenshots and serial logs as artifacts.
Dock refreshes apply a single running-application snapshot, so its tile
placement and running indicators describe the same LaunchServices observation.

WindowServer's launchd job owns the display only after its first scene is
presented; the QEMU check confirms that the kernel console marker is gone from
the wallpaper. The direct-client smoke test also exercises SkyLight connection,
window, bounds, level, ordering, and PearHID keyboard delivery. The desktop
test uses a 1280x720 VirtIO GPU mode.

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
Control Center, broad application compatibility, login
experience, and physical-hardware validation remain future work. The first
WindowServer transport is the upstream Darwin stream-socket path, not native
Mach IPC; PearFramebuffer and PearHID are project-owned adapters, not Apple's
IOGraphicsFamily or IOHIDFamily.

AppKit, CoreGraphics, and Onyx2D currently implement the APIs exercised by the
desktop and GUI regression, not the full Apple frameworks or profile-accurate
color management. Compilation and QEMU success do not establish support for
untested classes, services, hardware, or applications.

## Desktop redraw and glass

AppKit coalesces view invalidations into window-local damage rectangles,
draws into a private bitmap and copies changed rows to WindowServer's shared
surface before flushing. Explicit synchronous window
displays still repaint the complete surface. WindowServer's software glass
cache keys effects by geometry, material and the sampled backdrop pixels; it
retains recently used entries. Set `OPEN_RENDER_STATS` for AppKit timing or
`WS_FX_CACHE_STATS` for cache hit/miss counts when diagnosing rendering.

The userland staging step generates `SystemVersion.plist` from the Meson
project version. If missing, it also supplies `/etc/hostname` and `/etc/hosts`
defaults; installations changing the host name must update its local hosts
entry as well. Launchd initializes an unset kernel hostname before starting
jobs, while preserving a hostname already provided by the boot environment.
