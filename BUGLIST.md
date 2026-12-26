# pearOS QEMU interaction bug list

## Dock menu and Trash retest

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
