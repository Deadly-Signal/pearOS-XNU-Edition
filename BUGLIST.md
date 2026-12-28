# pearOS QEMU interaction bug list

## Current desktop and Settings observations

- **Intermittent application startup in ISO regression:** CI run
  `52211860467` and its rerun launched Terminal from the Dock, but it did not
  check in before the Dock's 30-second bounce expired. The initial run logged
  entry to `main` and menu installation, but the rerun logged neither.
  Run `52349802245` later stalled Calculator before AppKit registration.
  Twenty sequential direct Activity Monitor launches reached the AppKit run
  hook, and twelve concurrent launches reached registration in diagnostic
  QEMU boots; neither reproduces or explains the CI failure. Concurrent serial
  messages can interleave, so a missing exact line alone is not proof of a stall.
  On a fresh local ISO with the CI Dock fixture, Terminal checked in about
  three seconds after the click and reached its ready window about eight
  seconds after it. That same run later launched Console, which produced a
  shared-region diagnostic but no check-in before its bounce expired. These
  observations do not establish a shared cause: Console did not log enough
  startup progress to locate its stall. Shared AppKit diagnostics now mark
  run-hook installation, registration, client loading, check-in, frontability
  and readiness requests. On the instrumented ISO in one two-vCPU QEMU boot,
  Finder and Spotlight checked in, and launching Activity Monitor from the
  Dock logged the full sequence through readiness and created its 960×640
  window. The diagnostic path works; those launches did not reproduce the
  earlier stalls.
  In a separate two-vCPU diagnostic boot, launching Activity Monitor directly
  from the serial shell with `DYLD_PRINT_LIBRARIES=1` and
  `DYLD_PRINT_INITIALIZERS=1` produced no loader trace, even with
  `DYLD_PRINT_TO_STDERR=1` on a second launch in the same boot. For PID 26
  the serial log showed two shared-region messages, the AppKit run hook,
  successful registration and a 960×640 window. The staged dyld recognizes
  the trace variables, but its source gates them on `allowEnvVarsPrint`;
  the observed output does not establish why the traces were absent.
  The staged loader is byte-identical to the PureDarwin libSystem package's
  dyld. On a follow-up two-vCPU boot, Activity Monitor PID 25 reached the
  run hook, completed readiness, and opened its window, but
  `DYLD_PRINT_TO_FILE` did not create the trace in a guest directory confirmed
  writable. Switching output destinations therefore did not close the gap.
  **Verified with dyld4 diagnostics:** The x86-64 loader uses PureDarwin's
  `dyld4` target. With both print flags requested, Activity Monitor PID 25
  logged `allowPrint=0 libraries=0 initializers=0`: policy disabled the
  standard trace. The opt-in build logged loader entry, initializer start,
  AppKit run-hook installation, initializer return, registration and window
  creation in that order. This establishes coverage, not the cause of the
  failed launches.
  **Instrumented ISO regression:** Terminal passed keyboard, scanout, drag
  and restore checks. Console PID 63 logged loader entry, both initializer
  boundaries, AppKit registration and readiness. After the sidebar table
  setup messages, WindowServer reported connection 24 closed with zero
  windows. The Dock detected the application after 3.52 seconds but logged
  `running=0` on refresh. No crash signal or exit status was recorded.
  This is a separate failure after registration; extending the launch
  timeout would not address the lost connection.
  **Shared API defect:** The last reported missing selectors included
  `setAutohidesScrollers:`, `setRowSizeStyle:` and `setFloatsGroupRows:`.
  The SDK passes BOOL, NSInteger (including −1), and BOOL respectively,
  while OpenBackend's fallback supplies an object argument signature.
  AppKit now implements typed accessors for these and three related table
  settings. The framework rebuilt and all six setters are linked. This
  fixes incorrect forwarding; its relationship to the disconnect is unproven.
  **CI follow-up:** Run `52286114006` included the shared fixes and AppKit
  markers but again failed at Terminal's Dock bounce. Terminal PID 31 produced
  one shared-region message and no AppKit run-hook or check-in marker. The
  release loader was uninstrumented, so this does not distinguish loader
  startup, process exit or another pre-hook failure. The manual ISO workflow
  can build a traced dyld into the separate desktop-test image for diagnosis;
  the release image remains unchanged.
  **Traced CI run `52291151838`:** Terminal passed input, scanout and restore.
  Console checked in, loaded 645 rows and created a window, but its first
  paint did not become visible before the scanout assertion failed. The
  screenshot still showed Activity Monitor. AppKit passed the entire table
  bounds to `drawRect:` despite already computing the clipped viewport.
  The backend now supplies that viewport in table coordinates, allowing
  the table renderer to skip offscreen cells during initial presentation.
  **ISO run `52299304414`:** The screenshot showed Console in front with its
  selected source and populated message pane. The assertion still failed
  because it only recognized the dark palette. The scanout check now also
  recognizes the light palette.
  **Cell image dispatch:** The Console source constructs an image button after
  the sidebar setup. Offline inspection of the previous AppKit binary found
  `NSButtonCell` image and line-break accessors calling superclass methods
  that neither `NSActionCell` nor `NSCell` implemented. Shared `NSCell`
  accessors now retain the image and store the line-break mode, so button
  cells inherit concrete implementations. The framework cross-build succeeds
  and its Mach-O contains all four `NSCell` accessors. The failure log does
  not establish whether Console reached this button or why it disconnected;
  the fix has not been verified in a running desktop.
- **VGA present marker race:** Run `52305270626` failed the VGA-only check
  because the compositor overwrote the client's bottom-right green marker
  before the post-command screendump. The marker is a transient direct scanout
  write. The test now repeats the client while QMP samples for the marker and
  waits for the background client to stop before checking its result.
- **Keyboard regression pacing:** The first ISO attempt for run `52316072168`
  timed out waiting for `CTRL_C_OK` after the Ctrl-C step; its failed rerun
  passed. The keyboard test sent characters using fixed host sleeps, so a TCG
  scheduling pause could let emulated key events overrun the guest input path.
  `VM.type()` now waits for each character's terminal echo before sending the
  next key. CI also archives `/tmp/pearboot-keyboard.log`, and the test prints
  its tail on failure. This needs a fresh ISO CI pass.
- **Terminal scanout regression checks:** The fresh local ISO passed the
  updated prompt, traffic-light, drag, and minimize/restore checks with the
  current Inter font and light title bar. The full regression still failed
  later on the Console startup described above; it is not a green run.

- **Shared repaint audit, two vCPUs, 1280×720:** On the ancestry build,
  Finder → Desktop showed seven items, including blue folders, a CSV grid,
  and a PNG whose generic page changed to a thumbnail. Settings → General
  → About at (332,344) replaced the pane and showed the full CPU string
  and 2 GB RAM. Name was empty and Version read `0.0.0`; the pane reads
  `NSHost.currentHost.localizedName` and `NSProcessInfo.operatingSystemVersion`.
  Check the underlying system metadata before changing the pane.
- **Incomplete frames:** With Settings over Finder, opening Activity Monitor
  exposed two rows and an empty toolbar before the remaining rows and
  controls appeared. Eight wheel-down events at (704,403) reached 80/184
  and the settled rows stayed below the fixed headings. AppKit reported
  raster times of 2461–4775 ms and flush times of 1.73–7239 ms on later
  refreshes. It paints directly into server-visible memory, including the
  initial clear. A private bitmap and damage-only copy are staged. The
  previous damage conversion also added 32 px to unified-toolbar windows
  even though their content fills the backing. Retest both on the next ISO.
  On the rebuilt private-bitmap ISO, Finder Recents and Desktop showed their
  expected files and artwork, and Settings General → About showed the complete
  processor value. Activity Monitor appeared with its toolbar and populated
  table together; eight wheel events reached 80/160, and the settled rows
  remained below the headings. No partially drawn frame was observed in
  these captures, but this does not prove atomic publication. The scroll
  repaint logged damage `0,0 960x540` and 3527 ms raster time; a later
  full repaint took 2967 ms, so a performance improvement is not established.
  PureDarwin Foundation reads `ProductVersion` from
  `/System/Library/CoreServices/SystemVersion.plist`; its absence would
  produce the observed `0.0.0`. Check the staged file and define the product
  version deliberately rather than substituting a kernel or SDK version.
  The guest confirmed that plist is absent. `hostname` returned an empty
  line; PureDarwin `NSHost.currentHost` calls `gethostname` and then
  `getaddrinfo`, so an unset or unresolvable hostname can leave Name empty.
  Staging now writes a system version plist from the Meson project version
  and supplies default hostname and loopback resolver files if absent.
  An upstream launchd patch initializes the configured hostname before
  starting jobs, without overriding one already supplied by the kernel.
  These changes compile.
  On the first metadata ISO, launchd logged `hostname initialized to pearos`,
  the guest `hostname` command printed `pearos`, and About showed `0.0.1`.
  About's Name was `localhost`, not `pearos`: the staged hosts entry listed
  `localhost` as the canonical name and `pearos` as its alias. The default
  entry now lists `pearos` first.
  Replacing `/etc/hosts` in the running guest and restarting Settings made
  About show Name `pearos` and Version `0.0.1`.
  A subsequent clean ISO boot showed the same name and version in About
  without modifying the guest.
- **Settings navigation and pressed feedback:** In that boot, clicking
  Appearance selected its sidebar row and opened the Appearance pane.
  Clickable General rows immediately invoked their action on mouse-down,
  without a visible pressed state. An upstream Settings-row patch adds a
  subtle inset highlight while pressed and activates on release inside.
  On the rebuilt ISO, holding About showed the highlight and releasing it
  opened About; sidebar navigation also opened Appearance. Pressing About,
  dragging outside the window, and releasing left the General pane open.
- **Appearance controls:** On the same boot, Appearance's “Show scroll bars”
  selected value extended into the popup chevrons. The shared popup painter
  drew an unbounded title; truncation and a reserved indicator clip are staged.
  All nine accent swatches also showed gray square interiors: they are
  borderless, titleless buttons with circular layer backgrounds, but shared
  button drawing painted a rectangular bezel over those layers. The backend
  now skips that bezel for an empty borderless button. On the rebuilt ISO the
  swatches appeared round and solid, and the truncated title cleared the
  chevrons. Clicking Blue left the caption as “Multicolor” and showed no
  selection ring; Appearance preference behavior is outside this pass.
- **Apps launch after product-version metadata:** On the clean metadata ISO,
  clicking Apps in the Dock did not open its window. Serial reported
  `LaunchServices: the app needs version 14.0, this system is 0.0.1`, followed
  by a 30-second Dock bounce with no application launch. The pearOS product
  version is being compared against an app's macOS minimum version; separate
  compatibility-version handling is needed without misreporting the product
  version in Settings. PureDarwin `LaunchServices.c` reads `ProductVersion`
  for this check, with `26.0` as its fallback when the plist is absent.
  A staged PureDarwin patch reads a separate macOS compatibility target, with
  ordinary Darwin `ProductVersion` as fallback; staging supplies the prior
  `26.0` default independently of the pearOS release. On the rebuilt ISO,
  clicking Apps reached its handler and opened the Applications panel.
  Its 139 icons decoded by 20:28:29, but were not visible at 20:28; a later
  capture at 20:31 showed them, after the 20:26:47 Dock click. A Back click
  at about 20:30:12 reached its notification at 20:31:20 and opened Spotlight.
  Typing `Notes` at about 20:33 initially displayed only `N`; by 20:35 all
  five letters and the Notes application and desktop file results were visible
  in the expanded blurred panel. Search and icon-publication latency remain open.
- **Apps icon size:** The default 86-point icons were reported too large.
  A panel patch reduces them to 64 points while retaining the existing
  five-column layout. The requested slightly smaller window is 680×580
  instead of 724×617. A rebuilt-ISO QEMU capture showed the smaller icons
  and glass panel; serial confirmed the panel and image dimensions. This
  size change did not resolve icon-publication latency.
- **Shared glass first-frame latency:** With `OPEN_RENDER_STATS=1`, the clean
  split-timing boot showed AppKit raster 0.5–1.1 s, bitmap copy 5–10 ms, and
  WindowServer request stalls of 34.3 s and 35.8 s; later requests took 2–5 ms.
  `WSD_FPSLOG=1` confirmed a single 34.9 s WindowServer frame followed by a
  202 ms frame. `WS_GLASS_DEBUG=1` identified regular Liquid Glass mode 9 for
  the panel. The shared `blur.c` called `g9a()` (snprintf/getenv) for every
  pixel and evaluated four SDF gradients plus bilinear samples across the
  whole glass interior. Host geometry benchmarks dropped from 722 ms to 98 ms
  for the Apps panel and 84 ms to 26 ms for the Spotlight capsule with
  byte-identical raw pixels after hoisting the constants, simplifying the
  single-shape SDF, skipping cutoff shadows, and using the exact interior fast
  path. On the rebuilt two-vCPU ISO, Apps displayed all 139 icons; the
  largest observed instrumented WindowServer request was 2.74 s, and the
  icon-loading completion was logged about 109 s after the Dock click.
  Spotlight displayed the full `Notes` query and results; observed search
  flush requests were 2–3 ms while expanded-panel rasterization reached
  3.36 s. The user reported noticeably faster Spotlight input on TCG.
  Apps startup and client rasterization remain performance issues.
- **Spotlight single-line result alignment:** The first `Notes` result in the
  expanded results capture appeared off-center vertically. A pending patch
  centers single-line text using its measured height against the icon center;
  a rebuilt two-vCPU ISO capture showed the Notes label centered alongside
  its icon and selected row.
- **Spotlight transient overlapping surfaces:** On the same fresh ISO, click
  Apps in the Dock, click the panel's back/search control, then type `Notes`.
  The intermediate capture `/tmp/opencode/bug-audit-2.ppm` showed two
  overlapping rounded surfaces while only `N` had rendered; the settled
  `/tmp/opencode/bug-audit-3.ppm` showed one surface and the complete query.
  The rear surface extended farther right than the front one, so the two
  visible outlines were not coincident. Painting the replacement hidden and
  swapping both surfaces in one WindowServer request eliminated the sampled
  overlap, but an intermediate frame still showed only `N` and a right-shifted
  glass panel. On a fresh 1280×720 two-vCPU boot, the same steps reproduced
  it: the right edge crossed x=960 at y=300 before settling at x=928. Serial
  logged the compact backing at x=352 and the expanded backing at x=320,
  the same 32-pixel difference. With `OPEN_DEBUG=1 OPEN_RENDER_STATS=1
  SPOTLIGHT_TRACE=1`, the expanded 640×484 backing completed its full paint
  and flush before the order swap. Spotlight was publishing expanded glass
  geometry on the still-visible compact backing before requesting the resize.
  The fix moves the layout into `windowDidResize:` after AppKit attaches the
  hidden replacement, leaving the old surface intact until the swap.
  **Verified:** On the rebuilt two-vCPU ISO, Apps → search → `Notes` and
  clearing the query then typing `N` both switched from the compact capsule
  to centered, populated results. All 24 samples taken around the two
  allocations still showed the compact frame; the settled expanded frame
  had its right edge at x=928, with no edge at x=960. The glass trace showed
  only the compact 512×44 slot on the old backing and the expanded 576×420
  slot on each replacement. The same boot loaded all 139 Apps icons with
  zero missing, in 21.1 seconds from the first Dock click, with the temporary
  workspace timing instrumentation removed.
- **Apps loading timing:** On the alignment-check ISO, Applications received
  the toggle at 23:13:55, ordered its panel at 23:14:02, logged its first
  three icon assignments at 23:14:11, and completed all 139 at 23:15:53.
  The intermediate screenshot showed two populated icon rows before full
  completion. On the surface-swap ISO, the respective times were 23:25:44,
  23:25:53, 23:26:02, and 23:27:46: about 18 s to the first assignments
  and 122 s to full loading. Assignments alone do not prove the pixels have
  been presented; a screenshot taken immediately afterward still showed blank
  icon areas. Investigate first-visible and total loading costs separately.
  With opt-in `PEAR_ICON_TIMING=1`, the 139-icon run took from 23:37:27
  to 23:39:14. No IconServices raster timings appeared: the guest used
  fallback artwork. Application bundle lookups with artwork commonly took
  0.97–1.57 s each, while several folder fallbacks took 0.04–0.09 s.
  The shared NSImage loader requests every image representation, and the
  Onyx2D ICNS source parses and decodes every embedded PNG even for `count`.
  A shared AppKit helper now reads ICNS chunk headers and decodes only the
  1x/2x rasters selected by NSWorkspace for its standard 128-point icon;
  general NSImage loading is unchanged. On the rebuilt two-vCPU ISO, all 139
  lookups took 13.8 s total (mean 99.5 ms, max 380 ms), and Dock click to icon
  completion dropped from 107–122 s to about 25 s. The screenshot showed the
  artwork intact at 64 points. Panel ordering still took 10.7 s after the
  Dock click.

- On the rebuilt desktop ISO, hovering the Finder tile showed no tooltip
  after the display settled. `DockHover.m` polls the pointer and builds a
  label for named tiles, so investigate pointer reporting and rendering
  before concluding which part failed. The staged Dock links no AppKit, while
  PureDarwin's `CGEventCreate` currently derives its location from the
  `NSEvent` class and returns zero when that class is absent: this is a
  concrete likely cause for both hover and magnification, pending a live
  pointer-state check. A shared cursor-position implementation was built into
  the next ISO, but hovering Finder still produced no visible tooltip; trace
  the poll, hit-test, and layer creation before making further assumptions.
  Diagnostic boot: pointer (194,680) hit tile 0, and the Dock created a
  Finder label at (160,608), size 69×33. The QuartzCore stream encoder rejects
  the tooltip's CAShapeLayer and CATextLayer subclasses. Magnification has
  not been live-tested. With shared shape/text publication, the Finder label
  is visible, but its pointer faces upward instead of toward the Dock. The
  next ISO shows it pointing down toward the Dock; the user confirmed its look.
- In Settings > Desktop & Dock, raising Magnification moved its slider, but
  hovering Finder did not enlarge it. Dock's preference-change signature omitted
  both `magnification` and `largesize`, so its model did not reload. With
  those keys added to the signature, a second live attempt still showed no
  enlargement. The guest preference file contained `largesize=98` and
  `magnification=1`; explicit domain synchronization and diagnostic logging
  fixed the cached reads. On the next ISO the log showed `magnification=1
  largesize=98` and hovering enlarged Finder; returning the slider to minimum
  restored the original icon size and logged `magnification=0 largesize=16`.
- At magnified size, the user observed rightmost icons outside the visible
  glass and lower icon quality. The bar frame grows but its three nested glass
  layers have fixed frames; QuartzCore also passed a zero old size to layer
  autoresizing. A shared old-size fix and flexible glass layers correct this.
  The Dock's local decoder was requesting tile-size bitmaps even when the
  configured magnified size was larger; requests now target the larger size.
  On the rebuilt ISO, the expanded glass covers Settings and Trash, Dock
  logged 98×98 icon requests, and the user confirmed magnification looks good.
- The tile immediately next to Finder is labelled Apps, not Spotlight.
  Clicking it on the rebuilt ISO calls LSOpen for
  `/Applications/pearOS/launchers/System/Applications/Apps.app`, but no
  window appears: dyld reports `symbol not found in flat namespace
  '_CoreDockSendNotification'` and the process exits. Investigate the
  missing provider before declaring the launcher functional. Upstream's
  launcher README also says Dock does not handle the launchpad notification.
  Upstream has an Applications window in `topbar/Applications.m`, but this
  image builds TopBar in clock-only mode and does not start that observer.
  The launcher now compiles with a notification-based trigger. The staged
  integration places the existing Applications panel in standalone Spotlight,
  adds session startup, and scans nested application directories; successful
  launch, search navigation and application enumeration remain unverified.
  On the first integrated ISO Spotlight repeatedly exited before main:
  dyld reported missing `_os_log_set_hook`, an optional diagnostic hook.
  With optional dynamic lookup, the next ISO reached window creation but
  crashed in `CFRunLoopAddSource`: Spotlight passed a Mach-port source for
  the socket-backed event tap. A guarded `CGEventTapCreateRunLoopSource`
  change let Spotlight start; the next Dock click reached `Applications:
  received launchpad toggle` but no panel appeared. The scanner used fast
  enumeration with `skipDescendants`, which may prefetch entries before
  skipping. With one-at-a-time traversal, the next live run scanned 139
  bundles and opened the panel after roughly two minutes, spending much of
  that time loading icons synchronously. The visible grid showed clipped
  text buttons and no app icons. The Back button opened Spotlight search,
  but typing `Notes` showed no results or expanded panel. These latency,
  rendering, and search failures remain open.
  Spotlight's application index also scanned only immediate directory entries,
  whereas this image installs apps in nested directories. Recursive bundle
  discovery and the shared text-field delegate notification bridge are staged;
  neither has yet been verified on a rebuilt ISO.
- The Applications panel on the same ISO extended behind the bottom Dock
  (panel y=95..712; Dock starts near y=648) and displayed square corners.
  Its upstream code uses a fixed 617-point height and asks the BSD-only
  `WsdFinderSupport` class to round its window. Fit the available display
  and use a supported shared rounded backdrop before live verification.
  The supplied macOS reference additionally shows an integrated Applications
  search header, category chips, and a spacious grid with icons above labels;
  compare the rebuilt panel against that layout, not just its outline.
  A usable-frame layout and rounded `NSGlassEffectView` are staged. Its current
  WindowServer glass modes 1 and 2 do not blur the backdrop; the shared
  regular-glass bridge now selects its blurred Liquid Glass mode 9 instead.
  Icon decoding has been moved off the main queue for progressive
  publication; runtime behavior remains unverified, including blur and
  whether the reported usable frame reserves the Dock.
  On the next ISO, the scan completed in 2.3 seconds, but grid construction
  took another 24 seconds. The resulting glass was visibly rounded and
  blurred; the panel still covered the Dock, and its header and chips
  appeared below the grid. Diagnostics reported `visible={{0, 0}, {1280,
  720}}`, i.e. no Dock reservation. Icons were absent and AppKit logged
  `unimplemented -[NSButton toolTip]`; icon publication and app launch both
  relied on that getter. A follow-up source fix uses a button-to-app mapping,
  avoids the unsupported getter, and publishes grid controls in batches.
  When the X11 work area is missing, the panel now reserves a proportional
  bottom area for the Dock. The window shadow is disabled to remove the dark
  outline. Image-return/cell-publication diagnostics are staged. None of
  these follow-up fixes has yet been verified in a rebuilt ISO.
  The next live run showed the blurred rounded panel at screen pixels
  x=218..1062, y=23..640, leaving 8 px before the Dock. Its dark outline
  remained because `NSWindow setHasShadow:` only stored AppKit state and
  OpenBackend still requested a server shadow. Back posted
  `org.pearos.spotlight.show`, but no Spotlight window appeared in the
  capture. Icon diagnostics later confirmed 139 images and 0 nil results,
  while `-[NSButtonCell image]` logged unimplemented and returned null; this
  explains why decoded app icons did not paint.
  Python measurements of the supplied 1800x1200 Mac reference found a panel
  bounding box of 1280x1092 (aspect 1.172). The QEMU panel was 844x617
  (aspect 1.368), so its width was too large for its height despite occupying
  a smaller fraction of the desktop. The next layout scales its width to 724
  for the same 617-point height, matches the reference aspect, and scrolls
  category chips instead of clipping them. Shared NSButtonCell image access
  and OpenBackend shadow control are staged for rebuild/live verification.
  On the rebuilt ISO at 1280×720 the panel measured 724×617 without the
  outline. The cell reported a 64×64 image but titled buttons still showed
  no artwork: OpenBackend drew images only for buttons with empty titles.
  Back opened Spotlight; typing `Notes` displayed the query without results.
  Direct keyboard edits changed the string without notifying the delegate.
  Python edge scans measured the capsule at x=[320,960), y=[100,156)
  and the 1280×800 BSD results panel at x=[320,960), y=[112,579).
  Scaling by 720/800 targets 576×50 collapsed and 576×420 expanded.
  On the next ISO, the server logged Spotlight's 640×114 outer window
  (including 32 px margins), and the captured capsule was 576×50. The user
  reports it still looks too large, and that the Apps search/header and
  icons differ from the references. Keep these appearance issues open.
  Apps now displays icon artwork and labels, but the first icon callbacks
  arrived at 18:18:07 after panel ordering at 18:16:04; investigate the
  approximately two-minute delay. Back posted the show notification and
  Spotlight subsequently appeared. Typing `Notes` expanded the results panel,
  confirming text-change delivery, but the result row was clipped by an
  opaque/blurred region below its top edge; the result content is not usable.
  On the next ISO the user approved the revised Apps design. The shared frame
  replacement allowed the search results to extend beyond the former capsule,
  but the replacement surface lost its glass slots, exposing the Finder
  underneath. Input was severely delayed (only the first character of Notes
  had appeared at the capture); results and typing must be rechecked.
  Apps icon decoding completed at 18:36:05 after ordering at 18:34:26;
  first main-queue icon callbacks arrived at 18:36:39. Images appeared only
  after a further redraw, so both throughput and publication remain open.
  The software compositor already caches the rendered glass by backdrop hash;
  an LRU retention change and rectangle-aware AppKit flush are staged for
  live verification. The existing upstream compositor damage oracle passed
  200 frames with the cache change (58 partial frames); its host timings
  were 1535 ms for the damage path versus 459 ms for full composition, so
  that test does not establish a speedup for this changing-scene workload.
  On the rectangle-flush ISO, expanded Spotlight restored its blur and the
  results list was fully visible. However, only the first character of
  `Notes` appeared after more than a minute, and Apps icons were still absent
  in the first settled capture even after their callbacks and decoding.
  NSTextField's key handler synchronously redrew the window and Spotlight
  reset every frame and font on each edit; a coalesced edit paint and
  state-change-only geometry update are staged for verification.
  On the ancestry build, five key-down events reached the tap (sequences
  9–13), but the expanded field still showed only `N`. AppKit removes the
  old surface ID during resize and drops queued events for unmapped IDs.
  A key-window-only remap and `OPEN_DEBUG` trace are staged; the trace
  must confirm whether this accounts for the missing input.
- Finder Recents displayed “Today”, a divider, and “4” above four files.
  Upstream `FCBrowser.m` defaults Recents to grouping by date last opened;
  `FCBrowserViews.m` draws the group title, divider, and entry count. The
  count matches the visible files; reference styling has not been established.
- On the integrated ISO, raised magnification again enlarged Finder and then
  the middle icons while retaining their bottom baseline and expanding the
  glass behind the row. `DockMagnify.m` anchors the bottom of each icon frame
  to its original baseline; this check excludes individual artwork padding.
- With magnification at 98 and the pointer moved from Finder to the middle
  of the Dock, the Calendar tooltip overlaps its enlarged icon in the QEMU
  capture. Hover creates labels at the resting bar position; if magnification
  has already settled, its early return may leave a new label unpositioned.
  The rebuilt ISO positions new and moving labels beyond the current icon
  frame. With Calendar magnified, the tooltip appeared above the artwork;
  the creation log recorded label bottom y=633, icon top y=640 (7 px gap).
- The user reports the Dock Trash artwork is subtly off-center, including in
  BSD previews. Measure the tile and visible artwork independently before
  changing layout or the icon asset. In the 1280×720 desktop capture, a
  cool-colour pixel mask covers x=1070..1100, y=671..701; its center is
  approximately (1085, 686), compared with the bar center y=681.5 and
  nominal last-tile center x≈1085.3. This suggests vertical, rather than
  horizontal, artwork offset; compare the full alpha bounds of the original
  icon and other tiles before choosing a correction. The staged 128×128 Trash
  PNG has alpha≥16 bounds (19,31)..(108,123), centered at y=77 rather
  than 63.5; this explains roughly 5 px downward at the Dock's 47 pt size.
  It is generated from the BSD glyph artwork in `scripts/build-desktop-icons.py`.
  The generator now centers visible alpha bounds without resizing; local
  output measures (19,17)..(108,109), center (64,63.5). Live verification
  on the rebuilt ISO measured cool-colour bounds x=1070..1100, y=666..696:
  center (1085,681), within 0.5 px of the bar's vertical center.
- The narrower Settings Search field is visible, but the Sign In subtitle
  appears clipped near the sidebar scrollbar. Compare its geometry with the
  reference and retain the Settings checklist item until verified.
  Pixel measurements relative to the sidebar put the Sign In heading at
  x=79 versus x=78 in the reference, the avatar at x=37 versus x=31, and the
  scrollbar at x=186 versus x=204. On the rebuilt ISO the wider initial
  sidebar shows the full subtitle, with the avatar shifted toward the
  reference position. On the next ISO the Search background and selected
  highlight measured approximately 165 px and 167 px across, respectively.
  The user confirmed the remaining Settings appearance looks good.
- On the same ISO, wheel-scrolling the Settings sidebar and then the General
  pane moved each region independently. The sidebar rows remained below
  Search and the General content clipped below the toolbar in the captured
  positions; this is a partial scroll check, not an exhaustive pane audit.
- Clicking General > About now visibly replaces the pane with About on the
  rebuilt ISO; the shared subview invalidation change fixes the previously
  observed stale General pane in this interaction.
- In the resulting About pane, the processor value is clipped at the right
  edge of its card and the computer icon looks much smaller than expected.
  Shared text-field `sizeToFit` used a fixed fallback width, and image views
  did not apply their symbol configuration during drawing. On the rebuilt ISO,
  About shows the complete `Intel Core Processor (Haswell)` value and a
  substantially larger computer symbol.

## Terminal initial appearance and size

- The user reports light Terminal content and an excessively wide initial
  window in the latest desktop capture. The same ISO boot logged its initial
  frame as `12,160 1256x450` on a 1280×720 display.
- Upstream defaults to the translucent dark `Clear Dark` profile: its
  background is approximately (0.098, 0.114, 0.153, 0.95), with blur 0.5.
  Its default grid is 120 columns by 30 rows, and initial content size is
  computed from that grid and the resolved font's measured cell dimensions.
  These facts do not yet establish why the content looks light, or whether
  the width comes solely from the upstream grid or also from font metrics.
  Investigate the profile, alpha/compositing and actual font metrics before
  changing shared rendering or upstream defaults.
- **Current desktop capture:** In the same diagnostic boot, the unfocused
  terminal content is nearly uniform light grey and obscures the prompt;
  the title reports `119×30`. Capture: `/tmp/opencode/bug-audit-3.ppm`.
  The upstream view clears and paints its translucent background while a
  visual effect view is inserted behind it. AppKit's current
  `NSRectFillUsingOperation` ignores its requested compositing operation
  and simply calls `NSRectFill`; this is a shared correctness defect and a
  possible contributor, not yet a demonstrated cause of the light content.
- **View ordering defect:** Terminal adds its content host first, then adds
  the material view with `positioned:NSWindowBelow relativeTo:nil`.
  `src/display/appkit_compat.m` currently ignores both ordering arguments and
  appends the material using `addSubview:`. The staged material patch paints
  an almost-white translucent fill for material 21 in light appearance.
  Consequently the intended background is ordered above the terminal host;
  this is a strong explanation for the grey content, pending a shared
  ordering fix and live verification. It also affects other clients of the
  positioned-subview API.
- **Fix built, not yet live-tested:** The shared NSView implementation now
  inserts positioned subviews in back-to-front order instead of discarding
  the placement arguments. The desktop framework rebuild succeeded and the
  resulting AppKit exports the positioned-subview method. The running ISO
  predates this change; its appearance cannot verify the fix.

## Incorrect system date

- The user reports that the menu-bar date remains January 1, 1970. On the
  current ISO audit the menu bar showed `Thu 1 Jan` and guest serial logs
  began at `1970-01-01`, confirming the symptom in QEMU. The clock source
  and initialization path remain to be investigated; this observation alone
  does not establish whether real hardware behaves the same way.
- **Platform clock path:** `clock_initialize_calendar()` obtains UTC via
  `PEGetUTCTimeOfDay`, which calls the active platform expert's
  `getUTCTimeOfDay`. The QEMU serial log identifies `PearPlatformExpert`;
  it has no time-of-day override, so it inherits
  `IOPlatformExpert::getUTCTimeOfDay`, which calls the base
  `getGMTTimeOfDay` stub returning zero. This explains the epoch-based
  clock; `inittodr` only checks for negative values and does not initialize
  it from hardware. PureDarwin's `AppleI386PlatformExpert.cpp` has a PC
  RTC implementation worth evaluating for a proper platform fix, including
  its synchronization and year handling. No clock fix is yet verified.
- **Upstream RTC review:** PureDarwin's PC implementation reads CMOS registers
  0x70/0x71, converts BCD/binary values and assumes years 2000–2099, but
  waits indefinitely for updates, takes only one snapshot, indexes the month
  table without validating it, and strips the PM flag before checking it in
  BCD mode. Its write path emits 24-hour values even in 12-hour mode. Do not
  copy it verbatim: a port needs bounded consistent snapshots, validated
  dates, correct 12-hour conversion and synchronization with other CMOS
  users, plus a deliberate policy for setting the hardware clock.
- **Reader in progress:** `PearPlatformExpert::getGMTTimeOfDay` now reads
  bounded, matching CMOS snapshots, decodes 12/24-hour and BCD/binary modes,
  validates the calendar and logs the resulting UTC. It assumes the RTC is
  UTC and its two-digit year is 2000–2099. Kernel build and live verification
  are pending; hardware clock writes and synchronization with future CMOS
  users remain unimplemented.
- **Kernel build:** `scripts/build-xnu.sh --jobs 2` succeeded and
  `llvm-nm` found `PearPlatformExpert::getGMTTimeOfDay` in the development
  kernel. This confirms compilation and linkage only, not correct RTC
  behavior; review CMOS/NMI coordination and validate on the next ISO boot.
- **Reader hardening:** Added an interrupt-safe lock around the CMOS snapshot
  and reject invalid BCD digits. This only coordinates users of that lock;
  other current or future CMOS users and NMI-mask preservation still require
  review. The hardened kernel rebuild and ISO retest remain pending.

## Unfocused Terminal artifact

- On the current 1280×720 two-vCPU ISO boot, launched
  `/Applications/Terminal.app/Contents/MacOS/Terminal`; its focused window
  showed a normal shell prompt. Clicked the desktop below the window at
  approximately (600,590). The traffic lights turned grey and a pale
  T-shaped mark appeared near the upper-left of the terminal content,
  approximately x=22–251 and y=110–230. This reproduces the reported
  unfocused plus-shaped artifact; its cause has not yet been established.
- **Drawing path:** Terminal's inactive cursor calls
  `NSFrameRectWithWidth(NSInsetRect(cursorRect, 0.5, 0.5), 1)`; the
  active cursor instead calls `NSRectFillUsingOperation`. The shared
  AppKit compatibility entry point forwards to
  `NSFrameRectWithWidthUsingOperation`. Inspection of the actual staged
  AppKit binary shows that this build uses the OpenPanels implementation,
  which draws four individual `CGContextFillRect` calls, not the unused
  PureDarwin `NSGraphics.m` implementation's `CGContextFillRects` array.
  Foundation's staged `NSInsetRect` reads and returns four double-precision
  components. The corrupting operation is still unconfirmed.
- **Diagnostic prepared:** Set `PEAROS_DEBUG_FRAME_RECT=1` for a client to
  log the rectangle and width received by AppKit's shared frame entry point.
  This should distinguish bad incoming cursor geometry from corruption
  downstream; a rebuilt ISO and live capture are still required.
- **Live diagnostic and ABI root cause:** With the diagnostic ISO, unfocusing
  Terminal logged `rect=(119.738,0.500 9.840x14.000) width=119.738` even
  though Terminal requests width 1. Disassembly of its call site shows
  `movl $1, %edi` with no floating-point width argument: the staged public
  headers lacked the function prototype, so the compiler treated the
  literal as an integer under the implicit-declaration extension. The
  shared client compatibility header now declares the CGFloat parameter;
  rebuilt-client and live verification remain pending.
- **Rebuilt caller:** The rebuilt Terminal now loads the width into `%xmm0`
  immediately before calling `NSFrameRectWithWidth`; the previous binary
  passed integer 1 in `%edi`. The visual result still requires a live retest.

## Dock menu and Trash retest

- **Activity Monitor current boot:** Launched its executable from the serial
  shell while Finder's View > Sort By menu was open. LaunchServices checked
  it in, logged `win_create frame=160,20 960x640`, and its row-icon drawing
  logged SVG destinations. The menu remained on screen during the captured
  redraw, so the table was not yet visible and scrolling was not tested.
- **Activity Monitor wheel attempt:** After dismissing the menu, the window
  showed 26 processes, with a scrollbar at the right. Sent ten wheel-down
  events over (700,400). The subsequent capture showed only the first row
  and a blank table while its scrollbar remained in the same position;
  the menu bar had also just switched to Activity Monitor. With redraw and
  process refresh still in flight, this does not reliably distinguish
  scrolling failure from incomplete rendering. Captures were rotated through
  `/tmp/opencode/bug-audit-2.ppm` and `bug-audit-1.ppm`.
- **Scroll diagnostics prepared:** The linked OpenBackend dispatches wheel
  events to `_openScrollBy:` on the hit view or an ancestor. The shared
  NSScrollView handler computes an offset from the event delta and clamps it
  to document height. `PEAROS_DEBUG_SCROLL=1` now logs the target, delta,
  document and clip heights, inset, offset and limit, distinguishing event
  delivery from geometry clamping on the next instrumented launch. Framework
  rebuild and live testing remain pending.
- **Measured scale and fix:** In the rebuilt ISO, ten wheel-down events over
  Activity Monitor logged ten `delta=-1.000` calls, advancing offset only
  1 point per event (`max=160`). The shared handler now uses a 10-point step,
  so each notch advances 10 points instead of an imperceptible 1. Needs a
  framework/ISO rebuild and visual retest before marking the report complete.
- **Combined retest so far:** The rebuilt ISO logs `PearPlatformExpert:
  RTC UTC 2026-12-26 18:32:05 mode=0x2`, and the menu bar shows `Sat 26 Dec
  18:33`, matching the host UTC clock. Terminal's content is now dark with a
  readable prompt after the shared positioned-subview fix; on unfocus the
  shared diagnostic reports `width=1.000` and the T-shaped artifact is gone.
  These two fixes are verified and marked in `USERBUGLIST.md`.
- **Terminal width fix prepared:** The live retest showed the unchanged
  Clear Dark profile created a `1256x450` frame and `119x30` grid. The
  upstream profile's 120-column default is the cause; the local patch changes
  only Clear Dark to the conventional 80x24 grid, preserving all other
  profiles. Its patch is applied to the generated compile mirror by
  `scripts/build-desktop-apps.sh`; a corrected build is in progress, so no
  reduced frame size is claimed until the next ISO launch.
- **Terminal width retest:** The next ISO launched the default profile at
  `79×24`; the screenshot `/tmp/opencode/bug-audit-2.ppm` shows the window
  reduced from nearly full screen to a centered, readable 868 px-wide frame.
  The user says this remains slightly too wide, so the planned default is
  being narrowed further to 72×24 and needs another live check.
- **Activity Monitor scroll retest:** In the same ISO, ten events logged
  `delta=-10.000` and advanced the shared offset to 100 of 160 points. The
  scrollbar thumb visibly moved down from the top in
  `/tmp/opencode/bug-audit-3.ppm`. Scrolling now works and the report is
  checked.
- **New toolbar capsule shadow report:** The user observes clipped or absent
  outer shadows on Finder's back/forward navigation capsule and Activity
  Monitor's CPU/Memory/Energy segmented capsule, unlike neighboring capsules.
  This is newly tracked; inspect shared AppKit toolbar-group layer geometry,
  clipping and shadow insets before assuming the affected client code is at
  fault. No fix is established.
- **New Activity Monitor scroll overlap:** In the combined ISO after ten
  wheel events, table rows rendered upward into the titlebar/toolbar area.
  This is distinct from the formerly imperceptible wheel delta and is likely
  in the shared unflipped-document scroll origin/inset calculation. Inspect
  the actual clip/document bounds and row clipping before accepting the
  scale fix; the scroll report must remain open until both movement and
  toolbar clipping are correct.
- **Shared fixes prepared:** At offset 100, process icons were visible at
  screen y=72 and 96, inside the toolbar (y=60–112). OpenControls drew
  headings at the document top. It now subtracts the logical scroll offset
  from the header position, clips rows below the header and converts clicks
  to document coordinates. The toolbar host paints segmented bezels outside
  the child frame clip, as it does for neighboring search controls. Both
  changes and the revised 72×24 default await a combined ISO retest.
- **Combined ISO verification:** The revised Terminal profile launched at
  `frame=80,160 780x360`, down from 1256×450, so the narrower default is
  verified. The two-row capture was an incomplete redraw before the second
  wheel batch reached the table. After selecting Memory and scrolling at
  (700,300) to `offset=160.000 max=160.000`, the complete toolbar remained
  above the headings (y=112–135), with the first partial row clipped at
  y=136 and launchd visible at the bottom. Both Finder's arrows and the
  Activity Monitor tabs showed diffuse shadows beyond their bounds.
- **Activity Monitor Search:** In the same Memory view the 160-point search
  field had a grey rounded fill, rim and outer shadow. The BSD reference shows
  only a magnifier and Search. The host disables the native field bezel but
  both drawing paths ignored that setting. Retest after rebuilding AppKit.
- **Horizontal resize support prepared:** NSScrollView now sizes table
  documents from the sum of column widths, reserves a bottom track only when
  content is wider than the viewport, draws an overlay horizontal thumb, and
  supports thumb dragging. The live resize/scroll test is pending; do not
  mark this new report complete until narrow-then-wide resizing and access to
  the rightmost columns are verified in QEMU.
- **Search and horizontal-scroll live retest:** On the rebuilt ISO, Activity
  Monitor's Search shows only its magnifier and placeholder, with no bezel,
  fill, or host capsule. Resizing the window to its 640 px minimum displayed
  the horizontal scrollbar. Clicking the track near x=755 moved the table to
  later columns (CPU Time, Threads, GPU Time, PID and User); the resulting
  capture is `/tmp/opencode/bug-audit-2.ppm`. Widening to 942 px restored the
  earlier columns and hid the horizontal track; see
  `/tmp/opencode/bug-audit-1.ppm`. Both reports are verified.
- **Segment selection radius report:** Compared the current selected CPU pill
  against the public BSD reference image. The current drawing uses a 12 pt
  corner radius in a 32 pt-high inset, which is visibly less rounded than the
  reference's pill silhouette. The shared segmented-control drawing now uses
  half the selected pill's height (capped at 16 pt).
- **Segment selection live verification:** The fresh 2-vCPU ISO shows the
  selected CPU tab with a full-pill corner radius matching the reference;
  capture: `/tmp/opencode/bug-audit-3.ppm`.
- **Finder sidebar scroll overlap reproduction:** In the same fresh ISO,
  opened `/Applications/pearOS` in Finder and clicked the sidebar scrollbar
  track at approximately (371,530). The list scrolled, but “Shared” moved up
  beneath the traffic lights/titlebar at approximately y=120; lower sidebar
  entries became visible at the bottom. The clip/header relationship needs
  investigation. Capture: `/tmp/opencode/bug-audit-1.ppm`.
- **Duplicate-looking Dock icons:** The stable Dock capture
  `/tmp/opencode/bug-audit-3.ppm` shows two adjacent waveform-style tiles
  immediately before Trash. Dock logs contain one pinned
  `/Applications/pearOS/activitymonitor/Activity Monitor.app` tile, marked
  running, so the second glyph may belong to a different app or an unmerged
  running-app path. Identify both tile paths/labels before changing DockModel.
- **Shared sidebar clipping change prepared:** Unified-toolbar space is now
  reserved in the NSScrollView clip frame, rather than only shifting its
  document bounds. This keeps rows physically outside the toolbar viewport
  while scrolling. Activity Monitor opts out of automatic insets and retains
  its explicit top inset. Rebuild and retest the sidebar and AM together.
- **Sidebar fix live verification:** On the rebuilt 2-vCPU ISO, 20 wheel-down
  events over the Finder sidebar exposed Locations and all seven Tags. The
  first visible row remained below the titlebar/toolbar and did not pass under
  the traffic lights (`/tmp/opencode/bug-audit-2.ppm`).
- **Combined scroll retest:** In the same rebuilt ISO, Activity Monitor's
  process table was scrolled to offset 60/112. Its process rows remained below
  the fixed header at y=112–135; no row entered the toolbar area. The visible
  scrollbar thumb moved accordingly (`/tmp/opencode/bug-audit-1.ppm`).
- **Finder content icon retest:** Opened a fresh Finder window and selected
  Applications. The icon view rendered a blue pearOS folder and the Terminal
  app artwork (capture `/tmp/opencode/bug-audit-1.ppm`). Activity Monitor's
  live process table also displayed distinct process artwork, including Finder
  and generic process documents (`/tmp/opencode/bug-audit-2.ppm`). The
  reported blank-content-icon symptom did not reproduce; this does not claim
  every file type has a bespoke icon.
- **Duplicate-looking Dock icon retest:** In the same live boot, the Dock
  displayed one waveform tile when Activity Monitor was running, and the tile
  log listed `/Applications/pearOS/activitymonitor/Activity Monitor.app` once
  as running. At startup the two pathless entries were Dock structure (the
  separator and Trash), not duplicate Activity Monitor app tiles. No second
  waveform tile reproduced (`/tmp/opencode/bug-audit-3.ppm`).
- **Reference alignment measurement:** Compared
  `https://pearos.xyz/assets/images/bsd/column-light.webp` with the settled
  Finder Applications view from the 1280×720 ISO, cropping each sidebar at its
  window's top-left. Relative to the sidebar pane, item icon/text positions
  were about 8 px too far right, and item centers about 8 px too low. Section
  headings were about 3 px too low. The shared source-list leading inset is
  reduced from 24 to 8 pt; the Finder cell moves item contents up 8 pt and
  group headings up 3 pt, and restores an 8 pt icon-to-label gap. The expected
  screenshot's sidebar is 200 px wide and uses 32 px item steps; the live
  sidebar has the same width and step. These changes need a fresh-ISO
  pixel/layout retest before being accepted.
- **Coordinate-system correction:** The first rebuilt Finder showed the
  horizontal placement aligned, but item contents moved 8 px farther down and
  group labels 3 px farther down. `FCSidebarCell` uses an unflipped local
  coordinate system, so a negative local y offset moves content down on screen.
  The generated patch now uses positive local offsets (+8 item, +3 group);
  the second build and QEMU comparison are pending.
- **Final sidebar alignment verification:** The second build includes the
  corrected Finder patch. In the settled 1280×720 QEMU capture
  `/tmp/opencode/bug-audit-2.ppm`, Python compared dark-pixel bounds in matched
  window-relative crops against `column-light.webp`. Recents ink bounds were
  x=28–101, y=61–73 in the reference and x=27–100, y=62–75 live; Shared was
  x=28–95, y=95–104 vs x=27–93, y=96–106; Applications was x=28–127,
  y=157–170 vs x=27–126, y=158–172. Favorites and Locations heading bounds
  matched exactly at x=25–72, y=135–142 and x=25–75, y=295–302 respectively.
  The sidebar is now within 1–2 px of the reference. A bottom-track click
  exposed the Tags while the scroller clipped rows below the toolbar; no row
  crossed into the title/traffic-light area (`bug-audit-3.ppm`).
- **Selected Recents pill top clipping:** The same aligned ISO's startup
  capture shows the selected Recents grey pill with its top corners clipped.
  Pixel analysis places the pill's top edge at the sidebar row boundary. The
  shared source-list draw code had moved the pill to `rowFrame.minY - 6` while
  aligning text; this extends above the row and into the scroll clip. It is not
  the toolbar/traffic-light reservation: the reservation prevents scrolling
  rows from entering the titlebar, while the selected pill must fit inside its
  row. Restoring the pill to `minY + 2` with height `rowHeight - 4` keeps the
  rounded corners below the toolbar and preserves the 1–2 px glyph/text
  alignment. Rebuild and live retest pending.
- **Selection alignment follow-up:** The rebuilt ISO showed a rounded top,
  but the pill center was about 8 px below the Recents glyph and label. The
  shared source-list highlight was temporarily reduced to 16 px; the latest
  live capture showed it too thin. The source now restores a 28 px row-height
  pill (4 px inset) and centers item contents rather than applying the former
  +8 pt row offset, so the pill and Recents label share the row center. The
  fresh-ISO capture `/tmp/opencode/bug-audit-2.ppm` shows a complete rounded
  pill spanning y=158–185 (28 px) and dark glyph/text centered around y=172.
  The titlebar traffic lights are at y≈122, well above it. The toolbar clip
  reservation is unchanged. Wheel events in this retest did not move the
  Finder sidebar; the earlier scrollbar-track check covered the clip.
- **Finder diagnostic crash:** Sending `viewtree` through the existing
  `/tmp/finder-do` aid with a browser open terminated Finder on both ISOs.
  Serial reported an uncaught `NSException` and signal 6; the rebuilt ISO
  also showed `getAlphaValue` on the stack. Launchd restarted Finder. The
  exception reason was not logged. The diagnostic patch avoids KVC for
  optional alpha and records the class, name, and reason of any probe
  exception. On `pearos-viewtree-live.iso`, two invocations with the
  Desktop browser open wrote `/tmp/viewtree.txt` without restarting Finder
  (PID 4). The second report contained 87 lines, including `FCIconGrid`.
  The caught `NSUndefinedKeyException` identified `PearToolbarButton` and
  the unsupported `alternateImage` key.
- **Desktop item creation:** On the full-height ISO, right-clicked empty
  wallpaper at (1150,315) and clicked New Folder at (1165,330). The popup
  logged `reason=dismiss`; no folder appeared. The serial shell showed
  `$HOME/Desktop` was missing. Creating it and adding a test file from the
  shell succeeded, but the file did not appear on the running desktop and
  New Folder still dismissed without creating anything on retry.
  On the menu-lifecycle ISO, a centered context-menu click logged
  `reason=select`. After creating `$HOME/Desktop` and a test file from
  serial, the same New Folder action displayed both the test file and
  the newly created folder, with inline rename active. The root image
  now provisions the live user's Desktop directory before Finder starts,
  so Finder can attach its existing directory watcher.
  Verified on a clean ISO: New Folder logged `reason=select` and put
  `untitled folder` on the desktop with inline rename active. A subsequent
  shell-created `Desktop-refresh-check.txt` appeared without reopening Finder
  or clicking the desktop (`bug-audit-3.ppm`).
- **Folder artwork:** On the samples ISO, added `example.txt` to
  `/var/root/Desktop/Projects` through the serial shell and confirmed that
  `Photos` remained empty. Both showed blue folder artwork on the desktop.
  Navigating from Recents to Desktop in Finder icon view showed all seven
  labels with blank icon areas, including files and both folders
  (`bug-audit-1.ppm`). Reproduced on the rebuilt ISO after opening
  `/var/root/Desktop` directly in icon mode: the serial listing confirmed
  `Photos` was empty and `Projects` contained `example.txt`, and both icons
  were initially blank in the browser while the desktop artwork was visible.
  On `pearos-viewtree-live.iso`, the browser eventually showed all seven
  icons, with correct blue folders for both `Photos` and `Projects`.
  Comparing the two 60 × 54 pixel icon crops showed they were identical:
  the ordinary folder icon does not change based on whether it contains files.
  The initial blank render and settled view are captured in
  `bug-audit-3.ppm` and `bug-audit-2.ppm`, respectively.
- **Pear-logo menu:** On the samples ISO, clicking the logo at (27, 15)
  repeatedly left the menu closed. AppKit's active menu-bar backend discarded
  clicks in cell zero. The patch routes that cell through the shared popup
  tracker and connects its actions to the installed LaunchServices client
  and TopBar. On the rebuilt ISO, clicking the logo opened the four-item
  menu. Serial confirmed switching in both directions (`pearOS` → `File`
  → `pearOS`) and a second pear click closed it with `reason=toggle`.
  Clicking System Settings logged `reason=select` and started `/usr/bin/open`,
  which returned `Unable to find application with identifier
  'com.apple.systempreferences'`. The bundle is staged, so the failure is in
  bundle-ID lookup. Opening the same bundle by full path returned zero.
  The registry only scanned one level below `/Applications`, while the
  Settings bundle is under `pearOS/settings-cocoa`. The nested-scan patch
  walks organizational folders without following directory symlinks.
  On `pearos-icon-registry-verified-live.iso`, picking System Settings logged
  `reason=select`, followed by `checked in System Settings
  (com.apple.systempreferences)`, and the General window appeared.
  On `pearos-source-list-reuse-live.iso`, Pear Store logged `reason=select`,
  checked in as `com.apple.AppStore`, and opened Discover. Its window
  reports the store service is unavailable on the live system.
  About This Mac and Force Quit still need action checks.
- **System Settings sidebar:** Its General window has the same light-blue
  leading header as Finder (`bug-audit-3.ppm`). Both create an
  `NSSplitViewItem` sidebar, which receives AppKit's shared sidebar material.
  Settings explicitly requests `NSTableViewStyleSourceList` and a clear table
  background, but the active `NSTableView` drawing backend fills every
  unselected row with opaque alternating white and gray. The result is a
  blue header abruptly ending at the search/list area, rather than one
  continuous sidebar material. Source-list table rendering needs to honor
  the requested background and style without changing ordinary tables.
  The first rebuild removed the stripes but exposed a cell reuse bug:
  the plain account row was cached under the column identifier and returned
  to the Settings pane row provider. Keying reuse by the cell's own
  identifier restored visible pane labels on `pearos-source-list-reuse-live.iso`
  (`bug-audit-3.ppm`). The BSD reference
  (`https://pearos.xyz/assets/images/bsd/apps/systemsettings-pearos.webp`)
  confirms the continuous material. The account row, clipped artwork,
  initial selection, and General pane layout are separate parity gaps.
  Serial logged unimplemented `NSTableView` selection setters. The shared
  table patch now handles programmatic selection and posts selection-change
  notifications for mouse selection. On `pearos-source-list-selection-live.iso`,
  opening `com.apple.systempreferences` highlights General on launch.
  Clicking Appearance at approximately (90, 456) left General selected
  in the capture. The account row remains blank, and the fallback tiles
  show solid white blocks where symbols should appear.
  General's content was clipped at 100 points: `SSPage` starts at that
  height and grows in `layout`, but the window renderer went straight to
  drawing. On `pearos-settings-layout-live.iso`, the shared layout pass
  restored the General header, rows, and scrollbar (`bug-audit-1.ppm`).
  Clicking Appearance moved the highlight but left General open
  (`bug-audit-2.ppm`). The table posted the notification without calling
  the delegate method Settings implements.
  Pixel measurement of the reference (803x705, window ~723 pt wide):
  row pitch 32 pt, labels start 62 pt from the sidebar edge, icon tiles
  are 24 pt starting ~27 pt in, the selection pill is dark navy
  (1,1,128) at x 58..235, y 342..373 (32 pt high, ~7 pt radius), the
  search field is a ~6%-black capsule over the tint, the account label
  sits ~22 pt below the search field, the General hero icon is 62 pt
  centered, its title and two-line description are centered, and the
  group cards have no separator rules. Our capture measured labels at
  48 pt, 16 pt icons, a system-blue pill, no search fill, the account
  row overlapping Search, and black separator lines in the cards.
  Root causes found in shared code: `NSRectFillUsingOperation` in
  `OpenPanels.m` ignored its operation and always copied (solid white
  symbol tiles, confirmed by an alpha trace: tinted symbol bitmap
  corners 255,255,255,255 vs tile corners 0,0,0,0); `NSTableView`
  has no source-list leading inset or navy selection; `NSTextField`
  drawing ignores alignment and wrapping; clearing `headerView`
  removed the reserved header band the rows were laid out under.
  Fixes are staged in patches 0091/0092/0093 and app patch 0074;
  live retest on `pearos-settings-measured-live.iso` is pending.
  On that ISO (`bug-audit-1.ppm`): account row clear of Search, navy
  rounded pill, 24 pt glyph tiles, centered General title, gray cards
  with no separators, sidebar navigation to Desktop & Dock and back
  (trace: `pear-table-mouse` below=279 selected the clicked row).
  Remaining on that capture: the description still did not wrap
  (`drawInRect:` is single-line in this backend; the framesetter
  `drawWithRect:` path is required), "Pear Intelligence & Siri" ran
  under the scrollbar, and the Search field's right edge reached the
  scrollbar (reference field is ~176 pt, ending ~14 pt before the
  sidebar edge). Clicking General's About row did nothing: the hit
  view is the row's `NSTextField` label, whose non-editable
  `mouseDown:` forwards to `nextResponder`, but this backend's
  `NSResponder` never falls back to the superview, so the click died
  in the label instead of reaching `SSRow`. The responder-chain,
  wrap-draw, truncation-reserve, and search-width fixes (0091/0092,
  app patch 0075) await retest on
  `pearos-settings-responder-live.iso`.
  On `pearos-settings-insets-live.iso` (`bug-audit-1.ppm`): the account
  subtitle fits fully, the selection pill is navy with rounded corners
  on both sides (measured x 28..183, corners curving over ~6 px), and
  the table now fits its clip width so nothing runs under the
  scrollbar. The description wrapped but with its two lines reversed
  (unflipped text context), and the 162 pt search field still ended
  exactly at the scrollbar's left edge (measured fill to x=205,
  scrollbar from x=206): the visible sidebar is ~193 pt wide, so the
  field is now 146 pt. The About-row click still did nothing despite a
  correct responder chain (NSTextField>SSRow>SSGroup>SSPage>...);
  label `mouseDown:` tracing is staged in the same patch series.
  The Search area also showed a white strip. Settings explicitly clears
  `headerView`, but the backend logged the setter as unimplemented and
  drew a light header anyway. The next build honors the cleared header,
  calls the selection delegate, and uses delegate row heights and shared
  view drawing for the account row. These changes await live verification.
  The reference also shows rounded blue sidebar selections and soft gray
  rounded cards behind General's rows (About, Software Update, Storage).
  The shared source-list renderer now draws an inset rounded selection;
  the view renderer calls `updateLayer` so the existing Settings group
  views can set their own card background.
- **Desktop file artwork:** The samples ISO showed the same black document
  glyph for `Welcome.txt`, `Notes.txt`, and `budget.csv`; `photo.png` rendered
  as a thumbnail. The shared NSWorkspace fallback now uses full-color page
  artwork for documents. The rebuilt ISO showed white pages and preserved
  the PNG thumbnail, but `budget.csv` still used the same lined page as the
  text files instead of the intended grid. On `pearos-icon-registry-live.iso`,
  Finder logged `resource type=public.data` for `budget.csv` and passed
  `public.comma-separated-values-text` to the resolver instead. QEMU showed
  the grid on the desktop and in Finder, distinct from the text pages;
  `photo.png` retained its thumbnail (`bug-audit-2.ppm`).
  The 128-point icon callbacks for all seven entries ran on the main
  thread before Finder reported the browser ready. The first-draw patch
  stores those images immediately and keeps redraw callbacks deferred.
  On a fresh `pearos-icon-registry-verified-live.iso` boot, all seven icons
  were visible at the first browser-ready capture (`bug-audit-1.ppm`).
- **Additional submenu coverage:** On the samples ISO, hovering Sort By in
  the desktop context menu opened its choices. Hovering Options in the Dock
  Apps tile context menu opened Keep in Dock, Open at Login, and Show in
  Finder without a click.
- **Populated Finder submenu still missing:** On the latest two-vCPU live
  session, selected `Terminal.app` in Finder's Applications view, opened File,
  and hovered Open With. The menu item became blue and displayed its submenu
  chevron, but no child menu appeared after the stable-screen wait. Captured
  in `/tmp/opencode/bug-audit-1.ppm`. This is distinct from the earlier
  no-selection test. Finder expects `menuWillOpen:` to fill Open With for
  the selected path, but the shared popup backend was snapshotting rows
  without calling its delegate. The AppKit patch calls both preparation
  callbacks before snapshotting rows and checks for an empty child afterward.
  On the rebuilt ISO, selected `Desktop-QEMU-check.txt` in Finder Recents
  and hovered File > Open With. The “Other…” child opened without a click
  (`bug-audit-1.ppm`).
- **Finder Open With listed only the default app:** On a two-vCPU ISO boot,
  created `Hover-Probe.workflow` on the Finder desktop with `touch`, selected
  it, clicked File at (129,15), and moved the pointer to Open With at (421,240)
  without clicking. The child opened to the right but showed only Automator
  and “Other…”. The staged Automator and Automator Installer bundles both
  declare `workflow` as an Editor extension. The shared LaunchServices
  registry kept only the first application claim and wrapped the default
  URL in a one-element array. It now retains distinct claims and lists the
  default first, followed by the other extension and matching type claims.
  The rebuilt ISO opened the submenu on hover at the same coordinates and
  displayed Automator, Automator Installer, and “Other…”.
- **Menu-bar dropdown overflows the Dock:** With that file selected at
  1280×720, Finder's File popup allocated a 342×988 window starting at
  screen y=30. The capture showed the last visible rows behind the Dock
  and the remaining actions below the display. The shared popup now scrolls
  the rows within a bounded viewport. On the rebuilt two-vCPU ISO, the File
  popup was 342×614 from screen y=30 to y=644, with the Dock starting at
  y=648. Wheel-down exposed Find and Find by Name; wheel-up restored the
  first row, and hovering Open With still opened both registered handlers.
- **Populated Finder submenu:** On the existing two-vCPU diagnostic boot,
  opened Finder's View menu and hovered Sort By at approximately (270,203)
  without clicking. After delayed compositing, a populated submenu opened to
  its right with None, Name, Kind and other sort choices; captured in
  `/tmp/opencode/bug-audit-1.ppm`. This demonstrates hover opening for this
  submenu, but does not establish behavior for nearly all other submenus.
- **Finder submenu audit interrupted:** Opened Finder View, which listed
  Sort By and other submenu arrows. An initial hover attempt followed a
  delayed toggle that had already closed the menu, so it cannot establish
  submenu behavior. Reopened View; its popup was logged, but QEMU then
  exited with host process status -9 before the hover could be tested.
  No conclusion about populated application submenus is warranted.
- **Current wheel audit:** With Finder focused on `/` in the same 1280×720
  boot, sent ten wheel-down events over the populated file grid at (750,450).
  Once the delayed redraw settled, the top folder row moved upward by about
  10 pixels (Applications label from y≈250 to y≈240). The wheel is therefore
  delivered in this view, but moves roughly one pixel per event in this
  attempt. This does not verify Activity Monitor's table scrolling.
- **Current single-boot audit:** Right-clicked the Pear Store tile at
  (959,680); Dock logged a 120×87 menu at (900,551). Moving the pointer
  to (950,594) highlighted Options and opened its submenu. Moving to
  (1080,638) highlighted Show in Finder, the row actually under the pointer,
  rather than Keep in Dock. A subsequent click was sent, but Finder launch
  and compositing were still in progress and the resulting action was not
  established; this is evidence for hover alignment only, not selection.
- **Selection follow-up:** Reopened the Pear Store menu and hovered Options;
  the submenu showed Keep in Dock checked. Clicked that top submenu row at
  (1070,593). After the redraw completed, the Pear Store tile disappeared
  from the Dock, consistent with unpinning the nonrunning application.
  Together with the matching row highlights above, this did not reproduce
  the reported vertically reversed Dock menu hit testing.
- In `verify75`, Activity Monitor appeared as a running unpinned Dock tile.
  Its right-click menu showed Quit; selecting it logged a quit notification
  for PID 24, closed the window, and removed the unpinned tile. The menu and
  quit capture took time to finish compositing under emulation.
- In the same session, six wheel-down events over Activity Monitor and a
  second five-event attempt did not visibly move its scrollbar. The process
  table refreshed and reordered independently, so row changes alone cannot
  establish whether the wheel scrolled. Finder File > Open With highlighted
  on hover without displaying a submenu while no file was selected; a
  populated submenu still needs testing.
- In `verify72` (1280×720 ISO, two vCPUs), right-clicking Pear Store logged a
  menu panel at (900, 551), size 120×87, but the capture showed wallpaper at
  that location. Clicking Trash subsequently logged `open folder in Finder
  /var/root/.Trash` and Finder reported `browser ready` for that path.
- The Dock menu's `CATextLayer` nodes were rejected by the QuartzCore commit
  encoder. After replacing them with image-backed `CALayer` text, the desktop
  apps build succeeded and `verify73` displayed the Pear Store menu at the
  expected location. Hovering Options at (950, 594) highlighted that row and
  opened its submenu; hovering Show in Finder at (1080, 638) highlighted the
  corresponding submenu row. Submenu activation and Quit remain to be tested.
- Evidence: `/tmp/verify73-dock-menu.ppm`, `/tmp/verify73-dock-hover.ppm`,
  and `/tmp/verify73-dock-submenu-hover.ppm`.
- The image-backed text was initially stretched to the full menu-row width,
  visibly widening short labels such as Options and Open. In `verify74`, those
  labels retained their natural proportions after preserving each text image's
  intrinsic layer size (`/tmp/verify74-dock-menu.ppm`).

- [x] - BUG-001: Finder's red close button does not close the window
- **Issue Details**: On the fresh local ISO in a 1024×768 TCG VM, the Finder
  Recents window was visible. Left-clicked its red close control at approximately
  (275, 195) twice. The serial log recorded mouse down/up at that exact position
  both times, but the window remained. Clicking the adjacent yellow minimize
  control did hide the same window, and clicking Finder in the Dock restored it.
- **Expected:** Clicking the red control closes the current Finder window while
  Finder remains running.
- **Actual:** The window remains visible after repeated clicks. Serial evidence:
  `00:05:50.434 ... mouse down at (275,195)` / `00:05:50.456 ... mouse up`,
  repeated at `00:06:18.629` / `00:06:18.645`.
- **Retest:** On the current 1024×768 ISO, used QEMU's VirtIO tablet to click
  the visible red control at `(274,146)`. The Recents window closed, Finder
  remained running, and clicking Finder in the Dock reopened the window. The
  earlier `(275,195)` coordinate fell in the window body on this layout, not on
  the red control; no product-code change was needed.

- [x] - BUG-002: Finder's default window is clipped beyond the right screen edge
- **Issue Details**: At 1024×768, Finder's Recents window consistently appeared
  with its left edge near x=260 and its right edge beyond x=1024; the right
  border and rounded corner were not visible. The same placement returned after
  minimizing and restoring the window from the Dock.
- **Expected:** A newly opened/restored window should fit within the current
  display bounds or be positioned so the whole window can be reached.
- **Actual:** The normal-size window is partially off-screen. Serial markers
  reported `finder: browser ready visible=1 path=fc:Recents` at 00:05:02 and
  again after Dock restore at 00:06:47.
- **Retest:** On a fresh ISO with the rebuilt AppKit and matching source-built
  CoreGraphics/Onyx2D staged, opened Finder in a 1024×768 VirtIO GPU/tablet VM.
  The Recents window's rounded frame was fully visible, spanning approximately
  x=51–973; the `finder: browser ready visible=1 path=fc:Recents` marker appeared.

- [x] - BUG-003: Finder Recents window renders no usable browser contents
- **Issue Details**: The visible Finder window showed only the `Recents` title
  above a uniform dark/black body; no sidebar, toolbar, rows, or empty-state
  message appeared. Left- and right-clicking in the body did not expose or
  change any content. Finder nevertheless logged
  `finder: browser ready visible=1 path=fc:Recents`.
- **Expected:** Finder should render its browser controls and either the
  Recents contents or a clear empty-state, with available content responding
  to pointer interaction.
- **Actual:** The browser body stays blank. Startup serial includes
  `open: unimplemented -[NSScrollView setScrollerStyle:]`,
  `open: unimplemented -[NSOutlineView setHeaderView:]`,
  `open: unimplemented -[NSOutlineView expandItem:]`,
  `open: unimplemented -[NSOutlineView numberOfRows]`, and
  `open: unimplemented -[NSOutlineView deselectAll:]`.
- **Retest:** Rebuilt the shared AppKit framework and Finder into a fresh
  1024×768 VirtIO ISO, then opened Finder from the Dock in QEMU. The Recents
  window rendered its toolbar, sidebar rows and tag indicators, plus a centered
  `No Recent Items` message. Clicking the `root` row selected it and showed
  `Library`; clicking `/` selected that row and displayed the root directory
  entries (`Applications`, `Library`, `System`, and others). The final settled
  screenshot showed the `/` title, selected sidebar row, and populated browser.

[x] - BUG-004: Finder Window-menu Zoom leaves the clipped window unchanged
- **Issue Details**: With the normal-size Finder window visible, opened the
  Window menu and clicked its `Zoom` item. The popup selected and closed, but
  the window remained at the same clipped position and size. The green titlebar
  control did maximize the window in a separate interaction.
- **Expected:** Selecting Window → Zoom should resize/reposition the current
  window to its zoomed frame and keep it within the display.
- **Actual:** No visible geometry change occurred. Serial recorded
  `open: menu popup close title=Window windows=0 reason=select` after the
  Zoom selection.
- **Retest:** Rebuilt shared AppKit and booted the resulting ISO in a 1024×768
  VirtIO QEMU VM. Finder began at its normal frame (about 922×470, within the
  screen). Selecting Window → Zoom closed the popup with
  `reason=select`; the settled screenshot showed Finder expanded to the
  display bounds. Clicking the green zoom control restored the original frame.
  AppKit now restores the previously key visible window after a modal menu
  closes, so the untargeted Zoom action reaches Finder rather than the popup.
  Repeated on a fresh QEMU boot: Window → Zoom highlighted on hover, then
  selected; WindowServer logged the Finder frame changing from 920×468 to
  `0,30 1024x738`, and the screenshot showed the window expanded to the display.

- [x] - BUG-005: Right-clicking the Finder desktop background opens no context menu
- **Issue Details**: On the desktop with no foreground Finder window, right-
  clicked the wallpaper near the center of the screen. The pointer event
  completed, but the desktop remained unchanged and no contextual menu appeared.
- **Expected:** A desktop context menu should appear at the pointer with
  applicable Finder actions.
- **Actual:** No menu or other visible response appeared.
- **Retest:** Rebuilt AppKit into a fresh 1024×768 VirtIO ISO and right-clicked
  the center of Finder's wallpaper desktop. The context menu appeared at the
  pointer with `New Folder`, `Get Info`, `Change Wallpaper…`, and other
  desktop actions; serial recorded `open: menu popup open title=New Folder`.
  The shared AppKit backend now preserves right-button event types and routes
  them through the clicked view's `menuForEvent:` implementation.

[x] - BUG-006: Desktop drag-selection marquee is displaced from the pointer path
- **Issue Details**: A left-button hold was replayed through QMP absolute pointer
  events on the wallpaper, from approximately (300, 300) to (500, 500). While
  held, the visible selection marquee spanned about (298, 136) to (499, 338),
  while the cursor was near (500, 507). Thus the marquee was vertically offset
  from the mouse path. The user independently reported that a held desktop
  drag made the selected area move in the opposite vertical direction. In my
  replay the marquee moved downward with the pointer but remained displaced;
  the reported reversed direction was not confirmed. A later capture after
  release showed the marquee cleared.
- **Expected:** The selection marquee should originate at the pointer-down
  location and track the pointer-up location in the same screen coordinates.
- **Actual:** The reproduced marquee was displaced upward by roughly 162 px.
  The serial log records mouse-down at `(299,299)` at `00:14:48.422` and
  mouse-up at `00:14:50.022`.
- **Retest:** On the rebuilt 1024×768 ISO, used QMP absolute-pointer events to
  hold the left button from `(300,300)` to `(500,500)`. The live marquee began
  at the press point and ended at the pointer, with no vertical offset; after
  release the marquee cleared. This verified the shared AppKit flipped-view
  coordinate conversion against the desktop selection path.

[x] - BUG-007: Calculator ignores digit input
- **Issue Details**: Opened Calculator from the Dock; serial confirmed
  `path=/Applications/pearOS/calculator/Calculator.app` as a Foreground app.
  Its display showed `0`. Repeatedly left-clicked the visible `2` button near
  (278, 585), including one direct QMP absolute-pointer/button-down/button-up
  sequence, and also sent the keyboard character `2`. The Calculator display
  remained `0` after each attempt. The pointer was visibly positioned over the
  `2` button in the captured screen.
- **Expected:** Clicking a digit button (or typing a supported digit) should
  update the Calculator display.
- **Actual:** The display stays at `0`; no digit is entered. Serial continued
  to identify Calculator as the Foreground app during the interactions.
- **Retest:** Rebuilt AppKit into a fresh 1024×768 VirtIO ISO. Clicking the
  visible `2` button changed the display from `0` to `2`; typing `3` then
  changed it to `23`. AppKit now converts window points into each control's
  local flipped coordinates for mouse-up hit checks, and routes keyboard events
  through `NSApplication -sendEvent:` before the normal responder fallback.

[x] - BUG-008: Finder menu-bar popups are not visible when opened
- **Issue Details**: On a fresh TCG boot, clicked Finder's `File` and then
  `Edit` menu-bar items. Serial recorded `open: menu popup open title=File
  windows=1`, followed by `open: menu popup close title=File windows=0
  reason=switch` and `open: menu popup open title=Edit windows=1`. After each
  click and a settled-screen wait, the screenshot still showed only the
  wallpaper, menu bar, and Dock; no dropdown was visible beneath either menu.
- **Expected:** Opening a menu-bar item should display its popup and menu
  commands on screen.
- **Actual:** The menu controller reports a popup window open, but no menu
  contents are rendered in the captured desktop.
- **Retest:** On a fresh 1024×768 VirtIO QEMU boot, clicked File and Edit in
  Finder's menu bar. Waited for AppKit's `presentation wid=...` ordering marker
  before capturing each screen; both screenshots showed the corresponding
  dropdown and readable commands. Escape dismissed Edit. The earlier settled
  capture had been taken before popup ordering/compositing completed, so it
  showed the previous desktop frame; no code change was needed for this report.

- [x] - BUG-009: TextEdit does not display or accept typed document text
- **Issue Details**: Launched TextEdit from the Dock and waited for its
  `Untitled` window. Clicked in the document body near (297, 177), then typed
  `pearOS audit text` through QEMU keyboard input. The app was visibly active
  (TextEdit menu bar and active titlebar controls), but the body stayed blank
  and no insertion caret or typed text appeared. Startup serial included
  `open: unimplemented -[NSTextStorage_concrete fixAttributesInRange:]`,
  `open: unimplemented -[NSTextContainer initWithContainerSize:]`, and
  `TextEdit: the window is made without part of its views (-[__NSCFArray
  addObject:]: object is nil)`.
- **Expected:** A new document should present an editable text area and show
  characters entered after clicking in the document.
- **Actual:** The document remains an empty dark rectangle after typing; the
  expected text is not rendered.
- **Retest:** Rebuilt shared AppKit and TextEdit, staged a fresh UEFI ISO, and
  launched TextEdit from the Dock in a 1024×768 VirtIO QEMU VM. The new
  `Untitled` window rendered its document area with an insertion caret. Clicking
  the body and typing `pearOS audit text` displayed the complete phrase and a
  caret after the final character. The guest serial had no missing TextKit
  initializer, hit-test, or storage-attribute selector/assertion. AppKit now
  aliases `initWithContainerSize:` to its TextKit 1 size initializer and uses
  PureDarwin's available glyph-range APIs for pointer hit testing and caret
  placement.

- [x] - BUG-010: Activity Monitor's process table has no visible entries
- **Issue Details**: Launched Activity Monitor from the Dock. Its window showed
  alternating empty table-row bands and CPU statistics (`Threads: 57`,
  `Processes: 24`) but no process names or row values. Clicking a row only
  highlighted the otherwise blank row; right-clicking it exposed no menu.
  Serial reported `open: unimplemented -[NSTableView sortDescriptors]` and
  `open: unimplemented -[NSTableView reloadData]`.
- **Expected:** Activity Monitor should populate its process table and allow
  the displayed rows to be inspected or sorted.
- **Actual:** The process count is nonzero, but the table contains no visible
  entries or column values.
- **Retest:** Rebuilt AppKit, staged a fresh ISO, and opened Activity Monitor in
  a 1024×768 VirtIO QEMU VM. The process table displayed names and metric values
  (including Activity Monitor, WindowServer, launchservicesd, and Finder), with
  the bottom summary showing `Threads: 54` and `Processes: 23`. AppKit's shared
  NSTableView drawing path now reads view-based data-source cells as well as
  legacy object values, draws column headers, and provides reload and sorting
  compatibility. The table rows were visibly populated in the final screenshot.

- [x] - BUG-011: App windows can extend beyond the right display edge
- **Issue Details**: At 1024×768, the Activity Monitor window's left edge was
  around x=159, while its right border and rounded corner were beyond x=1024.
  A separate Console window reported `frame={{140, 235}, {1000, 500}}` and
  was also visibly clipped at the right edge. The clipping remained after
  clicking inside each window.
- **Expected:** A newly opened window should fit within the display or expose
  a usable way to reach its full contents.
- **Actual:** Right-side portions of normal app windows are outside the
  visible framebuffer and cannot be inspected.
- **Retest:** Rebuilt AppKit and booted a fresh 1024×768 ISO in QEMU. Activity
  Monitor's original 960-pixel-wide window was clamped to fit with a visible
  margin on both sides (approximately x=51–1012); the titlebar, controls,
  process table, and summary panel were all visible. The shared backend now
  clamps oversized/off-display initial window frames against the live display
  bounds and updates the AppKit content frame to match WindowServer geometry.

- [x] - BUG-012: Console window activation leaves Finder in the TopBar
- **Issue Details**: Launched Console from the Dock. Serial reported
  `Console[28] console: window ready visible=1` and later
  `pid=28 type=Foreground path=/Applications/pearOS/console/Console.app`.
  The Console window was in front with colored active window controls. Clicked
  inside its content area; the window remained active, but the TopBar continued
  to show Finder and Finder's `File`, `Edit`, `View`, `Go`, `Window`, and
  `Help` menus rather than Console's menus.
- **Expected:** The TopBar should display the menus for the active foreground
  application.
- **Actual:** Console is foreground and its window active, but the TopBar
  remains associated with Finder.
- **Retest:** On a fresh 1024×768 ISO, launched Console and clicked its content
  area. The TopBar changed from Finder's `Finder / File / Edit / View / Go /
  Window / Help` to Console's `Console / File / Edit / Action / View / Window /
  Help`, while the Console traffic lights became active. AppKit now re-sends
  the active application's menu-bar handover when the key window changes,
  including when menu title positions happen to match the previous app's.

[x] - BUG-013: Console shows no log entries in either message view
- **Issue Details**: Console opened with `All Messages` and `Errors and Faults`
  tabs visible, but its sidebar and message area were empty. Clicked in the
  message area and on the `Errors and Faults` tab; neither action produced
  visible log rows or details. Serial confirmed
  `Console[28] console: window ready visible=1 frame={{140, 235}, {1000, 500}}`.
- **Expected:** Console should display available system messages and update
  the message list when switching between All Messages and Errors and Faults.
- **Actual:** Both the sidebar and log detail area remain blank despite the
  running system and the available message-view controls.
- **Retest:** On a fresh QEMU ISO, Console loaded 587 XNU records via
  `proc_kmsgbuf` without enabling legacy logging. Errors and Faults displayed
  `PearRamfb: RAMFB setup failed`; All Messages restored 587 rows. After Start
  and a guest `uname -a`, the count rose to 590. AppKit now skips hidden
  subtrees during rendering and hit testing and avoids drawing offscreen rows.

[x] - BUG-014: Clicking Activity Monitor in the Dock does not reopen its closed window
- **Issue Details**: Closed Activity Monitor with its red titlebar control.
  Later left-clicked the Activity Monitor Dock icon twice and waited over 20
  seconds. Serial continued to list `path=/Applications/pearOS/activitymonitor/
  Activity Monitor.app` as a Foreground app, but no Activity Monitor window
  reappeared; the desktop remained visible. The user reports that this behavior
  can also occur with other Dock apps; this pass reproduced it with Activity
  Monitor.
- **Expected:** Activating a running app with no open windows from the Dock
  should reopen or present an app window.
- **Actual:** The app is still reported as Foreground, but clicking its Dock
  icon leaves the display with no Activity Monitor window.
- **Retest:** On the QEMU ISO, the red control removed the window. One Dock
  click restored the window and menu in the same process. Serial confirmed
  `Activity Monitor[24] appkit-ls: reopened primary window Activity Monitor visible=1`.

[x] - BUG-015: Dragging Finder's lower-right edge does not resize its window
- **Current general-resize retest:** In the current 1280×720 two-vCPU boot,
  the Finder window initially spanned approximately (180,96)–(1100,616).
  Pressed near (1098,612), dragged to approximately (999,540), and released
  using QMP absolute tablet events. After compositing settled, its right edge
  was at approximately x=1002 while the left edge remained at x=180; the
  bottom remained near y=616. Horizontal resizing therefore works in this
  attempt, but this does not establish vertical/corner behavior or whether
  a minimum height constrained the result.
- **Later settled frame:** The same corner drag eventually finished drawing
  at approximately (180,96)–(1002,544): the top-left stayed fixed and both
  width and height decreased by about the requested amounts. The intermediate
  frame above was captured before the vertical resize finished compositing.
  A subsequent attempted bottom-edge growth began at the old y=612 location,
  outside the now-shorter window, and is not evidence about that edge.
- **Issue Details**: On the 1280×800 desktop, the normal-size Finder Recents
  window occupied approximately x=259–1181 and y=107–576. Used absolute QMP
  tablet input to press the left button at the lower-right edge near (1178,573),
  move to (1078,499) while held, and release. The cursor visibly reached the
  new position, but the Finder frame did not change during or after the drag.
  Serial recorded `00:21:38.979 ... mouse down at (1178,573)`.
- **Expected:** Dragging the lower-right resize edge inward should shrink the
  window and move its lower-right corner with the pointer.
- **Actual:** The pointer moved about 100 px left and 74 px up while the
  window remained approximately 922×469 px at the same position.
- **Live retest:** On a fresh 1024×768 QEMU ISO, Recents started at about
  922×469. With the left button held, two successive QMP moves shrank it to
  872×432 and then 822×395. The upper-left corner stayed at (51,63).
  After release and moving the pointer away, the frame remained 822×395.

- [x] - BUG-016: Finder folder-state saves throw a Foundation KVC exception
- **Issue Details:** On the fresh diagnostic UEFI ISO at 1280×800, opened
  Finder windows for `/System` and `/Applications`. Clicking a Finder toolbar
  view-mode control triggered a run-loop exception while saving the folder's
  `.DS_Store` state. This is a directly reproduced shared-runtime failure on
  Finder's save path and is relevant to the reported flaky close-after-restore
  case, which also saves folder state during `windowWillClose:`.
- **Expected:** Standard KVC collection-operator paths used during folder-state
  serialization should return their aggregate and complete the save without
  interrupting the AppKit event.
- **Actual:** The click raised
  `NSUndefinedKeyException: [NSNumber valueForKey:] this class is not key value
  coding-compliant for the key @min`. The diagnostic stack identifies
  `FCDSStore write` → `FCBrowser saveFolderState` → `FCBrowser setViewMode:` →
  `PearToolbarHost activateToolbarItem:`. Foundation's
  `NSObject valueForKeyPath:` splits `@min.self` into ordinary KVC lookups,
  leaving `@min` to be resolved as an NSNumber key.
- **Reproduction Evidence:** The QEMU serial trace at the toolbar click recorded
  event type 3 for Finder window 11, followed by the full exception stack and
  `CFRunLoop: a block raised NSException, carrying on`.
- **Fix/Retest:** Added the standard Foundation KVC array/set collection
  operators, including the `@min`/`@max` aggregate paths used by
  `@min.self`. The unified build rebuilds the pinned PureDarwin Foundation
  derivation before compiling or staging clients; the staged
  `libFoundation.dylib` SHA-256 matched the rebuilt provider.
  On a fresh 1280×800 UEFI ISO with two vCPUs and a VirtIO tablet, opened
  `/System` and `/Applications`, minimized both windows, restored each from
  its Dock tile, and closed each restored window with one click on its red
  close control. The screen returned to the remaining window and then the
  desktop. A toolbar view-mode change on `/System` also exercised the original
  folder-state save path. The patched guest serial contained no
  `NSUndefinedKeyException`, `@min` lookup failure, or AppKit event exception.
- **Evidence:** The live retest completed the two-window minimize/restore/close
  sequence and toolbar save without an exception. Screenshots:
  `build/test-artifacts/bug-016-two-windows.ppm` and
  `build/test-artifacts/bug-016-close-sequence-final.ppm`.

- [x] - BUG-017: Calculator crashes when evaluating a result
- **Issue Details:** On the fresh 1280×800 UEFI ISO, opened Calculator from
  the Dock and entered `2 + 2` with its visible buttons. The expression display
  showed `2+2`. Clicking the equals button near (385,670) immediately
  terminated Calculator; the serial trace recorded the mouse-up at
  `00:09:52.913`. The desktop remained visible, and the Dock changed Calculator
  to not running.
- **Expected:** Evaluating `2 + 2` should display `4` and leave Calculator open.
- **Actual:** The guest aborted with signal 6. Before the abort, the runtime
  reported `-[NSNumberFormatter setRoundingMode:]` as an unrecognized selector.
  The stack is `-[CalcEngine format:]` → `-[CalcEngine equals]` →
  `-[CalcController press:]` → AppKit `NSButton mouseUp:`.
- **Evidence:** QEMU serial log
  `build/test-artifacts/bug-017-calculator-crash-serial.log`, lines around
  `00:09:52.907` and the crash stack at lines 1348–1376. The post-crash
  framebuffer is `build/test-artifacts/bug-017-calculator-crash.ppm`.
- **Fix/Retest:** Added the standard seven-mode
  `NSNumberFormatter.roundingMode` API to the shared PureDarwin Foundation
  provider, using `NSDecimal` rounding and preserving requested minimum
  fraction digits. The unified build completed all 132 app targets and passed
  staged dependency verification for 317 Mach-O binaries. The staged
  `libFoundation.dylib` SHA-256
  (`075e1556860045f6711dba970f69cca471534ef361f3643a9279c9eb1db7d647`)
  matched the rebuilt provider.
  On the fresh bootable ISO
  `build/pearos-calculator-rounding.iso` (SHA-256
  `667c93c571ddc3963315d26e99064a7b4d2e3809350cd00984c6b523cfa4ead6`),
  booted UEFI QEMU at 1024×768 with two vCPUs and a VirtIO tablet. Calculator
  checked in as a foreground app. Entered `2 + 2` with the visible controls and
  clicked equals; the window displayed the expression `2+2` and result `4`.
  QEMU `query-status` still reported the VM running, and the serial trace had no
  `-[NSNumberFormatter setRoundingMode:]` unrecognized-selector entry or
  `CRASH signal` after evaluation.
- **Evidence:** Fresh result screenshot:
  `build/test-artifacts/bug-017-calculator-rounding-verified.ppm`
  (1024×768). The pre-fix abort and stack are preserved in
  `build/test-artifacts/bug-017-calculator-crash-serial.log`, lines 1348–1376.

- [x] - BUG-018: Unpinned applications reportedly fail to open
- **Issue Details:** The user reports that many applications not pinned in the
  Dock do not open and crash. The report does not name the affected apps or say
  whether they were opened from Finder, Spotlight, the Dock, or a shell. The
  user has since identified Calendar, Mail, and Maps as affected and clarified
  they launched the app executables directly from Terminal.
- **Reproduction and retest:** The first attempt used an older ISO where
  `/usr/bin/open` was absent; `open -a Calendar` therefore returned
  `bash: open: command not found` and was not valid evidence for the reported
  route. The unified build now builds and stages pearOS-bsd LaunchServices'
  `opentool`, with `_LSOpenApplication` weakly imported so the client can also
  run against this image's optional service API.

  The clarified route was tested from the visible GUI Terminal on fresh
  `build/pearos-bug018-weak-open-import.iso` boots using one 2-vCPU UEFI QEMU
  VM at a time (q35, Haswell, 1024×768 VirtIO GPU). The Terminal executable
  reported ready before entering each bundle executable:

  ```text
  /Applications/pearOS/calendar/Calendar.app/Contents/MacOS/Calendar
  /Applications/pearOS/mail/Mail.app/Contents/MacOS/Mail
  /Applications/pearOS/maps/Maps.app/Contents/MacOS/Maps
  ```

  Calendar checked in as `com.apple.iCal`, appeared as running in the Dock, and
  rendered its month window. Mail appeared as running and rendered its
  `Inbox (Read Only)` window. Maps checked in as `com.apple.Maps`, appeared as
  running, and rendered its Places/Pinned/Guides/Routes window. Maps' blank
  map canvas and online-service placeholder are expected while the separate
  MapKit data-provider task remains open; they are not an application launch
  failure. Calendar and Maps also print existing unimplemented-selector
  diagnostics, but all three remained alive with visible windows and no
  dyld missing-symbol abort, crash marker, or exception during observation.

  For the background-capable Terminal retest, Calendar and Maps were entered
  with a trailing `&` so the Terminal shell returned to its prompt; this did
  not change the directly executed bundle binary. Mail was also observed in a
  separate fresh-ISO Terminal run with its Inbox visible.
- **Evidence:** Maps window capture:
  `build/test-artifacts/bug-018-maps-terminal.ppm` (1024×768). Dock state and
  boot serial trace:
  `build/test-artifacts/bug-018-terminal-serial.log` (Calendar running at
  line 1131; Calendar and Maps running at lines 1254–1255). The Calendar and
  Mail windows were also captured live through QEMU MCP during the sequential
  Terminal run.

- [ ] - BUG-019: Finder and Activity Monitor content icons are missing
- **Live icon retest (current appearance ISO):** On a 1280×720, two-vCPU
  UEFI boot, opened Finder and selected `/` in its sidebar. The initial
  settled capture showed directory labels without their artwork; clicking
  the Applications item at approximately (455,248) triggered a redraw and
  the root directory then displayed blue folder icons for Applications,
  bin, Library, System, and the other visible directories. The sidebar
  symbols were also visible. This confirms folder icons can render but
  exposes a delayed/incomplete initial repaint; it does not verify document
  file-type icons or establish that every missing-icon report is resolved.
- **Document-type follow-up in the same boot:** Created `note.txt`,
  `page.html`, and `data.json` in a temporary guest folder and navigated
  there in Finder. After the asynchronous redraw completed, all three files
  displayed an icon; each used the same generic black document artwork.
  This verifies that these three document entries are not blank, but does
  not establish correct type-specific icons or coverage in other apps.
- **Current retest (`verify75`):** Activity Monitor's Stop toolbar button now
  displays the intended circled X, and Finder, Dock, and Activity Monitor
  process icons are visible. The earlier note about the Stop glyph is outdated;
  file-type coverage remains unverified.
- **Latest shared-provider verification:** Fixed the NSWorkspace load order in
  `0072-nsworkspace-load-icon-provider.patch`: resolve IconServices classes
  only after loading their framework. Previously a nil class short-circuited
  the load itself in clients without a preloaded provider. Rebuilt AppKit,
  the root image and ISO successfully, then booted `verify64` with two vCPUs.
  Finder's populated `/Applications/pearOS/activitymonitor` folder displayed
  the Activity Monitor pulse icon and sidebar glyphs
  (`/tmp/verify64-finder-icons.ppm`). Started Activity Monitor's executable
  from the serial shell; after initial asynchronous drawing completed, its
  process table displayed distinct Finder, Dock and Activity Monitor icons,
  plus document-style fallbacks for non-bundle processes
  (`/tmp/verify64-am-icons.ppm`).
  At that time the Stop toolbar item displayed a document-like fallback;
  `verify75` supersedes that observation. File-type coverage remains
  incomplete. These captures verify rendered icons, not that every provider
  request used IconServices rather than its resource fallback.

- **Column-view browser crash found (verify65):** After adding the shared
  NSBrowser compatibility source and rebuilding the framework/apps/ISO, the
  first boot of `verify65` reached Finder's column view and crashed Finder:
  serial logged `open: unimplemented -[NSClipView scrollToPoint:]`,
  `open: unimplemented -[NSScrollView reflectScrolledClipView:]`, then
  `objc[4]: -[__NSCFAttributedString drawInRect:]: unrecognized selector`
  in the browser document drawing path. The VM was stopped immediately.
  A follow-up fix is being prepared to use implemented AppKit/Foundation
  drawing and scrolling paths; no column verification result yet.
- **Issue Details:** In the baseline desktop, Finder's sidebar glyphs rendered
  as small generic white squares instead of the expected system symbols.
  Activity Monitor's process-name column left the 16×16 icon column blank for
  every visible process, including Finder, Activity Monitor, WindowServer, and
  launchd.
- **Reproduction:** Opened Finder and Activity Monitor on the existing
  1024×768 UEFI QEMU desktop (one VM, two vCPUs). The saved Activity Monitor
  capture shows process labels starting at the icon-column offset but no
  artwork. In Finder, opened the Go menu and navigated to the root home row;
  the sidebar still showed generic square glyphs. The home folder's populated
  file view was not reached before the baseline VM's configured runtime
  expired, so the Finder file-grid symptom remains to be checked on the fresh
  ISO rather than inferred from the empty Recents view.
- **Expected:** Finder sidebar and populated file views should display their
  system/file icons, and Activity Monitor should display the corresponding
  application/process icons in the process-name column.
- **Trace:** Finder's shared `CCSymbols.m` looks for
  `/System/Library/CoreServices/CoreGlyphs.bundle/Contents/Resources/Assets.car`,
  but the image staging scripts do not install the tracked pearOS glyph
  catalogue. Finder file entries request `NSImage initWithCGImage:size:`, which
  is absent from the selected source-built AppKit implementation; the shared
  draw adapter also ignores representation choice and source/fraction
  parameters. Activity Monitor calls
  `+[NSRunningApplication runningApplicationWithProcessIdentifier:]` followed
  by `-[NSRunningApplication icon]`; AppKit currently returns `nil` for
  foreign PIDs and for all icons, while `NSWorkspace -iconForFile:` is also a
  stub. The AppKit and NSWorkspace/IconServices route is the common provider
  boundary; no app-specific icon workaround is warranted.
- **Baseline Evidence:** Activity Monitor screenshot:
  `build/test-artifacts/bug-019-baseline-activity-monitor.png`. The live Finder
  sidebar and navigation screenshots were captured through QEMU MCP; the
  baseline serial log is
  `/tmp/qemu-mcp-bug019-baseline-desktop-qu04c1sj/serial.log`.
- **Fix/Retest:** Open. The documented plan is to stage the licensed
  pearOS CoreGlyphs catalogue at the runtime path, complete shared AppKit image
  creation/drawing, connect `NSRunningApplication` process identity and icon
  lookup to `NSWorkspace`, then rebuild the frameworks and dependent clients.
  A fresh ISO must verify Finder sidebar symbols, a populated Finder file view,
  and Activity Monitor process icons in QEMU before this item is checked.
- **Root causes found (shared layers):**
  1. `third_party/pearOS-CoreGraphics/upstream/ravynos-CoreGraphics/CGConversions.h`
     reinterpret-cast a double-based 48-byte `CGAffineTransform` to Onyx2D's
     float-based 24-byte `O2AffineTransform` (`O2AffineTransformPtrFromCG`).
     Every non-NULL transform (notably `CGPathCreateCopyByTransformingPath` and
     `CGPathAddPath`) was read as garbage, producing ~1e13 path bounds and a
     fit scale of ~3e-14, so symbols were invisible or clipped slivers.
     Fixed by `patches/coregraphics/0027-puredarwin-cg-affine-transform-conversion.patch`
     (convert by value into a `__thread` scratch slot) and wiring it into
     `scripts/build-coregraphics.sh`. Rebuilt CoreGraphics now emits
     `cvtpd2ps` conversions in `_CGPathAddPath`.
  2. `O2PathMoveToPoint`/`O2PathAddCurveToPoint` are float-ABI in Onyx2D while
     `CGPath*` entry points take `CGFloat` (double); the wrapper now converts
     before calling the renderer.
  3. `NSControl -init` did not build its cell, so controls created with
     `[Class new]` (e.g. `NSImageView` in table cells) silently dropped
     `image`/`value`. Fixed by
     `patches/appkit/0050-nscontrol-init-creates-cell.patch`.
  4. The BSD `NSTableView` draw path is text-only; view-based row artwork in
     `NSTableCellView.imageView` was never drawn. Fixed by
     `patches/appkit/0049-table-cell-image-drawing.patch` (the compat draw
     helper draws the cell image beside the text).
  5. PureDarwin's Auto Layout anchors/constraints (`NSLayoutAnchor` /
     `NSLayoutConstraint`) were not built into AppKit, so Activity Monitor's
     `leadingAnchor`/`widthAnchor` constraints were ignored and its row images
     collapsed. Added via
     `patches/appkit/0048-puredarwin-autolayout-bridge.patch` + source copies
     in `scripts/build-desktop-frameworks.sh`; the solver now leaves
     autoresizing views' manual frames intact.
  6. The staged pearOS CoreGlyphs catalogue stores SVG XML renditions, while
     `car_symbols()` only understands BVG containers, so every glyph fell back
     to a generic square. Added an SVG path parser/renderer to the AppKit compat
     layer with nearest-weight rendition lookup; also fixed unflipped-context
     glyph anchoring.
  7. `NSRunningApplication` returned nil for foreign PIDs and `icon` was a stub;
     `NSWorkspace` now resolves the owning bundle and draws bundle icons via
     `patches/appkit/0047-nsworkspace-iconservices-representations.patch`.
- **Verification so far:** With the CoreGraphics transform fix and the AppKit
  changes, a fresh ISO showed a real folder silhouette for Finder's `Library`
  item and Activity Monitor rendering per-process icons (WindowServer, Dock,
  Activity Monitor) and its toolbar/panel. Finder sidebar glyphs remained
  clipped at the time of the last capture and are being re-verified with a
  genuinely fresh rootfs.
- **Build pitfall:** `pearboot.efi` embeds `build/kexts/ramdisk.ext4` at link
  time. Several ISOs were built after restaging only `ramdisk.ext4`, so pearBoot
  booted a stale userland and none of the diagnostic logs appeared in the guest.
  `scripts/build-pearos-iso.py` now rebuilds pearBoot automatically when the
  ramdisk/kernel is newer than the EFI binary and
  `scripts/stage-pearos-userland-image.sh` warns when the EFI binary is older
  than the image it just wrote.

- [ ] - BUG-029: Finder folder double-click
- **Reproduction:** On the `verify57` ISO, opened Finder's Applications
  folder and sent two rapid clicks to the `pearOS` folder. The pointer events
  reached Dock at 00:11:23.394 and 00:11:23.413, but the first capture still
  showed Applications. A later click opened the folder, so the rapid pair
  alone was not sufficient evidence of a fix.
- **Fix:** `patches/appkit/0066-mouse-click-arrival-timing.patch` counts
  click series on AppKit's event-reader thread instead of when the main thread
  eventually processes them. This avoids measuring a slow redraw between two
  already-queued clicks as part of their double-click interval.
- **Verification:** Rebuilt AppKit and booted ISO `verify59` with two vCPUs.
  Opened Finder, selected Applications, and clicked the `pearOS` folder
  twice; the later capture `/tmp/verify59-finder.ppm` shows the window titled
  `pearOS` with its populated folder grid. This verifies icon view; the report
  remains open until other Finder view modes have been checked.
- **List and column reproduction:** Booted the same ISO in a fresh QEMU
  session (`verify60`, two vCPUs). Opened Finder from the Dock and selected
  Applications, where icon view showed `pearOS` and `Terminal.app`. The
  List toolbar button and Command-2 left icon view visible. Using Finder's
  existing `/tmp/finder-do` test aid to set `mode 1` or `mode 2` left the
  Applications content pane blank, with no folder row to double-click.
  Setting `mode 0` restored both items. Captures:
  `/tmp/verify60-finder-list.ppm` and `/tmp/verify60-finder-column.ppm`.
  The blank panes block double-click verification in both modes.
- **Shared layout fix under verification:** The pinned NSView stored
  autoresizing masks but its `setFrame:` only updated geometry and never
  called `resizeSubviewsWithOldSize:`. Finder's `makeContent:` constructs
  its list and column views with `NSZeroRect`; list scroll views rely on
  width/height springs and column content overrides that resize callback.
  Added `0070-nsview-autoresizing-layout.patch` for bounds-size callbacks,
  proportional flexible margins/sizes, equal sharing from zero-size layouts,
  and `autoresizesSubviews`. Framework compilation passed; live ISO
  verification is still required before closing this report.
- **Layout verification:** On the rebuilt `verify61` ISO (two vCPUs), opening
  Applications in list mode showed both `pearOS` and `Terminal.app` rows.
  A rapid double-click selected `pearOS` but did not navigate. The shared
  outline mouse handler only selected rows: it did not dispatch actions or
  implement `clickedRow`. Added shared clicked-row/column state and
  single/double target-action dispatch in `appkit_outline_compat.m`;
  compilation passed, with live verification pending.
  Column-mode selection logged unimplemented NSBrowser
  `setSelectionIndexPaths:`, `selectionIndexPaths`, `setDoubleAction:`,
  `setDefaultColumnWidth:`, and `scrollColumnToVisible:`. The pinned browser
  only tracks column counts and has no delegate-driven row rendering;
  restoring the resize callback alone is not enough to complete column view.
- **List double-click verified:** Fresh `verify63` ISO, two vCPUs: opened
  Applications in list mode using the existing Finder test aid, then sent
  two pointer clicks at (410,159). The Dock log records arrivals at
  00:02:23.504 and 00:02:23.518. After asynchronous rendering completed,
  Finder's title was `pearOS` and its contents showed the child app folders
  (`accessibilitytutorial`, `activitymonitor`, `addprinter`, etc.).
  Capture: `/tmp/verify63-finder-list-double.ppm`. Outline target/action
  state is now stored independently because this view-based outline has
  no action cell. The checklist stays open for column navigation.

- [ ] - BUG-020: Windows render with the dark palette instead of the pearOS light look (Finder, Activity Monitor, all apps)
- **Combined retest (`verify83`):** After reserving title space when the
  navigation toolbar has no spare width, Finder's expanded search no longer
  overlaps the title or view buttons. The shared table header now respects
  header-cell alignment and displays a bold sorted column with a direction
  chevron; Activity Monitor visibly showed right-aligned numeric headings and
  the sorted `% CPU` heading. Search entry, backdrop material and complete
  visual parity still need verification.
- **Search and header retest (`verify80`–`verify81`):** The shared table-header
  separators appeared in Activity Monitor. A custom toolbar-search drawing
  attempt showed no typed query during the live test, so it was removed rather
  than masking the native editing presentation. Expanding Finder search in
  both sessions caused the trailing view controls to overlap the title when
  no flexible width remained. A follow-up reserves the title region even in
  that case; that follow-up has not yet been rebuilt or verified.
- **Batched appearance retest (`verify79`):** The sidebar width and unified
  traffic-light positions moved closer to the reference. Finder's view-group
  List control changed selection when clicked, and Activity Monitor's Memory
  segment changed both selection and table columns. The sidebar still lacks
  the reference's pronounced horizontal material variation, and the toolbar
  groups, search field and table header remain visibly different.
- **Spatial material measurements:** Comparing 5×5 median RGB patches in
  window-relative coordinates, at y=180 the reference sidebar is approximately
  (229,248,255) at x=10 and (249,249,249) at x=160. The live sidebar is
  approximately (247,250,253) at both positions. At x=12–22, samples every
  40 pixels from y=40 to 400 show the live red channel 15–17 levels higher
  than the reference. These are measurements of two different wallpapers,
  not proof of a fixed material tint; a faithful material must account for
  the backdrop rather than treating these RGB values as universal constants.
- **Unified traffic-light retest (`verify78`):** The reference Finder and
  Activity Monitor red, yellow and green pixel bounds are approximately
  (19–32), (42–55) and (65–78) pixels from the window's left edge. The
  rebuilt ISO shows Finder bounds (19–33), (42–55), (64–79) and Activity
  Monitor bounds (19–33), (42–55), (64–79). The first attempt (`verify77`)
  clipped the green light at the old 78 pt chrome clip; extending that clip
  to include the inset group restored its full tapered edge. Finder's close
  button was exercised at its new position in `verify77`.
- **Reference comparison (`verify76`):** Python/Pillow samples from the Finder
  reference and a 1280×720 ISO capture show white toolbar medians of RGB
  (255,255,255) in both. Sampled sidebar medians were (236,248,254) versus
  (245,250,254) near the top and (248,249,251) versus (248,250,252) near the
  middle; the different wallpaper and window heights limit direct comparison.
  The reference sidebar is inset and rounded, while the current sidebar and
  grouped toolbar presentation remain visibly different. Shared outline
  source-list selection now uses a rounded path; the rebuilt AppKit and ISO
  launched Finder successfully in `verify76`. Visual parity remains open.
- **Issue Details:** The user reported that Finder and Activity Monitor are not
  visually similar to the pearOS-bsd reference screenshots (theme, overall
  styling, including toolbars), and clarified the problem is not limited to
  those two apps. Compare `column-light.webp` (Finder),
  `activitymonitor-pearos.webp` (Activity Monitor) and `desktop-light.webp`
  (Dock/desktop). Every window in the live ISO rendered dark (window fill
  30/255 grey, dark title bar, white text) even though pearOS's WindowServer
  `GetAppearanceTheme` returns light unless a theme override is set, and the
  reference images are light.
- **Root causes (shared layers):**
  1. `OpenColors.m` returned the dark palette for all semantic NSColor colors;
     `OpenTheme.m`, `OpenControls.m`, `OpenText.m` hard-coded dark window
     colors, dark controls and white text. There was no light variant.
  2. `NSApplication`/`NSWindow`/`NSView` had no `appearance` /
     `effectiveAppearance` state, so per-app overrides used by Mac apps (e.g.
     Finder's dark aid, Desk View) did nothing, and drawing never pushed a
     per-window appearance.
  3. `OpenBackend.m` filled every window background with the fallback 30/255
     grey and painted an opaque dark title bar *after* content, hiding unified
     toolbars/full-size content.
  4. The SkyLight client shim did not export `SLSGetAppearanceThemeLegacy` /
     `SLSSetAppearanceThemeLegacy`, so clients could not read or set the
     WindowServer theme.
  5. `appkit_toolbar_compat.m` skipped space items, wrapped view items in text
     buttons, drew a dark strip and a separate wrong toolbar row instead of a
     unified title+toolbar row; toolbar image items/groups/popups were not
     rendered.
  6. `NSVisualEffectView` ignored its material (sidebar looked flat white);
     sidebar split-view items had no inset rounded material background.
  7. `OpenMenuBar.m` menu text/separators were hard-coded white for the
     transparent menu windows.
  8. Finder file icons: SF Symbol SVG `folder.fill` was filled nonzero
     (solid blob) and `+[NSImage imageWithSize:flipped:drawingHandler:]`
     ignored the handler, leaving text thumbnails blank.
  9. Apparent ghost title in Finder (a faint second "Recents" above the real
     title) plus sidebar rows hidden under the toolbar: the split-view
     sidebar pane was laid out at full height because
     `setContentViewController:` sizes the controller view *before* wiring
     its window, so `[_splitView window]` was nil and the toolbar chrome
     measured 0. The first sidebar row ("Recents") therefore sat under the
     transparent title row and showed through next to the traffic lights.
     Fixed by rechecking pane height against bounds-minus-chrome in the
     split content view's `drawRect:` (0057) and relayouting when it
     differs; sidebar rows now start below the chrome. Separately, the
     user reported sidebar items (iCloud Drive, root, `/`, tags) sitting
     too close to the window's leading edge: source-list outline rows are
     now inset 20 pt from the leading edge in
     `appkit_outline_compat.m` (icon at window+20, pill inside the
     material), matching the measured reference geometry (icon ~28 pt from
     the window edge including the 8 pt material inset).
  10. Activity Monitor's table header overlapped the toolbar segmented
      tabs and its vertical scroll indicator was missing: `contentInsets`
      was stored but never applied, and the decompiled scroll view drew no
      scroller thumb. Fixed in `appkit_window_api.m` by shifting the
      document view by the inset delta (covering apps that set insets
      before the document view), narrowing the clip view by the scroller
      width, and drawing the slim overlay thumb on the right edge.
  11. Finder Group/Action toolbar pop-ups drew their text labels overflowing
      a 34 pt box over the search field: the glyph search only accepted a
      hidden/empty menu item's image. The shared toolbar host now also
      accepts any menu-item, pop-up, or cell image, fits the button width
      to the label when no glyph exists, and clamps the elastic search
      field to the remaining toolbar width.
- **Fix/Retest:** Open. Shared fixes in progress:
  `patches/appkit/0053-appearance-aware-colors.patch` (light/dark NSColor),
  `0054-light-theme-drawing.patch` (controls, table, text),
  `0055-window-chrome-and-toolbar.patch` (unified light chrome, toolbar order,
  title/subtitle drawn by the toolbar host, per-window appearance push),
  `0056-nsworkspace-folder-icon-fallback.patch`,
  `0057-sidebar-material.patch` (NSVisualEffectView + split-view sidebar),
  `src/display/pear_theme.m` + `appkit_appearance.m`,
  `patches/windowserver/0006-skylight-appearance-theme.patch` (client theme
  symbols), plus the SVG even-odd/arc and image drawing-handler fixes in
  `src/display/appkit_window_api.m`. A fresh ISO must show Finder with a light
  unified toolbar, inset translucent sidebar and blue folder icons, Activity
  Monitor with the light unified toolbar/segmented tabs and alternating white
  rows, and the rest of the desktop apps following the light palette.

- [x] - BUG-021: Dock icons load slowly and gain dark outlines after decoding at tile size
- **Issue Details:** Pinning 17 vector-recreated apps in the Dock took roughly
  two minutes to finish loading: upstream patches `0024`/`0026` decoded each
  bundle's `AppIcon.png` at 1024x1024 and handed that CGImage to a 47 pt
  CALayer, so the software compositor downscaled 17 megapixel images on every
  composite (4-9 s per icon, 1024-era Dock about 100 s after boot).
- **First fix (decode at tile size):** Added
  `patches/pearOS-apps/0065-dock-decode-icons-at-tile-size.patch` so
  `DockIcons.m` requests `CGImageSourceCreateThumbnailAtIndex` with
  `kCGImageSourceThumbnailMaxPixelSize = ceil(points * scale)` (47 px for the
  47 pt Dock tile) and added the ImageIO declarations to
  `src/display/compat/pearos-dock-compat.h`. PureDarwin's
  `CGImageSourceCreateThumbnailAtIndex` used Onyx2D's bilinear sampler at
  1024->47, which aliases; replaced it with a two-pass area (box) filter in
  `patches/puredarwin/0006-imageio-area-thumbnail-downscale.patch` (explicit
  RGBA 32-bit big-endian contexts) and wired it into
  `scripts/build-desktop-dependencies.sh`. Icons then arrived at 47x47 and
  applied in about 2 s total, but the rendered icons showed thin dark outlines
  and looked lower quality than the previous 1024-era run.
- **Root cause of the dark outlines:** Pixel-level instrumentation showed the
  ImageIO thumbnail contained the expected premultiplied pixel
  `(64,144,223,229)` at the Finder tile edge, but the WindowServer canvas
  composited it as `(75,145,215)` instead of the premultiplied-over-background
  result `(83,160,238)`, i.e. RGB was multiplied by alpha a second time.
  `third_party/pearOS-WindowServer/src/ca_scene.c` paints native-size layer
  images through the straight-alpha `blend()` helper, while the scaled path
  (`box_px`/`lanczos_resize`/`mips`) uses the premultiplied `blend_pm()`.
  Added `patches/windowserver/0008-premultiplied-image-blend.patch` to use
  `blend_pm()` for 4-byte BGRA and 8-byte RGBAh layer surfaces (and premultiply
  straight RGBA `order == 1` images while converting them to BGRA), wired into
  `scripts/build-windowserver.sh`.
- **Related decoder fix:** Onyx2D's PNG decoder stored straight RGB clamped to
  alpha while tagging the image premultiplied, so semi-transparent pixels were
  too bright and would show a light fringe once blended as premultiplied. Added
  `patches/coregraphics/0028-onyx2d-png-premultiply.patch` (multiply colour by
  alpha) applied by `scripts/build-onyx2d.sh`.
- **Verification:** Fresh ISO boot at 1280x720: all pinned Dock tiles plus the
  Trash type icon arrived at 47x47 and applied in about 2 s total
  (`dock: icon ... applied` timestamps 00:01:58.9 to 00:02:01.1); zoomed PPM
  captures confirmed crisp icons matching the earlier 1024-era quality with no
  dark outlines or light halos.

- [x] - BUG-022: Default desktop resolution was 1024x768 instead of a 16:9 desktop mode
- **Issue Details:** `PearVirtIOGpu` advertised a fixed mode set without a 720p
  mode and the in-bundle `PearFBTest` client always switched the scanout to
  1024x768 during boot; WindowServer adopted the console mode, so the desktop
  booted at 1024x768. 1920x1080 is too heavy for the software compositor under
  TCG emulation.
- **Fix:** Added `{1280, 720}` to the advertised `kModes` in
  `src/kexts/pear_virtio_gpu/virtio_gpu.cpp` and made `PearFBTest` select
  1280x720 as the boot desktop mode. Updated the VirtIO GPU test expectations
  (`scripts/test-virtio-gpu-qemu.sh`, `scripts/test-darwin-shell-qemu.sh`,
  `scripts/check-virtio-gpu-scanout.py`) and docs for the 720p default.
- **Verification:** Fresh ISO serial log shows
  `PearFBTest: 5 modes advertised, switching to 1280x720`,
  `PearVirtIOGpu: mode change active 1280x720`,
  `WindowServer: PearFramebuffer 1280x720, stride 5120` and
  `WindowServer: 1280x720, backend kms`; the 1280x720 PPM capture shows the
  full desktop, wallpaper, menu bar and Dock correctly laid out.

- [x] - BUG-023: Finder's pearOS folder icon is upside-down
- **Issue Details:** In Finder's Applications icon grid (Applications -> pearOS),
  the generated blue folder icon for the `pearOS` directory drew with its tab
  at the bottom-left, i.e. vertically flipped. The Terminal.app bundle icon was
  upright after the respectFlipped fix.
- **Root cause:** `PearCreateFolderIcon()` in `src/display/appkit_window_api.m`
  created an unflipped CGBitmapContext (y up) but called
  `PearDrawFolderIcon(..., flipped: YES)`. `PearDrawFolderIcon` maps unit y=0
  to the top only when `flipped` matches the context's y direction; with the
  wrong flag the front panel and tab were inverted.
- **Fix:** Pass `flipped: NO` for the bitmap context in
  `PearCreateFolderIcon()`, so the folder is drawn top-side-up in its CGImage.
- **Verification:** Rebuilt AppKit and a fresh ISO; Finder's Applications view
  shows the upright blue folder icon (tab at top-left) and the upright
  Terminal.app icon. Progressive Finder redraw of the ~60-entry pearOS folder
  remains slow under TCG emulation, but the folder opens and lists entries.

- [x] - BUG-024: Activity Monitor's title and subtitle overlap in the unified toolbar
- **Issue Details:** In Activity Monitor's unified 52 pt chrome row, the bold
  title "Activity Monitor" and its subtitle "My Processes" were drawn on top
  of each other. The same overlap affected other apps using `NSWindow.subtitle`
  (Console, Contacts, Photos, Preview ...).
- **Root cause:** The backend's `OpenDrawTitleText` in `OpenTheme.m` always
  vertically centred the title alone in the chrome row, while the toolbar host
  view (`src/display/appkit_toolbar_compat.m`) drew the subtitle at its own
  hard-coded position (`b.size.height - 9 - titleHeight - subtitleHeight - 1`).
  The two computed rows overlapped inside the 52 pt row.
- **Fix:** Unified title and subtitle ownership in the backend.
  `OpenDrawTitleText` now takes the subtitle and stacks title + 1 pt gap +
  subtitle as one block vertically centred in the 52 pt row; `OpenBackend`
  passes `[w subtitle]` through. The toolbar host no longer draws the subtitle
  (it still reserves the block width when positioning toolbar items). Added
  `patches/appkit/0062-unified-title-subtitle-stacking.patch` and wired it into
  `scripts/build-desktop-frameworks.sh`.
- **Verification:** Fresh ISO boot at 1280x720: Activity Monitor's title ink
  rows at y=68..79 and subtitle ink rows at y=85..91 below the window top
  (y=54), i.e. title above subtitle with a clear gap, and the zoomed PPM crop
  matches the pearOS reference layout.
- **Light-theme table follow-up (0063):** Activity Monitor's table still drew
  hard-coded dark row bands (30/38/63 grey), a dark 32/33/35 header and white
  text even after the light chrome shipped. Added
  `patches/appkit/0063-light-theme-table-drawing.patch` to make
  `OpenControls.m` table drawing appearance-aware: in light appearance rows
  alternate white and 245-grey, selection is accent blue with white text,
  header is 250-grey with a 224 hairline and dark text; dark appearance keeps
  the original palette. Verified on a fresh 1280x720 ISO: Activity Monitor's
  table shows white/light-grey alternating rows, dark text and a light header
  matching the reference, with the stacked title/subtitle from 0062 intact.

- [x] - BUG-025: Activity Monitor table sits 26 pt below the unified toolbar
- **Issue Details:** After the light-theme table fix, Activity Monitor's table
  header still started ~26 px below the toolbar hairline, leaving a visible
  blank white band. Reference has the table directly under the toolbar.
- **Root cause:** `OpenBackend.m` added the 32 pt `OPEN_TITLEBAR` strip to
  every titled window's WindowServer bitmap, including
  `NSWindowStyleMaskFullSizeContentView` windows. Activity Monitor requested a
  960x640 full-size content rect, but its WindowServer bitmap became 666 pt
  tall while its root view stayed at the requested 640 pt layout, leaving
  666 - 640 = 26 pt of unoccupied space at the top. (The 26 also matched
  PureDarwin's in-window menu strip constant, but the actual offset came from
  the extra titlebar band.)
- **Fix:** Added `patches/appkit/0064-fullsize-content-no-extra-titlebar.patch`:
  `OpenWinOf` now keeps `o->tb` for chrome/event handling but uses
  `frameTB = 0` when `NSWindowStyleMaskFullSizeContentView` is set, so the
  WindowServer bitmap height equals the requested content rect. Guarded the
  glass path against unified toolbars and let unified chrome draw when
  `o->tb == 0`.
- **Verification:** Fresh 1280x720 ISO: Activity Monitor window top at y=60,
  toolbar hairline at y~111 and table header immediately below it at y~112
  (header text rows at y=116..127), matching the reference alignment with no
  gap. Recorded in PPM `/tmp/verify51-am.ppm`.

- [x] - BUG-026: Activity Monitor has no visible scrollbar and the table cannot scroll
- **Issue Details:** Activity Monitor asks for `hasVerticalScroller` and a top
  content inset of 52 pt, but the table document view stayed at the clip view's
  initial 540 pt height, so the row list was clipped and NSScrollView never
  drew a scroller thumb. The first scroll-thumb implementation also painted
  the thumb from the top of the scroll view over the unified toolbar.
- **Fix (shared AppKit, `src/display/appkit_window_api.m`):**
  1. Generalised NSScrollView's `contentInsets` scroll model: track the logical
     scroll offset from the document top, apply the top inset below the chrome,
     compute the document viewport from the actual document height, and add
     `_openScrollBy:` for wheel/trackpad scrolling of any scroll view
     (`OpenBackend` already routes `WS_EV_SCROLL` to that selector).
  2. Scrollbar thumb metrics now use the content track height
     (`clipHeight - contentInsetTop`) and clamp the thumb inside that track, so
     it never paints over the toolbar.
  3. Added `patches/appkit/0065-scrollable-table-document-height.patch`:
     `NSTableView -reloadData` sizes the document view to
     `(rows + 1) * rowHeight` (header + rows, at least the clip height), so
     the scroll view knows the content is taller than the viewport.
- **Verification:** Fresh 1280x720 ISO (`/tmp/verify56-am.ppm`): Activity
  Monitor's table shows a slim scrollbar thumb at x=1110..1114 starting at
  y=114, below the toolbar hairline (window top y=60, chrome bottom y=112),
  and ending at y=506; the thumb no longer overlaps the toolbar.

- [x] - BUG-027: Dock reloads/redecodes every icon whenever an app launches or quits
- **Issue Details:** DockController rebuilds the whole layer tree whenever the
  running-app signature changes. `DockBuildLayers` then called ImageIO for all
  19 tiles synchronously, so every launch/quit re-decoded and area-filtered
  every 1024 px AppIcon again (17 cached icons took ~13 s at boot and again on
  launch under TCG) and committed/flushed each tile in its own
  `CATransaction` (~19 compositor round trips; the second reload took ~50 s
  while Activity Monitor was drawing).
- **Fix:** Added `patches/pearOS-apps/0066-dock-cache-decoded-icons.patch`:
  `DockIcons.m` caches the 47 px decoded `CGImage` per `(bundle/UTI, pixel
  side)` for the lifetime of the Dock, so only newly running apps are decoded.
  Added `patches/pearOS-apps/0067-dock-batch-icon-applies.patch`:
  `DockQueueIconApply` applies local icon completions directly while the layer
  tree is being built and coalesces any asynchronous completions into one
  `CATransaction` flush, instead of committing and flushing per tile.
- **Verification:** Fresh ISO log: on launching Activity Monitor, all 17
  cached tiles returned `47x47` within ~70 ms (00:01:50.567..50.676), only the
  new Activity Monitor icon decoded (00:01:51.525, ~0.85 s), and all 19 tile
  updates applied together by 00:01:51.533 (~2 s after window creation vs
  ~50 s before); the Activity Monitor and Trash icons are now visible in the
  Dock instead of staying as placeholder squares.

- [x] - BUG-028: Missing/inconsistent system app icons; expand vector icon set to all system apps
- **Issue Details:** Only 17 Dock apps had replaced icons; Activity Monitor
  shipped a 16 px `AppIcon.icns` with no PNG (Dock showed a blank placeholder
  tile), and most other system/utility/CoreServices apps had tiny placeholder
  icons or no artwork.
- **Fix:** Extended `scripts/trace-app-icons.py` to trace 89 macOS 26 system
  icons (dock apps, macOS apps, Utilities, CoreServices applications/helpers)
  into `scripts/lib/app-icon-vectors.json` (12.5 MB of cubic-Bezier geometry +
  gradients; no reference rasters committed). Updated
  `scripts/build-app-icons.py` with name/display-name/bundle-ID aliases for
  all staged apps, regenerating every recognised system bundle and caching
  rendered PNG/ICNS per icon key. Added a falback in the tracer for Potrace's
  degenerate-contour `ValueError` (Console). Generated a review contact sheet
  at `/tmp/opencode/icon-sheet-all.png` (89 icons).
- **Verification:** Full stage generated 89 icons
  (`build-app-icons: generated 89`), fresh 1280x720 ISO boots with all Dock
  icons visible, Activity Monitor's pulse icon in the running-app slot and
  the Trash icon intact (`/tmp/verify56-am.ppm`, `/tmp/verify56-desktop.ppm`).

- [x] - BUG-030: Intermittent desktop stall after application LaunchServices check-in
- **Issue Details:** ISO CI run `52332120597` launched TextEdit, which
  completed AppKit registration, LaunchServices check-in and its initial
  notifyd requests. After that the serial log stayed completely silent for
  about 14 seconds: Dock never ended the bounce, reloaded its tiles or logged
  the running state, and TextEdit never created its window. The 30-second
  timeout passed before the desktop regression could proceed to the keyboard
  test. A passing run of the same commit logged the Dock bounce completion,
  tile reload and TextEdit window within roughly 1 second of check-in.
- **Root cause:** `launchservicesd` handles every client connection with
  `handle()` but peer connections inherited libxpc's default global queue, so
  requests from different clients (such as TextEdit's check-in and Dock's
  periodic synchronous running-application poll) executed concurrently on
  unsynchronized session, application-record and listener state. A race could
  corrupt a record/list or hang the daemon; every client then blocked forever
  in synchronous XPC and the desktop stopped producing log output.
- **Fix:** Added `patches/pearOS-LaunchServices/0009-serialize-peer-requests.patch`,
  which sets each accepted peer connection's target queue to the daemon's
  serial `gQ`, matching the queue already used by its dispatch sources. This
  serializes all `handle()` state mutations on one thread. Wired the patch
  into `scripts/build-pearos-services.sh`; local cross-build and Mach-O
  validation pass.
- **Verification:** ISO CI run `52342526714` passed the full desktop
  regression, including `TextEdit launched from Dock, checked in, and is
  marked running`, and the PS/2 keyboard test (`CTRL_C_OK`).
- **Dock refresh follow-up:** In run `52392021790`, Calculator checked in and
  ended its Dock bounce successfully, but the refreshed tile logged
  `running=0`. Dock now uses one running-app snapshot per model and renders
  the model that triggered the refresh. The desktop apps cross-build passed;
  an isolated two-vCPU ISO launch of Activity Monitor showed its Dock tile
  transition to `running=1`. ISO CI run `52398756681` passed Calculator and
  the remaining desktop and keyboard checks. One passing run does not confirm
  the underlying cause of the intermittent Calculator failure.
