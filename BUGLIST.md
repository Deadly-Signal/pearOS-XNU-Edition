# pearOS QEMU interaction bug list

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
  Serial recorded `00:21:38.979 ... mouse down at (1178,573)`. Screenshots:
  `/tmp/opencode/pearos-resize-finder-before-final.png`,
  `/tmp/opencode/pearos-resize-finder-during-final.png`, and
  `/tmp/opencode/pearos-resize-finder-after-final.png`.
- **Expected:** Dragging the lower-right resize edge inward should shrink the
  window and move its lower-right corner with the pointer.
- **Actual:** The pointer moved about 100 px left and 74 px up while the
  window remained approximately 922×469 px at the same position.
- **Retest:** Repeated the same 100×74 inward QMP drag before and after the
  AppKit fix on 1024×768 QEMU ISOs. On release, Recents shrank from about
  922×469 to 822×395 with its upper-left corner fixed at (51,63) and toolbar
  visible. The backing surface changes on release, not during mouse movement.
