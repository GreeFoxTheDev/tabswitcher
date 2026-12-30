# TabSwitcher

A native macOS menu-bar utility that turns the windows on your main display into a
keyboard-driven horizontal carousel. It moves and focuses real windows through the
public Accessibility (AX) and Core Graphics (CG) APIs — no private APIs, no Screen
Recording, no kernel extensions, and no App Sandbox.

**Requirements:** macOS 14 or later; Swift 5.9 or later (Xcode or Command Line Tools).

## Build, test and run

```bash
# Compile the app and helper libraries
swift build

# Run the pure-logic unit tests
swift test

# Build, assemble and ad-hoc sign build/TabSwitcher.app
./Scripts/build-app.sh release

# Launch the bundled app
open build/TabSwitcher.app
```

`Scripts/build-app.sh` puts the executable, `Info.plist` and `PkgInfo` into a proper
`TabSwitcher.app` bundle (menu-bar-only: `LSUIElement = true`) and signs it. By
default it uses an ad-hoc signature (`-`), which is enough for local use. For a
stable identity across rebuilds or for distribution, pass your signing identity:

```bash
SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" ./Scripts/build-app.sh release
```

Always run the bundled `.app`. Running the naked SwiftPM binary works for
development but has no stable bundle identity for macOS's permission system.

## Accessibility permission

TabSwitcher needs **System Settings → Privacy & Security → Accessibility** access
to read window titles/positions and to move/focus other applications' windows. It
does not need Screen Recording, Full Disk Access, or Input Monitoring.

1. Launch `build/TabSwitcher.app`. The TabSwitcher options window opens; until
   access is granted it shows the Accessibility setup steps.
2. Click **Request Access**. macOS adds TabSwitcher to the Accessibility list and
   opens the relevant System Settings pane.
3. Turn TabSwitcher on there. The window polls every second and switches to
   "Accessibility access granted"; you can close it once it does.

Opening TabSwitcher again while it is already running (from Spotlight, Finder, or
`open`) brings this options window to the front instead of being a no-op. The same
window is available from the menu-bar item under **Open TabSwitcher…** and contains
the **Animate window transitions**, **Animate window resizing**, **Escape cancels
management mode** and **Show window HUD** switches. It is also shown on every
normal launch so the options are easy to find.

Notes:

- **Revocation:** while running, the app checks trust every second and before
  handling a management shortcut. If access is revoked during a session, management
  mode stops immediately. Windows are left where they are, because restoring them
  without Accessibility access is impossible. Re-grant access to use the app again.
- **Rebuilds and ad-hoc signatures:** macOS identifies Accessibility permission by
  code identity. An ad-hoc-signed rebuild can look like a new app and require
  re-granting access. Use a stable signing identity to avoid this.
- **Access without permission:** Option+Z shows the setup window with an
  explanation instead of entering management mode. H/L and Shift+H/L are never
  registered outside management mode; Escape is only registered when its
  optional setting is enabled.

## Shortcuts

| Shortcut | Action |
| --- | --- |
| `⌥ Z` | Enter management mode; press again to exit, return every window to its previous position, and keep the selected window focused |
| `⌥ H` / `⌥ L` | Focus the window to the left / right (wraps at the ends) |
| `⌥ ⇧ H` / `⌥ ⇧ L` | Move the focused window left / right (stops at the ends) |
| `⌥ ⇧ =` / `⌥ ⇧ -` | Widen / narrow the focused window (neighbours keep their sizes and slide outward/inward) |
| Mouse edge drag | Resize any managed window; its neighbours reflow around it |
| `Esc` (optional, default off) | Cancel management mode and **restore** the saved frames and previous focus |

- Shortcuts follow the letters **printed** on the current keyboard layout. For
  example, on Dvorak the physical key printed `H` is used for focus/move left even
  though its QWERTY position is different. The layout is re-read when the input
  source changes.
- If the active layout has no plain Latin `Z`, `H` or `L` key (for example a
  non-Latin layout), the corresponding QWERTY physical key position is used and
  the setup window says so.
- By default **only Option+Z toggles management mode**; Escape is not registered
  at all and always passes through to the focused app. Turning on **Escape
  cancels management mode** (`UserDefaults` key `escapeCancelsEnabled`, default
  off, also in the menu-bar menu as **Escape Cancels Management**) registers Esc
  only while management mode is active. `H`/`L`/`Shift+H`/`Shift+L` are
  likewise registered only while management mode is active and on its Space.
- Hotkeys are registered with Carbon `RegisterEventHotKey`; if another app already
  owns one of them, setup lists the shortcut that could not be registered.
- **Customizable shortcuts:** in the options window, click any shortcut button
  and press a new key combination to replace it. Escape cancels recording; Reset
  restores the default, and **Restore all default shortcuts** clears overrides.
  Custom bindings are stored in `UserDefaults` (`customShortcuts`), require at
  least one modifier (except the default plain `Esc` cancel action), and are
  re-registered live. Defaults keep following the printed keyboard layout;
  custom bindings stay on the physical keycode you recorded. If two actions end
  up on the same combination, the conflict is reported in the setup window. A
  custom **Cancel and restore** binding activates even when the optional Escape
  switch is off.

## What management mode does

### Entering (`⌥ Z`)

1. Saves every eligible window's current frame, the previously focused window and
   the frontmost application/bundle identifier.
2. Sorts windows left-to-right by their current left edge (ties: top edge, then
   process/window ID).
3. Selects the currently focused window as active, or the leftmost window if the
   focused window is not part of the set.
4. Gives every window the usable height of the primary display and half its usable
   width, clamped by each application's own minimum/maximum size. The size actually
   accepted by the app is what positions the window.
5. Lays the windows out edge-to-edge in a packed strip using each window's actual
   width, so neighbours are always flush and gaps cannot open even when an app
   clamps a window narrower or wider than half the display. The **Window gap**
   slider (`windowGap`, 0–120 px, default 12; 0 = flush) separates adjacent
   windows, and the same gap is preserved while sliding and resizing. When only
   two windows are open, the gap is always 0 px so the pair stays flush. The active window is
   centered; endpoints clamp so the strip never shows empty space past its ends.
   Windows that are completely outside the viewport park off-screen while leaving a
   3 pt sliver visible. The active window is focused immediately.

### While managing

- A scan runs every 300 ms on a background queue. Stale scans (from before a newer
  layout/order change) are discarded with a revision token.
- **New windows** are inserted immediately to the right of the focused window and
  keep their left-to-right discovery order. A new window becomes active only if
  macOS focused it. If the focused window closes while another new window is
  present, the new active window is focused.
- **Closed or minimized windows** are removed after two consecutive scans agree
  for ambiguous misses, but confirmed closures are immediate: `AXObserver`
  window-destroyed notifications handle `Cmd+W`, `NSWorkspace` app-termination
  notifications handle `Cmd+Q` (all windows of that process), and CG's
  all-window list confirms disappearance in one scan. Closed windows are pruned
  from the live strip, widths, dormant set and saved snapshot even while paused
  in another Space, and are silently excluded from restore counts/errors. If a
  window closes during an active overlay slide, the slide is cancelled and the
  surviving windows reflow immediately; if the last window closes, management
  mode exits cleanly. The gap closes; if the removed window was active, its
  right neighbor becomes active, or the left neighbor when it was last.
- **External focus** on a managed window (for example a click) is adopted after a
  1 s guard period following our own focus commands.
- Sizes are normalized once per window per session; if a window's size changes
  afterwards and differs from what was normalized, it is normalized again.
- **Resizing with the keyboard:** `⌥⇧=` widens and `⌥⇧-` narrows the focused
  window in steps of about 5% of the usable display width (minimum ~15% of the
  display). Only that window changes size; the packed layout shifts its
  neighbours outward or inward so the group stays flush, with the focused window
  centered. The actual size accepted by the app is adopted for the next step, and
  limits learned from app clamping stop further presses cleanly. Windows at the
  strip ends resize inward from the screen edge so the requested width always
  fits. With **Animate window resizing** enabled, the active window's width and
  the neighbours' positions are interpolated together on each frame, keeping the
  strip flush throughout; if an app clamps mid-way the strip re-seats once at the
  final width.
- **Resizing with the mouse:** while managing, drag any managed window's edge as
  usual, including windows touching a screen edge or partially visible at the
  strip ends. A display-rate probe (up to 120 Hz) reads the active window plus
  any window whose vertical edge is under the cursor; the new width is adopted
  immediately, that window's left edge stays under the cursor, and all
  neighbours snap flush around it with no lagging animation, so the strip stays
  **glued** during the drag. Dragging the active window's body horizontally also
  brings the whole strip with it. The dragged layout stays until the next focus,
  move or keyboard resize recenters the strip.
- **Compositor snapshot overlay (primary sideways-slide path):** when Screen
  Recording permission is granted, window thumbnails and a managed-window-free
  desktop backdrop are captured asynchronously and cached before a transition.
  Thumbnails are also refreshed whenever a window loses focus (keyboard/HUD
  switch, click, or Cmd+Tab), so the outgoing window's last cached image is
  available when it closes; on Cmd+W/Cmd+Q/window removal that thumbnail fades
  and scales out in the overlay while surviving neighbours reflow.
  Focus/reorder/update slides run on a borderless, non-activating
  `NSPanel` above normal windows using GPU-backed `CALayer` thumbnails on a
  `CADisplayLink` (`NSView.displayLink`) with critically damped spring
  interpolation based on `targetTimestamp`. The panel is ordered in only after
  its backdrop and snapshot layers have their frames applied, and TabSwitcher's
  own HUD/overlay windows are excluded from backdrop captures, preventing a
  dark one-frame flash or dimmed-backdrop feedback between switches. No
  `AXUIElement` calls happen inside the frame callback. Rapid keyboard inputs
  and HUD tab clicks retarget from the current visual frames onto the latest
  target; Cmd+Tab / app activations are observed directly through
  `NSWorkspace.didActivateApplicationNotification` and a quick focused-window
  probe so they start the same slide immediately instead of waiting for the
  300 ms scan. Snapshots are captured content-only (no asymmetric shadow
  padding), the overlay draws GPU path-based shadows, and after the single AX
  commit the overlay cross-fades out over 120 ms so active-app contrast/window
  shadow changes appear smoothly instead of popping. The overlay is never used
  for resize/mouse-drag/entry transitions.
- **Animation-less fallback:** there are no live-Accessibility slide animations.
  If Screen Recording is unavailable or snapshots/backdrop are not ready, focus,
  reorder, update and entry layouts commit directly to their exact target frames
  (and focus) with no intermediate animation. Restores and quit restore are
  always immediate. Animations can be turned off from the options window or
  **Animate Transitions** in the menu-bar menu (`UserDefaults` key
  `animationsEnabled`, default on); turning them off makes sliding transitions
  instant, while focus switches (⌥H/⌥L, HUD clicks, external activation) still
  cross-fade: a static snapshot overlay is held, the target layout commits
  behind it, and the overlay fades out over the crossfade duration. All
  animations are skipped when macOS **Reduce Motion** is enabled. Resize
  animations are controlled separately by **Animate window
  resizing** / **Animate Resizing** (`UserDefaults` key
  `resizeAnimationsEnabled`, default on) and require both switches and Screen
  Recording permission to be on; Reduce Motion turns them off as well. Any live
  AX writes still coalesce latest-wins and read back actual frames.
- **Geometry and alignment:** all AppKit↔Quartz conversions live in
  `CoordinateSpace` (tested with single/dual/triple displays, negative origins,
  notch/Dock insets, mixed backing scales). Resting frames snap each edge to the
  display backing-pixel grid, so shared edges round to the same pixel and stay
  flush without 1 px seams. Driver writes order position/size safely, always
  read back position/size to detect app clamping/stepped resizing, and
  reconcile the next layout from the actual accepted frames.

### Leaving

- `⌥ Z` (exit): stops scanning, restores every saved window to the frame it had
  before entering management mode (windows opened during the session get the
  frame they were first seen at), and keeps the window selected in the carousel
  focused/frontmost. Restoring uses the same barrier path as cancel, so windows
  never remain scattered across the carousel layout.
- `Esc` / cancel (only when **Escape cancels management mode** is enabled):
  restores every saved window that still exists (skipping ones that were
  minimized or have disappeared) and restores the previous focus, then reports
  how many windows were restored, skipped or were unavailable. With the default
  setting Escape passes through to the focused app and `⌥Z` alone toggles the
  mode off.
- Quitting the app (`⌘Q` from its menu or "Quit TabSwitcher" in the menu-bar menu)
  restores synchronously if a session is still active.
- **Crash / force-quit recovery:** while managing, the original saved frames and
  focus are persisted atomically to
  `~/Library/Application Support/TabSwitcher/recovery.json`. A hidden
  same-binary watchdog process waits on a pipe; if the app crashes, receives
  `SIGKILL`, or is Force Quit, the watchdog immediately restores the saved
  frames and previous focus via Accessibility. If the watchdog also dies
  (power loss/system crash), the next launch automatically restores from the
  marker and shows a recovery notice without stealing focus back. SIGTERM,
  SIGINT and SIGHUP trigger a synchronous restore before exit. The marker is
  cleared only after a successful restore; a partially failed restore or
  permission revocation keeps it for a later retry. Screen-parameter changes
  recompute geometry and reflow; popup/utility windows (non-resizable, modal,
  non-standard subrole, or floating) are never inserted into the strip and
  remain as overlays, and recovery only touches previously managed windows.
- If permission is revoked mid-session, mode stops without restoring (restoration
  requires the same permission) and the setup window explains what happened.
- **Space switches preserve session state instead of ending it.** Detection
  uses CG's all-window list plus AX minimized state to distinguish a window that
  still exists on another Space/full-screen Space from one that closed or was
  minimized.
  - If the active Space shows **none** of the managed windows (for example a
    full-screen app Space or another desktop Space after `Cmd+Tab`), the session
    pauses: the HUD hides, management-only shortcuts (including `Esc` when
    enabled) are unregistered so `Esc` passes through (for example to exit
    full-screen), and the full strip state is frozen.
  - If some managed windows are visible and others are on a full-screen/other
    Space, the visible ones remain fully manageable. The hidden windows are kept
    as **dormant** entries in the session order and snapshot, excluded from the
    active strip/HUD/layout so they are never moved, and automatically rejoin
    the strip when they return to the active Space. New windows on the other
    Space are never added.
  - Returning to the session desktop Space resumes immediately and re-applies
    the packed layout (including windows restored to a different frame after
    leaving full-screen). Entering mode while a full-screen Space is active shows
    a notice instead of creating an empty session. Exiting from a full-screen
    Space skips restoring windows that are currently full-screen while still
    restoring the desktop windows.

### Which windows are eligible

A window is managed when all of the following hold:

- It is a layer-0, on-screen window of another application (`pid !=` TabSwitcher's
  own process) that intersects the primary display.
- It is on the current Space (CG's on-screen list only includes the active Space).
- Accessibility reports its role as `AXWindow`, its subrole as `AXStandardWindow`,
  it is not minimized, and its position is settable.
- It does not cover the whole primary display including the menu-bar strip. That
  heuristic excludes full-screen windows without touching the undocumented
  `AXFullScreen` attribute.

Dialogs, sheets, floating panels, system UI and items without a standard
position/size are skipped. This is deliberately conservative: some non-standard
apps that expose only custom window types will not be managed.

## Visuals and HUD

- Default: no overlays at all. TabSwitcher never activates itself and never draws
  over the managed windows.
- Optional **Show Window HUD** (options window/menu-bar menu, stored in
  `UserDefaults` key `showHUD`, default off): a borderless, non-activating panel
  near the bottom of the primary screen listing the windows in carousel order.
  It is **collapsed to compact icons only** normally (32 pt tall). When the
  pointer moves over it, it **expands** to the original bar size (38 pt tall,
  150 pt max tabs with 18 pt icons and window titles) and collapses back to
  icons when the pointer leaves. The
  active tab is shown in **bold** with a subtle fill, and **clicking any tab
  focuses that window** without activating TabSwitcher itself. It is hidden
  outside management mode and never draws over the managed windows.
- **Dock behavior (`hudDockBehavior`, default `hide`):** while the Dock is visible
  or active (including an auto-hidden Dock sliding into view), the HUD either
  hides (default) or moves up above the Dock. The Dock's actual accessibility bar
  frame is used for the raised position, so it clears both permanently shown and
  auto-hidden Dock appearances. The two radio options are in the options window
  under **When the Dock is active**.
- Options window (opened from the menu-bar item, or by launching/reopening the
  app): **Animate window transitions** (`animationsEnabled`, default on, also
  honors Reduce Motion), **Animate window resizing** (`resizeAnimationsEnabled`,
  default on, also honors Reduce Motion), an **Animation crossfade** slider from
  100–300 ms in 10 ms steps (`animationCrossfadeMilliseconds`, default 120 ms),
  a **Window gap** slider from 0–120 px (`windowGap`, default 12 px; 0 = flush),
  a **Slide speed** slider from 0.5×–2.0× (`slideSpeed`, default 1.0×),
  **Escape cancels management mode** (`escapeCancelsEnabled`, default off),
  **Show window HUD** (`showHUD`, default off) and **When the Dock is active**
  (hide the HUD by default, or move it up with the Dock), plus customizable
  shortcut recording buttons, Accessibility status and setup steps. The
  menu-bar menu has matching animation/Escape/HUD toggles.

## Architecture

```
Sources/
  TabSwitcherCore/        Pure, testable logic (no AppKit/AX dependencies)
    WindowID.swift        Stable identity: (pid, CGWindowID)
    DisplayGeometry.swift Usable/full frames in top-left global coordinates
    StripLayout.swift     Packed variable-width geometry, slot fallback, parking, target frames
    StripOrder.swift      Focus wrap, reorder bounds, insert/remove rules
    WindowMatcher.swift   AX↔CG matching algorithm
    AnimationCurve.swift  Durations, easing, progress for slide transitions
  TabSwitcherWindowKit/   Window inspection and mutation (importable, tested by AXProbe)
    DisplayProvider.swift NSScreen → top-left global display geometry
    AXBridge.swift        Typed wrappers for AX attributes, frames, focus
    WindowScanner.swift   CG enumeration, AX eligibility, matching, focus snapshot
    WindowDriver.swift    Serial queue: latest-wins layouts, packed widths, barrier restores, focus
  TabSwitcher/            The menu-bar app
    main.swift            NSApplication (accessory) + AppDelegate
    AppDelegate.swift     Wiring: permissions, hotkeys, mode, HUD, status item, reopen
    Core/ModeController.swift  Session state machine, enter/scan/diff/exit/cancel
    Core/Preferences.swift     Shared options persisted in UserDefaults
    Input/HotKeyManager.swift  Carbon global hotkeys + layout-change re-registration
    Input/KeyboardLayout.swift TIS + UCKeyTranslate printed-letter → keycode resolution
    Permissions/PermissionManager.swift  Trust polling and System Settings links
    UI/HUDController.swift       Optional non-activating HUD panel
    UI/OnboardingView.swift      SwiftUI options/setup/permission window
    UI/StatusBarController.swift Menu-bar item and menu
  AXProbe/main.swift      Diagnostics and real-window verification tool
Tests/TabSwitcherCoreTests/  XCTest coverage for layout, order and matching
Scripts/build-app.sh         Build + bundle + sign
Resources/Info.plist         Bundle metadata (LSUIElement, bundle id, minimum OS)
```

### Coordinate spaces

AppKit screens use bottom-left origin coordinates; Accessibility and Core Graphics
window frames use top-left global coordinates. `DisplayProvider` converts the
primary screen's `frame`/`visibleFrame` once, and all strip math, scanning and
window mutations operate in top-left global coordinates. The primary display is
`NSScreen.screens.first`.

### AX↔CG matching (why and how)

Core Graphics is the source of truth for *which on-screen windows exist and where
they are*: it lists on-screen layer-0 windows on the current Space, in front-to-back
order, with a process ID, a `CGWindowID` and bounds. Accessibility is the source of
truth for *the objects we can manipulate* and for metadata CG does not reliably
provide (titles, subrole, settable position, focus, minimized state).

The two systems expose separate window identifiers and can disagree briefly while
a window is opening, closing or animating, so TabSwitcher matches them:

1. A managed window's identity is `WindowID(pid, cgWindowID)`.
2. For each process, the scanner reads CG's windows and AX's `AXWindows` list, and
   filters the AX list to eligible standard windows.
3. **Preserved bindings first:** each window's previous AX element is kept while
   it still exists and appears in the new AX candidate list. This keeps identity
   stable during the short interval when our own moves make geometry stale.
4. **Greedy geometry matching** fills the rest: candidate pairs are ordered by a
   geometric error over position and size, and only pairs within a tolerance of
   24 pt on each of x, y, width and height are eligible. If titles are known on
   both sides and agree, that pair is preferred over a closer pair with a
   different title. The matching is strictly one-to-one.
5. Unmatched AX candidates (dialogs, panels, full-screen windows, off-Space
   windows) are ignored; unmatched CG windows cannot be managed without an AX
   handle.
6. Titles shown in the HUD/status come from AX, not CG (CG titles are optional and
   often absent without Screen Recording access).

The full-screen heuristic is geometric: if the AX or CG frame covers the entire
primary display frame including the menu-bar area (within 4 pt), it is treated as
a full-screen window and excluded, and the scan reports that the active Space is
a full-screen Space. Native full-screen windows live on a separate Space, so
they also do not appear in CG's on-screen/current-Space list. A full-screen
Space pauses an active session without discarding its desktop windows.

## Driving windows safely

All window mutations and focus requests run on one serial `WindowDriver` queue so
two key presses can never interleave their AX calls.

- Layouts are **latest wins**: rapid `H`/`L` presses collapse to the newest
  arrangement; older pending layouts are dropped.
- Restore jobs are **barriers**: submitting a restore clears pending layouts, and
  any layout submitted afterwards runs after it. Restore re-reads the saved AX
  references, skips windows that no longer exist or are minimized, and tries to
  restore the exact saved focus:
  1. the saved window if it was managed and still exists,
  2. otherwise the raw focused window element (e.g. a dialog),
  3. otherwise re-activate the previously frontmost app (by PID, then bundle ID).
- Focus first asks AppKit to activate the owning application, then sets
  `AXFrontmost`, `AXFocusedWindow`, raises the window, and sets `AXMain`/
  `AXFocused`, polling briefly (a few tens of milliseconds) for the application
  to actually become frontmost. A window only counts as focused when its
  application is frontmost **and** the window reports focus through AX. Driver
  operations are always performed on background queues; the main run loop remains
  free to process AppKit activation requests.
- Frames are applied as size first, then position, which works better with apps
  that clamp origin relative to size. Some apps refuse or clamp sizes/positions;
  those failures are reported in the menu-bar status rather than crashing.
- AX calls use short messaging timeouts so one unresponsive app cannot stall the
  queue indefinitely.

## AXProbe (diagnostics)

`AXProbe` exercises the same scanner/driver stack as the app, from the command
line. The calling process needs Accessibility permission.

```bash
swift build
BIN="$(swift build --show-bin-path)/AXProbe"

# List eligible windows (read-only)
"$BIN" scan
"$BIN" scan --pids 1234,5678

# Move, focus, reorder and restore ONLY the explicitly selected windows
"$BIN" exercise --ids 1234:55,5678:77
"$BIN" exercise --pids 1234,5678
```

`exercise` refuses to run without `--pids` or `--ids`. It saves the selected
windows' frames and focus, focuses the first/middle/last positions, performs one
reorder, then restores the original frames and focus and exits non-zero on any
mismatch. It prints each window's app, title, frame, expected frame and focus
result. `TABSWITCHER_AX_DEBUG=1` prints focus/activation diagnostics to stderr.
`TABSWITCHER_TRACE_LAYOUT=1` emits one trace line per moved/restored window:
`(operation, bundleId, windowTitle, requestedRect, actualRect, delta)`.

## Limitations and known constraints

- **Primary display only.** The carousel uses `NSScreen.screens.first`; other
  displays are neither laid out nor scanned. Windows on other Spaces are not
  managed; switching to another Space (normal or full-screen, including via
  `Cmd+Tab`) pauses the session and preserves the desktop window state until
  you return.
- **One display at a time, no cross-display moves.** This is an intentional MVP
  boundary.
- **App size limits are respected, not overridden.** A window that clamps to a
  minimum width/height is placed using the size it actually accepted; a window
  that refuses to move or focus is left alone and reported. Restore can therefore
  differ from the saved frame only if the app itself refuses the saved geometry.
- **Full-screen detection is heuristic.** It uses the public "covers the full
  display including menu bar" test instead of the undocumented `AXFullScreen`
  attribute. Full-screen Spaces pause rather than extend the managed strip; the
  full-screen window itself is left untouched.
- **Other window managers can fight TabSwitcher.** Tools that continuously tile or
  relocate windows (yabai, Rift, native tiling, etc.) may immediately override
  TabSwitcher's frames or steal activation; behavior alongside them is not
  supported.
- **Smooth snapshot sliding requires Screen Recording permission.** The
  compositor overlay uses ScreenCaptureKit to capture window thumbnails and a
  window-free desktop backdrop; without that permission (or before snapshots are
  ready) switching is animation-less: layouts commit directly with no live-AX
  slide fallback. The options window shows the status and has an Enable button.
  Resizing and mouse-drag frames still write position/size live when enabled, so
  an app that clamps or steps its size may move less smoothly and the strip
  re-seats to the accepted width. Restores and quit restore are always instant.
- **Overlay snapshots are thumbnails, not live content.** During a 240–320 ms
  slide the screen shows the cached thumbnails/backdrop over a borderless panel;
  real windows are committed once at settle. Rapid inputs retarget the overlay
  from its current visual position and coalesce to the latest target.
- **Multi-display conversion is centralized and tested, but management remains
  primary-display only** (`NSScreen.screens.first`). Secondary display geometry
  with negative origins and mixed backing scales is covered by `CoordinateSpace`
  tests for future multi-display work.
- **Escape is never consumed by default.** It is only captured in management
  mode when **Escape cancels management mode** is turned on; otherwise it always
  passes through. Z/H/L always require Option (and Shift for moves).
- **Menus and other non-standard windows are skipped** by the subrole/role filter.
- **Not sandboxed / not Mac App Store.** It needs Accessibility access to other
  apps' windows, which the App Sandbox does not allow. It is intended for local
  builds signed with your own identity.

## What has been tested (and what has not)

Tested in this environment (macOS 27.3, arm64, Swift 6.4.4):

- `swift build` completes without errors or warnings for all targets.
- `swift test`: **63 unit tests, 0 failures** covering strip layout geometry
  (packed variable-width layout with flush neighbours, optional equal gaps with
  anchored resize, Retina pixel-snapped flush targets, resize shifting neighbours outward without shrinking them,
  anchored mouse-resize layouts including non-active edge windows, endpoint
  clamping, non-zero screen origin, oversized windows, parking),
  strip ordering (wrap, bounded reorder, insertion, removal neighbor rules, empty
  state), AX↔CG matching (exact/approximate matches, size disagreement,
  one-to-one assignment, title tie-breaking, prior bindings), `CoordinateSpace`
  conversions (single display, dual/triple displays with negative X/Y,
  notch/menu-bar/Dock insets, mixed Retina/non-Retina snapping, flush snapped
  edges), and animation curves/spring (instant/zero/negative durations, endpoint
  values, easing shapes, monotonic progress, interpolation direction, preset
  ordering, critically damped monotonic settle).
- `./Scripts/build-app.sh release` produces a correctly structured, ad-hoc-signed
  `TabSwitcher.app`; launching it showed the SwiftUI setup window and menu-bar
  status item, and the app reported granted Accessibility access in that run.
- **Real-window engine test via `AXProbe`:** with a competing tiling window
  manager paused (Rift was active in this desktop and was temporarily stopped, then
  resumed):
  - 6 windows of one app (TextEdit): entry frames, active centered, first and
    last positions clamped, reorder, restore of all frames and focus — all passed.
  - 8 windows across 3 apps (TextEdit, Activity Monitor, Calculator): the same
    sequence including focus at first/middle/last index — all passed.
  - Failures encountered earlier were traced to (a) the CLI probe blocking its own
    run loop so AppKit could not process activation, and (b) the tiling manager
    re-moving windows; both were resolved in the probe/testing setup, not papered
    over in the driver. A window smaller than an app's enforced minimum size
    exposed expected clamping on restore (TextEdit widened to its minimum).

Not yet verified by an automated or interactive end-to-end run:

- Real physical key presses driving the Carbon hotkeys in the final bundle
  (`⌥Z`, `⌥H/L`, `⌥⇧H/L`, `⌥⇧=`, `⌥⇧-`, optional `Esc`), including layout changes (only the keycode
  resolver was checked against the ABC layout, resolving Z→6, H→4, L→37).
- Perceived smoothness/visual quality of the slide animations with real app
  windows, and animation interruption under rapid key presses. The animation
  timing/easing math is unit-tested and the driver/probe compile and run
  instant/reorder layouts, but no interactive end-to-end visual check has been
  performed yet.
- Full interactive transitions through the bundled app's `ModeController`
  (enter via hotkey, periodic 300 ms scans adding/closing/minimizing windows,
  external focus adoption, new-window insertion and selection live).
- Visual behavior of the optional HUD (including clicking a HUD tab, the bold
  active tab, icon-only collapse and hover expansion, and the Dock hide/move
  options),
  options window after grant/revoke/reopen, and the
  "Close"/"Open System Settings"/"Recheck" buttons, beyond the initial setup
  window shown at launch.
- Permission revocation while a session is active, quit-during-session restore,
  multi-Space/full-screen edge cases, keyboard layouts other than ABC, and
  behavior on macOS 14–26 (built and tested only on macOS 27.3 here).
- Interaction with other tiling/window managers is explicitly unsupported.

Manual smoke test on a normal desktop:

1. Build the bundle, grant Accessibility (and optionally Screen Recording in the
   options window for smooth snapshot-sliding; without it switching is
   animation-less and snaps directly). Open 3 apps (at least one with two windows).
2. Press `⌥Z`; check windows tile flush with the desktop edges/insets and the
   active window is centered/focused. Press `⌥L`/`⌥H` repeatedly and rapidly:
   the slide should be GPU-smooth, retarget to the latest target without
   jumping, and settle with windows flush/pixel-aligned. Use `TABSWITCHER_TRACE_LAYOUT=1`
   on the binary to inspect requested vs actual frames/deltas.
3. Try `⌥⇧L`/`⌥⇧H`, `⌥⇧=`/`⌥⇧-`, mouse edge/body drags on active, edge and
   partially visible windows, and verify no 1 px seams or clamping drift.
4. Turn Screen Recording off (or disable **Animate window transitions**) and
   confirm switching is animation-less, immediate, and settles on exact aligned
   targets.
5. Exit with `⌥Z` (restores frames/selected focus). With **Escape cancels
   management mode** enabled verify `Esc` restores frames and previous focus;
   with it off verify `Esc` passes through. Switch to a fullscreen/other Space
   and return to verify state is preserved.
