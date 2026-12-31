import AppKit
import ApplicationServices
import Foundation
import TabSwitcherCore
import TabSwitcherWindowKit

struct ManagedWindow {
    let id: WindowID
    let pid: pid_t
    var appName: String
    var bundleIdentifier: String?
    var title: String
    let axElement: AXUIElement
    var frame: CGRect
    var isFocused: Bool
}

struct HUDItem: Identifiable {
    let id: String
    let windowID: WindowID
    let pid: pid_t
    let appName: String
    let title: String
    let isActive: Bool
}

/// Owns management-mode state and coordinates scanning, ordering and the
/// window driver. All methods and callbacks run on the main queue.
final class ModeController {
    // MARK: Public read-only state for the UI

    private(set) var isActive = false
    private(set) var isEntering = false
    private(set) var windows: [ManagedWindow] = []
    private(set) var order = StripOrder()
    private(set) var geometry: DisplayGeometry?
    private(set) var sessionScreen: NSScreen?
    private(set) var lastStatusMessage: String?
    /// True while the active Space does not show **any** managed desktop
    /// window (a full-screen Space, another desktop Space, or Cmd+Tab
    /// switching to a window on another Space). The strip state is preserved
    /// and paused instead of being torn down.
    private(set) var isSpacePaused = false
    /// Managed windows that still exist but are on another Space (usually a
    /// full-screen Space). They stay in the session order and state, but are
    /// hidden from the active strip and never moved while dormant.
    private var dormantIDs: Set<WindowID> = []

    /// Set by the app from the "Animate resizing" preference. When false (or
    /// when Reduce Motion is enabled) size changes snap immediately.
    var resizeAnimationsEnabled = true
    var switchAnimationsEnabled = true
    /// Gap in pixels between neighbouring windows (0...120). Default 12.
    var windowGap: CGFloat = 12 {
        didSet {
            guard oldValue != windowGap, isActive, !isSpacePaused else { return }
            submitLayout(focus: false, guardResize: true)
        }
    }

    /// Called whenever mode state, window metadata, order or status changes.
    var onStateChanged: (() -> Void)?
    /// Called when Option+Z is pressed without Accessibility permission.
    var onPermissionRequired: (() -> Void)?

    /// Per-window widths for the current session. Initialized to half the
    /// usable width and changed for the active window by the resize shortcuts.
    private var windowWidths: [WindowID: CGFloat] = [:]
    /// Size limits learned from an app clamping a requested resize. They stop
    /// repeated resize presses from animating into the limit and snapping back.
    private var effectiveMinWidths: [WindowID: CGFloat] = [:]
    private var effectiveMaxWidths: [WindowID: CGFloat] = [:]

    /// IDs visible on the active Space, in carousel order.
    private var visibleIDsInOrder: [WindowID] {
        order.ids.filter { !dormantIDs.contains($0) }
    }

    /// Managed windows on the active Space, in carousel order.
    private var visibleWindows: [ManagedWindow] {
        Self.visibleWindows(in: windows, orderedBy: visibleIDsInOrder)
    }

    /// Builds an ID lookup that tolerates duplicate IDs instead of trapping.
    private static func index(_ windows: [ManagedWindow]) -> [WindowID: ManagedWindow] {
        Dictionary(windows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// Visible windows in carousel order from a prebuilt lookup, so hot paths
    /// (the per-frame interaction poll) build the dictionary only once.
    private static func visibleWindows(
        in windows: [ManagedWindow],
        orderedBy ids: [WindowID],
        index byID: [WindowID: ManagedWindow]? = nil
    ) -> [ManagedWindow] {
        let lookup = byID ?? index(windows)
        return ids.compactMap { lookup[$0] }
    }

    var statusText: String {
        if isEntering { return "Scanning windows…" }
        if isActive {
            let count = visibleWindows.count
            let base = "Managing \(count) window\(count == 1 ? "" : "s")"
            if isSpacePaused {
                return base + " — paused on another Space"
            }
            if count < order.count {
                return base + " (\(order.count - count) on another Space)"
            }
            return base
        }
        return lastStatusMessage ?? "Ready"
    }

    /// Items in carousel order on the active Space. Empty while not managing.
    var hudItems: [HUDItem] {
        guard isActive else { return [] }
        let byID = Self.index(windows)
        let activeID = order.activeID
        return visibleIDsInOrder.compactMap { id in
            guard let window = byID[id] else { return nil }
            return HUDItem(
                id: id.description,
                windowID: id,
                pid: window.pid,
                appName: window.appName,
                title: window.title,
                isActive: id == activeID
            )
        }
    }

    // MARK: Private state

    private struct Snapshot {
        var savedWindows: [SavedWindowState]
        let focus: RestoreFocus
    }

    private struct ScanOutcome {
        let result: ScanResult
        /// Managed windows that still exist (are not minimized or closed) but
        /// are not visible on the active Space, for example because the user
        /// switched to another Space, a full-screen Space, or Cmd+Tabbed to a
        /// window on another Space.
        let dormantIDs: Set<WindowID>
        /// Managed windows confirmed gone from CG's all-window list.
        let confirmedClosedIDs: Set<WindowID>
        /// Managed windows whose scan result was inconclusive (AX timeout or
        /// partially failed read). Their state must be carried over unchanged.
        let unknownIDs: Set<WindowID>
    }

    private var snapshot: Snapshot?
    private var sessionID = UUID()
    private var revision: UInt64 = 0

    private let scanner = WindowScanner()
    private let scannerQueue = DispatchQueue(label: "com.tabswitcher.window-scanner", qos: .userInitiated)
    /// Separate high-priority queue for the live mouse interaction probe so a
    /// slow full scan can never delay neighbour updates during a drag.
    private let interactionQueue = DispatchQueue(label: "com.tabswitcher.window-interaction", qos: .userInteractive)
    private let driver = WindowDriver()
    private let closeMonitor = WindowCloseMonitor()
    private let recoveryWatchdog = CrashRecoveryWatchdog()
    private var restoreSubmissionPending = false

    private var scanTimer: Timer?
    private var scanInFlight = false
    private var activeScanToken: UUID?
    private var resizeMonitorTimer: Timer?
    private var resizeCheckInFlight = false
    /// Timestamp of the last interaction probe while no mouse button is down.
    /// Idle probes are throttled so a 120 Hz timer does not issue AX calls
    /// continuously when the user is not dragging or resizing anything.
    private var lastIdleInteractionPoll: TimeInterval = 0
    /// Ignore observed frame changes (our own animated layouts/normalization)
    /// until this time. Mouse drags and edge resizes are adopted only after
    /// it passes.
    private var ignoreObservedResizeUntil = Date.distantPast
    /// Windows whose focus may still arrive late from macOS after one of our
    /// own focus requests (the previous and requested window). Observations
    /// of these are ignored only until the requested window is seen focused or
    /// the deadline passes; a click on any other window is adopted immediately.
    private var programmaticFocusWindowIDs: Set<WindowID> = []
    private var programmaticFocusUntil = Date.distantPast
    /// Newest submitted layout revision, and the newest one that focuses a
    /// window. Polling and scanning pause while a layout is in flight so our
    /// own intermediate AX frames are never adopted as user input.
    private var pendingLayoutRevision: UInt64?
    private var pendingFocusLayoutRevision: UInt64?
    /// Number of consecutive scans in which a window was not observed. A
    /// window is removed only after two misses so one transient AX timeout
    /// cannot reshuffle the strip.
    private var missingScanCounts: [WindowID: Int] = [:]
    /// Consecutive scans in which a window looked dormant (on another Space).
    /// Dormant transitions need the same two-scan hysteresis as removal so a
    /// single noisy scan cannot drop a window from the strip and snap back.
    private var pendingDormantCounts: [WindowID: Int] = [:]

    private var workspaceObserver: NSObjectProtocol?
    private var terminationObserver: NSObjectProtocol?
    private var screenParametersObserver: NSObjectProtocol?

    init() {
        driver.onLayoutFinished = { [weak self] revision, failures, sizes, frames in
            self?.layoutFinished(
                revision: revision,
                failures: failures,
                sizes: sizes,
                frames: frames
            )
        }
        driver.onRestoreFinished = { [weak self] summary in
            self?.restoreFinished(summary)
        }
        closeMonitor.onWindowDestroyed = { [weak self] id in
            self?.handleClosedWindows([id])
        }
        // Cmd+Tab / app activation changes are adopted immediately instead of
        // waiting for the 300 ms scan.
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleExternalActivation()
        }
        // Cmd+Q / app termination removes all windows of that process at once,
        // even while paused in another Space.
        terminationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                as? NSRunningApplication else { return }
            self?.handleApplicationTerminated(pid: app.processIdentifier)
        }
        screenParametersObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleScreenParametersChanged()
        }
    }

    deinit {
        if let workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
        }
        if let terminationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(terminationObserver)
        }
        if let screenParametersObserver {
            NotificationCenter.default.removeObserver(screenParametersObserver)
        }
        closeMonitor.sync([])
    }

    // MARK: Hotkey entry points

    func toggleMode() {
        if isActive {
            exitKeep()
        } else {
            enterMode()
        }
    }

    func focusLeft() {
        focusVisible(by: -1)
    }

    func focusRight() {
        focusVisible(by: 1)
    }

    private func focusVisible(by offset: Int) {
        guard isActive, !isSpacePaused else { return }
        let visible = visibleIDsInOrder
        guard visible.count > 0 else { return }
        let current = order.activeID.flatMap { visible.contains($0) ? $0 : nil } ?? visible[0]
        guard let index = visible.firstIndex(of: current) else { return }
        let target = visible[(index + offset + visible.count) % visible.count]
        guard target != order.activeID else { return }
        selectWindow(target, programmatic: true)
    }

    func moveLeft() {
        moveVisibleActive(by: -1)
    }

    func moveRight() {
        moveVisibleActive(by: 1)
    }

    private func moveVisibleActive(by offset: Int) {
        guard isActive, !isSpacePaused else { return }
        let visible = visibleIDsInOrder
        guard let active = order.activeID,
              let index = visible.firstIndex(of: active) else { return }
        let targetIndex = index + offset
        guard visible.indices.contains(targetIndex) else { return }
        let neighbor = visible[targetIndex]
        guard order.swap(active, neighbor) else { return }
        syncWindowsWithOrder()
        submitLayout(focus: true, usesSwitchAnimation: true)
    }

    /// Focuses a specific managed window, used by clicking a HUD tab.
    func focusWindow(_ id: WindowID) {
        guard isActive, !isSpacePaused,
              order.ids.contains(id), !dormantIDs.contains(id),
              order.activeID != id else { return }
        selectWindow(id, programmatic: true)
    }

    /// Shared focus-switch path for every way of selecting a window (keys,
    /// HUD clicks, direct window clicks, Cmd+Tab and activation). All of them
    /// select the window and submit the same animated layout request.
    /// `programmatic` marks focus we asked macOS to change (so stale focus
    /// reports from the outgoing window must be ignored briefly); clicks the
    /// OS already handled pass false.
    private func selectWindow(_ id: WindowID, programmatic: Bool) {
        let previous = order.activeID
        order.select(id)
        syncWindowsWithOrder()
        if programmatic {
            var stale = programmaticFocusWindowIDs
            stale.insert(id)
            if let previous { stale.insert(previous) }
            programmaticFocusWindowIDs = stale
        } else {
            clearProgrammaticFocusTracking()
        }
        submitLayout(focus: true, usesSwitchAnimation: true)
    }

    private func clearProgrammaticFocusTracking() {
        programmaticFocusWindowIDs.removeAll()
        programmaticFocusUntil = .distantPast
    }

    /// Returns the focused window if it should be adopted as a user focus
    /// change. Late focus reports for windows involved in our own focus
    /// request are ignored; once the requested window is observed focused, the
    /// stale set is cleared so the next user click is adopted immediately.
    private func observedFocusChange(_ focusedID: WindowID?) -> WindowID? {
        guard let focusedID else { return nil }
        if Date() >= programmaticFocusUntil {
            clearProgrammaticFocusTracking()
            return focusedID
        }
        if focusedID == order.activeID {
            clearProgrammaticFocusTracking()
            return focusedID
        }
        if programmaticFocusWindowIDs.contains(focusedID) {
            return nil
        }
        return focusedID
    }

    /// Option+Shift+=: widen the active window. Neighbours keep their sizes and
    /// the packed group shifts outward around the centered active window.
    func growActiveWindow() {
        resizeActiveWindow(by: 1)
    }

    /// Option+Shift+-: narrow the active window.
    func shrinkActiveWindow() {
        resizeActiveWindow(by: -1)
    }

    private func resizeActiveWindow(by direction: Int) {
        guard isActive, !isSpacePaused,
              let geometry, let activeID = order.activeID else { return }
        let usable = geometry.usableFrame
        let step = max(48, (usable.width * 0.05).rounded())
        let baseMin = min(usable.width, max(160, (usable.width * 0.15).rounded()))
        let baseMax = max(baseMin, usable.width)
        let current = windowWidths[activeID] ?? (usable.width / 2)
        let minWidth = min(max(baseMin, effectiveMinWidths[activeID] ?? baseMin), baseMax)
        let maxWidth = max(current, min(baseMax, effectiveMaxWidths[activeID] ?? baseMax))
        // Never push a window up just because it is already narrower than the
        // keyboard minimum (for example after a mouse resize below it).
        let lowerBound = min(current, minWidth)
        let updated = min(max(current + CGFloat(direction) * step, lowerBound), maxWidth)
        guard abs(updated - current) > 0.5 else { return }
        windowWidths[activeID] = updated
        submitLayout(
            focus: true,
            usesResizeAnimation: true,
            guardResize: true
        )
    }

    // MARK: Entering

    private func enterMode() {
        guard !isActive, !isEntering else { return }
        guard AXIsProcessTrusted() else {
            onPermissionRequired?()
            return
        }
        guard let display = DisplayProvider.primaryDisplay() else {
            lastStatusMessage = "No primary display available."
            onStateChanged?()
            return
        }

        isEntering = true
        geometry = display.geometry
        sessionScreen = display.screen
        onStateChanged?()

        let fullFrame = display.geometry.fullFrame
        // Usually the user is working in another app when Option+Z is pressed.
        // Right after the setup window closes, however, TabSwitcher itself can
        // still be frontmost for a moment; scanning immediately would miss the
        // real focused window and default to the leftmost one.
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let selfIsFrontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier == ownPID

        let beginScan = { [weak self] in
            guard let self, self.isEntering else { return }
            self.scannerQueue.async { [weak self] in
                guard let self else { return }
                self.scanner.reset()
                let result = self.scanner.scan(primaryFullFrame: fullFrame)
                DispatchQueue.main.async {
                    self.finishEntering(result: result, display: display)
                }
            }
        }

        if selfIsFrontmost {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: beginScan)
        } else {
            beginScan()
        }
    }

    private func finishEntering(result: ScanResult, display: DisplayProvider.PrimaryDisplay) {
        guard isEntering else { return }
        isEntering = false

        guard AXIsProcessTrusted() else {
            geometry = nil
            sessionScreen = nil
            onPermissionRequired?()
            onStateChanged?()
            return
        }

        if result.isFullScreenSpace {
            geometry = nil
            sessionScreen = nil
            isSpacePaused = false
            lastStatusMessage = "A fullscreen Space is separate from the desktop. Switch to a desktop Space to start managing."
            onStateChanged?()
            return
        }

        guard !result.windows.isEmpty else {
            geometry = nil
            sessionScreen = nil
            lastStatusMessage = "No eligible windows on the main display."
            NSSound.beep()
            onStateChanged?()
            return
        }

        let sorted = result.windows.sorted(by: Self.sortByInitialPosition)
        let ids = sorted.map(\.id)
        let activeID = result.focus.focusedWindowID.flatMap { ids.contains($0) ? $0 : nil } ?? ids[0]

        windows = sorted.map {
            ManagedWindow(
                id: $0.id,
                pid: $0.pid,
                appName: $0.appName,
                bundleIdentifier: $0.bundleIdentifier,
                title: $0.title,
                axElement: $0.axElement,
                frame: $0.frame,
                isFocused: $0.isFocused
            )
        }
        order = StripOrder(ids: ids, activeID: activeID)
        syncCloseMonitor()
        windowWidths = Dictionary(
            ids.map { ($0, display.geometry.usableFrame.width / 2) },
            uniquingKeysWith: { first, _ in first }
        )
        geometry = display.geometry
        sessionScreen = display.screen
        sessionID = UUID()
        isSpacePaused = false
        missingScanCounts.removeAll()
        pendingDormantCounts.removeAll()
        snapshot = Snapshot(
            savedWindows: result.windows.map {
                SavedWindowState(
                    id: $0.id,
                    pid: $0.pid,
                    axElement: $0.axElement,
                    frame: $0.frame,
                    bundleIdentifier: $0.bundleIdentifier,
                    title: $0.title
                )
            },
            focus: RestoreFocus(
                windowID: result.focus.focusedWindowID,
                focusedAX: result.focus.focusedAX,
                frontmostPID: result.focus.frontmostPID,
                frontmostBundleIdentifier: result.focus.frontmostBundleIdentifier
            )
        )
        isActive = true
        restoreSubmissionPending = false
        lastStatusMessage = "Managing \(windows.count) window\(windows.count == 1 ? "" : "s")"
        persistRecoverySnapshot()
        startScanTimer()
        startResizeMonitor()
        submitLayout(focus: true, guardResize: true)
    }

    // MARK: Leaving

    /// Option+Z while managing: put every window back at the frame it had
    /// before entering management mode, while keeping the window selected in
    /// the carousel focused. (Escape restores the same frames but returns
    /// focus to whatever was focused before entering.)
    private func exitKeep() {
        guard isActive else { return }
        stopScanTimer()

        let saved = restorableSavedWindows(snapshot?.savedWindows ?? [])
        let activeID = order.activeID
        let active = windows.first { $0.id == activeID }
        let activeApp = active.flatMap {
            NSRunningApplication(processIdentifier: $0.pid)
        }
        let focus = RestoreFocus(
            windowID: activeID,
            focusedAX: active?.axElement,
            frontmostPID: active?.pid,
            frontmostBundleIdentifier: activeApp?.bundleIdentifier
        )
        let request = makeRestoreRequest(saved: saved, focus: focus)

        isActive = false
        snapshot = nil
        restoreSubmissionPending = true
        clearSessionState()
        lastStatusMessage = "Restoring windows to their previous positions…"
        driver.submitRestore(request)
        onStateChanged?()
    }

    /// Escape: restore every saved window that still exists and the old focus.
    func cancel() {
        guard isActive else { return }
        stopScanTimer()

        let saved = restorableSavedWindows(snapshot?.savedWindows ?? [])
        let focus = snapshot?.focus ?? RestoreFocus(
            windowID: nil,
            focusedAX: nil,
            frontmostPID: nil,
            frontmostBundleIdentifier: nil
        )

        let request = makeRestoreRequest(saved: saved, focus: focus)

        isActive = false
        snapshot = nil
        restoreSubmissionPending = true
        clearSessionState()
        lastStatusMessage = "Restoring previous layout…"
        driver.submitRestore(request)
        onStateChanged?()
    }

    /// Called when all managed windows close or are minimized.
    private func finishBecauseNoWindowsRemain() {
        stopScanTimer()
        recoveryWatchdog.disarm()
        RecoveryStore.clear()
        restoreSubmissionPending = false
        isActive = false
        snapshot = nil
        clearSessionState()
        lastStatusMessage = "No windows left; management mode ended."
        onStateChanged?()
    }

    /// Called when Accessibility trust is revoked while managing. Restoring is
    /// impossible without the permission, so leave every window in place.
    func abortForPermissionLoss() {
        guard isActive || isEntering else { return }
        stopScanTimer()
        // Keep the recovery marker on disk so a later launch with Accessibility
        // permission can put the windows back, but disarm the live watchdog.
        recoveryWatchdog.disarm()
        restoreSubmissionPending = false
        isActive = false
        isEntering = false
        snapshot = nil
        clearSessionState()
        lastStatusMessage = "Accessibility permission was revoked. Windows were left in place; relaunch with access to restore them."
        onStateChanged?()
    }

    /// Called from `applicationWillTerminate`. If a session is still active,
    /// restore synchronously so quitting cannot strand windows in the carousel.
    func restoreForTermination() {
        guard isActive else {
            if isEntering {
                isEntering = false
                clearSessionState()
            }
            // Let a previously requested Escape/exit restore finish before exit.
            driver.flushSynchronously()
            if restoreSubmissionPending {
                restoreSubmissionPending = false
                RecoveryStore.clear()
            }
            recoveryWatchdog.disarm()
            return
        }

        stopScanTimer()
        let saved = restorableSavedWindows(snapshot?.savedWindows ?? [])
        let focus = snapshot?.focus ?? RestoreFocus(
            windowID: nil,
            focusedAX: nil,
            frontmostPID: nil,
            frontmostBundleIdentifier: nil
        )
        let request = makeRestoreRequest(saved: saved, focus: focus)

        isActive = false
        snapshot = nil
        clearSessionState()
        let summary = driver.restoreImmediately(request)
        recoveryWatchdog.disarm()
        if summary.failed == 0 {
            RecoveryStore.clear()
        }
    }

    // MARK: Crash recovery persistence

    private func persistRecoverySnapshot() {
        guard let snapshot else { return }
        guard let url = RecoveryStore.defaultFileURL() else { return }
        let focus = RecoveryFocus(
            windowPID: snapshot.focus.windowID?.pid,
            windowCGID: snapshot.focus.windowID?.cgWindowID,
            frontmostPID: snapshot.focus.frontmostPID,
            frontmostBundleIdentifier: snapshot.focus.frontmostBundleIdentifier
        )
        let recovery = RecoverySnapshot(
            windows: snapshot.savedWindows.map {
                RecoveryWindow(
                    pid: $0.pid,
                    cgWindowID: $0.id.cgWindowID,
                    frame: RecoveryRect($0.frame),
                    bundleIdentifier: $0.bundleIdentifier,
                    title: $0.title
                )
            },
            focus: focus
        )
        if RecoveryStore.save(recovery, to: url) {
            recoveryWatchdog.arm(recoveryURL: url)
        }
    }

    private func handleScreenParametersChanged() {
        guard isActive, !isEntering,
              let display = DisplayProvider.primaryDisplay() else { return }
        geometry = display.geometry
        sessionScreen = display.screen
        let maxWidth = display.geometry.usableFrame.width
        for id in windowWidths.keys {
            windowWidths[id] = min(windowWidths[id] ?? maxWidth, maxWidth)
        }
        guard !isSpacePaused else { return }
        submitLayout(focus: false, guardResize: true)
    }

    func noteRecoveryStatus(_ message: String) {
        guard !isActive else { return }
        lastStatusMessage = message
        onStateChanged?()
    }

    private func clearSessionState() {
        pendingLayoutRevision = nil
        pendingFocusLayoutRevision = nil
        activeScanToken = nil
        scanInFlight = false
        windows = []
        order = StripOrder()
        geometry = nil
        sessionScreen = nil
        isSpacePaused = false
        clearProgrammaticFocusTracking()
        missingScanCounts.removeAll()
        pendingDormantCounts.removeAll()
        dormantIDs.removeAll()
        windowWidths.removeAll()
        effectiveMinWidths.removeAll()
        effectiveMaxWidths.removeAll()
        closeMonitor.sync([])
    }

    // MARK: Periodic scan

    private func startScanTimer() {
        stopScanTimer()
        let timer = Timer(timeInterval: 0.30, repeats: true) { [weak self] _ in
            self?.scheduleScan()
        }
        RunLoop.main.add(timer, forMode: .common)
        scanTimer = timer
    }

    private func stopScanTimer() {
        scanTimer?.invalidate()
        scanTimer = nil
        activeScanToken = nil
        scanInFlight = false
        stopResizeMonitor()
    }

    /// Fast polling of the active window (and any window whose vertical edge
    /// is under the cursor) lets mouse-drag resizing and moving reflow
    /// neighbours promptly between the 300 ms full scans. Neighbours are moved
    /// instantly with each poll so they stay glued instead of sliding behind.
    private func startResizeMonitor() {
        stopResizeMonitor()
        let displayRate = Double(sessionScreen?.maximumFramesPerSecond ?? 60)
        let rate = min(max(displayRate, 60), 120)
        let timer = Timer(timeInterval: 1.0 / rate, repeats: true) { [weak self] _ in
            self?.pollWindowInteraction()
        }
        RunLoop.main.add(timer, forMode: .common)
        resizeMonitorTimer = timer
    }

    private func stopResizeMonitor() {
        resizeMonitorTimer?.invalidate()
        resizeMonitorTimer = nil
        resizeCheckInFlight = false
    }

    private func pollWindowInteraction() {
        guard isActive, !isEntering, !isSpacePaused,
              !resizeCheckInFlight,
              geometry != nil else { return }
        // Only probe at the full display rate while a mouse button is down
        // (the only time a window can be dragged or edge-resized). While idle,
        // probe at ~12 Hz, which still gives fast focus adoption without
        // issuing AX IPC 60-120 times a second for the whole session.
        let now = ProcessInfo.processInfo.systemUptime
        if NSEvent.pressedMouseButtons == 0, now - lastIdleInteractionPoll < 0.08 {
            return
        }
        lastIdleInteractionPoll = now

        let activeID = order.activeID
        let cursor = cursorInAXCoordinates()
        let edgeHotZone: CGFloat = 10

        // Build the model lookup once per tick; this path runs at up to the
        // display refresh rate.
        let visible = Self.visibleWindows(in: windows, orderedBy: visibleIDsInOrder)

        // The active window is always probed (body drag / edge resize).
        // Non-active windows are probed only when the cursor is on their
        // vertical edge, keeping the fast path cheap while still making
        // partially visible/edge windows resizable with the mouse.
        var candidates: [(id: WindowID, element: AXUIElement)] = []
        candidates.reserveCapacity(2)
        for window in visible {
            var include = window.id == activeID
            if !include, let cursor, window.frame.width > 0, window.frame.height > 0 {
                let nearEdge = abs(cursor.x - window.frame.minX) <= edgeHotZone
                    || abs(cursor.x - window.frame.maxX) <= edgeHotZone
                let withinHeight = cursor.y >= window.frame.minY - 8
                    && cursor.y <= window.frame.maxY + 8
                if nearEdge && withinHeight {
                    include = true
                }
            }
            if include {
                candidates.append((window.id, window.axElement))
            }
        }
        guard !candidates.isEmpty else { return }

        resizeCheckInFlight = true
        let session = sessionID
        let probeRevision = revision
        let focusCandidates = visible.map { (id: $0.id, element: $0.axElement) }
        interactionQueue.async { [weak self] in
            let observed = candidates.map { candidate in
                (candidate.id, WindowGeometryProbe.frame(of: candidate.element))
            }
            let focused = WindowGeometryProbe.focusedWindow()
            let focusedID = focused.flatMap { focusedElement in
                focusCandidates.first { CFEqual($0.element, focusedElement) }?.id
            }
            DispatchQueue.main.async {
                self?.processObservedInteraction(
                    observed,
                    focusedID: focusedID,
                    session: session,
                    revision: probeRevision
                )
            }
        }
    }

    private func processObservedInteraction(
        _ observed: [(id: WindowID, frame: CGRect?)],
        focusedID: WindowID?,
        session: UUID,
        revision: UInt64
    ) {
        resizeCheckInFlight = false
        guard isActive, !isSpacePaused,
              self.sessionID == session,
              self.revision == revision,
              let geometry else { return }
        // Fast same-app/window click detection: switch as soon as the focus
        // poll sees a different managed window, without waiting for the 300 ms
        // full scan (which caused a visible active-state flash). This is not
        // blocked by our own resize-layout grace period, so a click right
        // after a switch or resize still registers immediately.
        if let focusedID = observedFocusChange(focusedID),
           order.ids.contains(focusedID),
           !dormantIDs.contains(focusedID),
           order.activeID != focusedID {
            selectWindow(focusedID, programmatic: false)
            return
        }
        guard Date() >= ignoreObservedResizeUntil else { return }
        let usable = geometry.usableFrame
        let full = geometry.fullFrame
        if observed.contains(where: { item in
            guard let frame = item.frame else { return false }
            return DisplayGeometry.coversFullScreen(frame, fullFrame: full)
        }) {
            // A managed window just went full-screen before the next scan saw
            // the new Space. Pause immediately and keep the desktop state.
            pauseForOtherSpace()
            return
        }
        let cursor = cursorInAXCoordinates()

        struct Adoption {
            let id: WindowID
            let index: Int
            let frame: CGRect
            let width: CGFloat
            let widthChanged: Bool
        }

        var adoption: Adoption?
        let activeWindows = visibleWindows
        for item in observed {
            guard let frame = item.frame,
                  let index = activeWindows.firstIndex(where: { $0.id == item.id }) else { continue }
            let window = activeWindows[index]
            let observedWidth = min(max(frame.width, 80), usable.width)
            let knownWidth = windowWidths[item.id] ?? (usable.width / 2)
            let widthChanged = abs(observedWidth - knownWidth) > 1.5
            let originChanged = abs(frame.minX - window.frame.minX) > 1.5
            let isActive = item.id == order.activeID

            if widthChanged {
                adoption = Adoption(
                    id: item.id,
                    index: index,
                    frame: frame,
                    width: observedWidth,
                    widthChanged: true
                )
            } else if adoption == nil, isActive, originChanged,
                      let cursor,
                      cursor.x >= frame.minX + 12,
                      cursor.x <= frame.maxX - 12,
                      cursor.y >= frame.minY - 4,
                      cursor.y <= frame.maxY + 4 {
                // Dragging the active window body horizontally glues the
                // whole strip to it; edge drags are handled by widthChanged.
                adoption = Adoption(
                    id: item.id,
                    index: index,
                    frame: frame,
                    width: observedWidth,
                    widthChanged: false
                )
            }
        }

        guard let adoption else { return }
        if adoption.widthChanged {
            windowWidths[adoption.id] = adoption.width
        }
        if let index = windows.firstIndex(where: { $0.id == adoption.id }) {
            windows[index].frame = adoption.frame
        }
        // Pin the dragged/resized window's left edge exactly where the user
        // put it, and snap neighbours to the packed result immediately. No
        // animation runs here: any delay would visibly open a gap while the
        // user is still dragging.
        submitLayout(
            focus: false,
            usesResizeAnimation: false,
            guardResize: false,
            anchoredActiveX: adoption.frame.minX,
            anchoredWindowIndex: adoption.index,
            handsOffWindowID: adoption.id,
            notify: false
        )
    }

    /// Pointer location converted from AppKit bottom-left screen coordinates
    /// to the AX/CG top-left global coordinates used by window frames.
    private func cursorInAXCoordinates() -> CGPoint? {
        guard let primary = NSScreen.screens.first else { return nil }
        let space = CoordinateSpace(primaryFrame: primary.frame)
        return space.appKitPointToQuartz(NSEvent.mouseLocation)
    }

    private func scheduleScan() {
        guard isActive, !scanInFlight, !isEntering,
              pendingLayoutRevision == nil,
              let geometry else { return }
        scanInFlight = true
        let token = UUID()
        activeScanToken = token
        let scanRevision = revision
        let fullFrame = geometry.fullFrame
        let managedSnapshot = windows.map { (id: $0.id, pid: $0.pid, element: $0.axElement) }

        scannerQueue.async { [weak self] in
            guard let self else { return }
            let result = self.scanner.scan(primaryFullFrame: fullFrame)
            let visibleIDs = Set(result.windows.map(\.id))
            var dormant = Set<WindowID>()
            var confirmedClosed = Set<WindowID>()
            var unknown = Set<WindowID>()
            for item in managedSnapshot where !visibleIDs.contains(item.id) {
                // AX could not enumerate/read this app this scan. Do not draw
                // any conclusion from a partial snapshot.
                if result.unknownPIDs.contains(item.pid) {
                    unknown.insert(item.id)
                    continue
                }
                // Missing from CG's all-window list: definitely closed.
                guard result.existingWindowIDs.contains(item.id) else {
                    confirmedClosed.insert(item.id)
                    continue
                }
                // Still exists elsewhere: either minimized, on another Space /
                // full-screen Space, or unreadable (AX timeout).
                switch WindowGeometryProbe.minimizedState(item.element) {
                case .some(false):
                    dormant.insert(item.id)
                case .some(true):
                    break
                case .none:
                    unknown.insert(item.id)
                }
            }
            let outcome = ScanOutcome(
                result: result,
                dormantIDs: dormant,
                confirmedClosedIDs: confirmedClosed,
                unknownIDs: unknown
            )
            DispatchQueue.main.async {
                guard self.activeScanToken == token else { return }
                self.activeScanToken = nil
                self.scanInFlight = false
                guard self.isActive,
                      scanRevision == self.revision,
                      self.geometry?.fullFrame == fullFrame else {
                    return
                }
                self.processScan(outcome)
            }
        }
    }

    private func processScan(_ outcome: ScanOutcome) {
        let result = outcome.result
        guard isActive else { return }
        guard AXIsProcessTrusted() else {
            abortForPermissionLoss()
            return
        }

        let scanByID = Dictionary(
            result.windows.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let currentByID = Self.index(windows)
        let visibleManagedCount = order.ids.filter { scanByID[$0] != nil }.count
        let hasDormantManaged = outcome.dormantIDs.contains { order.ids.contains($0) }

        // A full-screen Space or a Space with none of the managed windows
        // visible means the active desktop is not the session's desktop.
        // Freeze the strip state instead of removing windows hidden by the
        // Space switch; scans keep running so returning resumes immediately.
        let confirmedClosed = outcome.confirmedClosedIDs.intersection(Set(order.ids))
        if result.isFullScreenSpace || (visibleManagedCount == 0 && hasDormantManaged) {
            // Closed-window cleanup runs even while paused in another Space.
            if !confirmedClosed.isEmpty {
                pruneClosedWindows(confirmedClosed)
                syncCloseMonitor()
                if order.ids.isEmpty {
                    finishBecauseNoWindowsRemain()
                    return
                }
                ensureVisibleActiveSelection()
                onStateChanged?()
            }
            pauseForOtherSpace()
            return
        }
        let wasPaused = isSpacePaused
        if wasPaused {
            isSpacePaused = false
            missingScanCounts.removeAll()
            pendingDormantCounts.removeAll()
        }

        var structureChanged = false
        var shouldFocus = false
        // Confirm dormant transitions over two consecutive scans. A single
        // noisy scan (busy app, transient CG omission) must not drop a window
        // from the visible strip and snap it back a moment later.
        var newDormant = dormantIDs
        for id in order.ids {
            if outcome.unknownIDs.contains(id) {
                // Inconclusive scan: keep the window's previous dormant state
                // and pending count untouched.
                continue
            }
            if outcome.dormantIDs.contains(id) {
                if dormantIDs.contains(id) {
                    pendingDormantCounts[id] = nil
                } else {
                    let count = (pendingDormantCounts[id] ?? 0) + 1
                    if count >= 2 {
                        newDormant.insert(id)
                        pendingDormantCounts[id] = nil
                    } else {
                        pendingDormantCounts[id] = count
                    }
                }
            } else {
                pendingDormantCounts[id] = nil
                newDormant.remove(id)
            }
        }
        newDormant = newDormant.filter { order.ids.contains($0) }
        if newDormant != dormantIDs {
            dormantIDs = newDormant
            structureChanged = true
        }
        // If the active window went to another Space, pick a visible window
        // (preferring whatever the user focused) so the remaining desktop
        // windows stay usable.
        if let active = order.activeID, dormantIDs.contains(active) {
            let visibleIDs = order.ids.filter { !dormantIDs.contains($0) }
            if let observed = result.focus.focusedWindowID, visibleIDs.contains(observed) {
                order.select(observed)
                shouldFocus = true
            } else if let first = visibleIDs.first {
                order.select(first)
                // Leave focus with whatever app the user switched to (for
                // example Finder via Cmd+Tab) instead of stealing it back.
                shouldFocus = false
            }
            structureChanged = true
        }

        // Adopt sizes changed outside our own animations (mouse dragging an
        // edge). The fast active-window monitor catches most drags; this also
        // covers non-active windows and any event the monitor missed.
        // The active window is handled by the 30 Hz frame poll instead: a full
        // scan can straddle a fast mouse drag and report an older width.
        var resizeAdopted = false
        var anchoredResizeX: CGFloat?
        var anchoredResizeIndex: Int?
        var anchoredResizeID: WindowID?
        if Date() >= ignoreObservedResizeUntil, let usable = geometry?.usableFrame {
            for info in result.windows where info.id != order.activeID {
                guard let known = windowWidths[info.id], known > 0 else { continue }
                let observedWidth = min(max(info.frame.width, 80), usable.width)
                if abs(observedWidth - known) > 2.0 {
                    windowWidths[info.id] = observedWidth
                    resizeAdopted = true
                    if anchoredResizeX == nil {
                        anchoredResizeX = info.frame.minX
                        anchoredResizeIndex = visibleIDsInOrder.firstIndex(of: info.id)
                        anchoredResizeID = info.id
                    }
                }
            }
        }

        // Confirm disappearance over two consecutive scans. Core Graphics can
        // briefly omit a window and an app can briefly time out on AX; neither
        // should eject a real window from the carousel. Dormant windows are
        // on another Space and are preserved rather than removed.
        var removedIDs: [WindowID] = []
        for id in order.ids {
            if dormantIDs.contains(id)
                || outcome.dormantIDs.contains(id)
                || outcome.unknownIDs.contains(id) {
                missingScanCounts[id] = nil
            } else if scanByID[id] != nil {
                missingScanCounts[id] = nil
            } else if outcome.confirmedClosedIDs.contains(id) {
                // Confirmed gone from CG's all-window list: no two-scan wait.
                removedIDs.append(id)
            } else {
                let misses = (missingScanCounts[id] ?? 0) + 1
                missingScanCounts[id] = misses
                if misses >= 2 {
                    removedIDs.append(id)
                }
            }
        }

        let added = result.windows
            .filter { currentByID[$0.id] == nil }
            .sorted(by: Self.sortByInitialPosition)

        if !removedIDs.isEmpty {
            let previousActiveID = order.activeID
            let activeWasRemoved = previousActiveID.map { removedIDs.contains($0) } ?? false
            pruneClosedWindows(Set(removedIDs))
            structureChanged = true

            if order.ids.isEmpty {
                finishBecauseNoWindowsRemain()
                return
            }
            if activeWasRemoved {
                ensureVisibleActiveSelection()
                shouldFocus = true
            }
        }

        // New windows are inserted immediately to the right of the currently
        // focused window. Multiple simultaneous windows keep their left-to-right
        // discovery order. If macOS focused one of them, it becomes active.
        if !added.isEmpty {
            var anchor = order.activeID
            for info in added {
                let selectNew = result.focus.focusedWindowID == info.id
                order.insert(info.id, rightOf: anchor, selectNew: selectNew)
                anchor = info.id
                structureChanged = true
                // Windows opened during management mode also get a home frame
                // (their position before the strip moved them), so exiting
                // puts every managed window back where it belongs.
                if snapshot != nil,
                   snapshot?.savedWindows.contains(where: { $0.id == info.id }) == false {
                    snapshot?.savedWindows.append(
                        SavedWindowState(
                            id: info.id,
                            pid: info.pid,
                            axElement: info.axElement,
                            frame: info.frame,
                            bundleIdentifier: info.bundleIdentifier,
                            title: info.title
                        )
                    )
                }
            }
        }

        // A user click on another managed window changes focus natively. Use
        // the same switch path as keyboard/HUD switching.
        var pendingFocusSwitchID: WindowID?
        if let observed = observedFocusChange(result.focus.focusedWindowID),
           order.ids.contains(observed),
           !dormantIDs.contains(observed),
           order.activeID != observed {
            pendingFocusSwitchID = observed
            structureChanged = true
        }

        // Rebuild the model in carousel order with the freshest metadata.
        // Windows on their first unconfirmed miss keep their previous model so
        // drivers and HUD still agree with the order until the second miss.
        let rebuilt: [ManagedWindow] = order.ids.compactMap { id in
            if let info = scanByID[id] {
                return ManagedWindow(
                    id: info.id,
                    pid: info.pid,
                    appName: info.appName,
                    bundleIdentifier: info.bundleIdentifier,
                    title: info.title,
                    axElement: info.axElement,
                    frame: info.frame,
                    isFocused: info.isFocused
                )
            }
            return currentByID[id]
        }

        windows = rebuilt
        syncCloseMonitor()
        if !added.isEmpty, snapshot != nil {
            persistRecoverySnapshot()
        }

        // Window widths follow window identity: keep resized widths for
        // surviving windows, initialize new ones, and forget removed ones.
        let defaultWidth = max(0, (geometry?.usableFrame.width ?? 0) / 2)
        let validIDs = Set(order.ids)
        windowWidths = windowWidths.filter { validIDs.contains($0.key) }
        effectiveMinWidths = effectiveMinWidths.filter { validIDs.contains($0.key) }
        effectiveMaxWidths = effectiveMaxWidths.filter { validIDs.contains($0.key) }
        for info in added where windowWidths[info.id] == nil {
            windowWidths[info.id] = defaultWidth
        }

        if wasPaused, !structureChanged, !resizeAdopted {
            // Returning to the session Space: restore the preserved packed
            // layout (a window may have been restored to a different frame by
            // macOS after leaving full-screen).
            submitLayout(focus: false, guardResize: true)
        } else if structureChanged || resizeAdopted {
            if let pendingFocusSwitchID {
                let count = visibleWindows.count
                lastStatusMessage = "Managing \(count) window\(count == 1 ? "" : "s")"
                selectWindow(pendingFocusSwitchID, programmatic: false)
            } else if structureChanged {
                let count = visibleWindows.count
                lastStatusMessage = "Managing \(count) window\(count == 1 ? "" : "s")"
                submitLayout(
                    focus: shouldFocus,
                    guardResize: true
                )
            } else if resizeAdopted {
                // Fallback for an edge resize the fast probe missed: keep the
                // resized window anchored and glue neighbours instantly.
                submitLayout(
                    focus: false,
                    usesResizeAnimation: false,
                    guardResize: false,
                    anchoredActiveX: anchoredResizeX,
                    anchoredWindowIndex: anchoredResizeIndex,
                    handsOffWindowID: anchoredResizeID,
                    notify: false
                )
            }
        } else {
            // Metadata (titles, frames) may have changed even when order did not.
            onStateChanged?()
        }
    }

    // MARK: Space switch isolation

    private func pauseForOtherSpace() {
        guard !isSpacePaused else { return }
        isSpacePaused = true
        missingScanCounts.removeAll()
        pendingDormantCounts.removeAll()
        resizeCheckInFlight = false
        onStateChanged?()
    }

    /// Full-screen windows are left untouched when management exits from a
    /// full-screen Space; desktop windows still get their saved frames back.
    private func restorableSavedWindows(_ saved: [SavedWindowState]) -> [SavedWindowState] {
        let fullFrame = geometry?.fullFrame
        let filterFullScreen = isSpacePaused || !dormantIDs.isEmpty
        return saved.filter { item in
            // Silently exclude windows that were closed (AX element no longer
            // a window) so restore doesn't count them as failures.
            guard WindowGeometryProbe.isWindow(item.axElement) else { return false }
            guard filterFullScreen, let fullFrame,
                  let frame = WindowGeometryProbe.frame(of: item.axElement) else {
                return true
            }
            return !DisplayGeometry.coversFullScreen(frame, fullFrame: fullFrame)
        }
    }

    /// Advances the session revision (making scans/polls in flight stale) and
    /// builds the restore job. A new session may start while it runs, which is
    /// why the revision travels with the request.
    private func makeRestoreRequest(
        saved: [SavedWindowState],
        focus: RestoreFocus
    ) -> RestoreRequest {
        revision &+= 1
        return RestoreRequest(revision: revision, savedWindows: saved, focus: focus)
    }

    // MARK: Window close handling

    private func syncCloseMonitor() {
        closeMonitor.sync(windows.map {
            WindowCloseMonitor.Target(id: $0.id, pid: $0.pid, element: $0.axElement)
        })
    }

    @discardableResult
    private func pruneClosedWindows(_ ids: Set<WindowID>) -> Bool {
        let targets = ids.filter { id in
            order.ids.contains(id)
                || snapshot?.savedWindows.contains(where: { $0.id == id }) == true
        }
        guard !targets.isEmpty else { return false }
        for id in targets {
            order.remove(id)
            missingScanCounts.removeValue(forKey: id)
            pendingDormantCounts.removeValue(forKey: id)
            dormantIDs.remove(id)
            windowWidths.removeValue(forKey: id)
            effectiveMinWidths.removeValue(forKey: id)
            effectiveMaxWidths.removeValue(forKey: id)
        }
        if var saved = snapshot {
            saved.savedWindows.removeAll { targets.contains($0.id) }
            snapshot = saved
            persistRecoverySnapshot()
        }
        windows.removeAll { targets.contains($0.id) }
        return true
    }

    /// If the active window ended up dormant after a close, pick the first
    /// visible window so layout/focus always target something on-screen.
    private func ensureVisibleActiveSelection() {
        guard let active = order.activeID, dormantIDs.contains(active) else { return }
        if let first = visibleIDsInOrder.first {
            order.select(first)
        }
    }

    private func handleClosedWindows(_ ids: Set<WindowID>) {
        guard isActive else { return }
        let targets = ids.intersection(Set(order.ids))
        guard !targets.isEmpty else { return }
        let previousActiveID = order.activeID
        let activeWasRemoved = previousActiveID.map(targets.contains) ?? false
        pruneClosedWindows(targets)
        syncCloseMonitor()
        if order.ids.isEmpty {
            finishBecauseNoWindowsRemain()
            return
        }
        if activeWasRemoved {
            ensureVisibleActiveSelection()
        }
        if isSpacePaused {
            onStateChanged?()
            return
        }
        if visibleIDsInOrder.isEmpty, !dormantIDs.isEmpty {
            pauseForOtherSpace()
            return
        }
        submitLayout(
            focus: activeWasRemoved,
            guardResize: true
        )
    }

    private func handleApplicationTerminated(pid: pid_t) {
        guard isActive else { return }
        let ids = Set(windows.filter { $0.pid == pid }.map(\.id))
        if !ids.isEmpty {
            handleClosedWindows(ids)
        } else if var saved = snapshot,
                  saved.savedWindows.contains(where: { $0.pid == pid }) {
            // Sweep stale snapshot references for an already-absent app.
            saved.savedWindows.removeAll { $0.pid == pid }
            snapshot = saved
            persistRecoverySnapshot()
        }
    }

    // MARK: Layout submission

    private func syncWindowsWithOrder() {
        let byID = Self.index(windows)
        windows = order.ids.compactMap { byID[$0] }
    }

    private func submitLayout(
        focus: Bool,
        usesResizeAnimation: Bool = false,
        usesSwitchAnimation: Bool = false,
        guardResize: Bool = true,
        anchoredActiveX: CGFloat? = nil,
        anchoredWindowIndex: Int? = nil,
        handsOffWindowID: WindowID? = nil,
        notify: Bool = true
    ) {
        let resolved: AnimationCurve
        if usesResizeAnimation {
            resolved = resolvedResizeAnimation()
        } else if usesSwitchAnimation {
            resolved = resolvedSwitchAnimation()
        } else {
            resolved = .instant
        }
        if focus {
            let now = Date()
            if now >= programmaticFocusUntil {
                clearProgrammaticFocusTracking()
            }
            if let active = order.activeID, usesSwitchAnimation {
                programmaticFocusWindowIDs.insert(active)
            }
            // Fallback deadline in case macOS never reports the requested
            // window focused (for example a slow app activation).
            programmaticFocusUntil = now.addingTimeInterval(max(0.45, resolved.duration + 0.3))
        }
        if guardResize {
            // Ignore our own layout frames while they settle so they are never
            // mistaken for a mouse drag or edge resize.
            let margin: TimeInterval = resolved.isAnimated ? 0.35 : 0.20
            let until = Date().addingTimeInterval(resolved.duration + margin)
            ignoreObservedResizeUntil = max(ignoreObservedResizeUntil, until)
        }
        guard let request = makeLayoutRequest(
            focus: focus,
            animation: resolved,
            anchoredActiveX: anchoredActiveX,
            anchoredWindowIndex: anchoredWindowIndex,
            animatesWindowResize: usesResizeAnimation,
            handsOffWindowID: handsOffWindowID
        ) else {
            return
        }
        pendingLayoutRevision = request.revision
        if focus {
            pendingFocusLayoutRevision = request.revision
        }
        driver.submitLayout(request)
        if notify {
            onStateChanged?()
        }
    }

    // MARK: External focus (Cmd+Tab, app/window activation)

    private func handleExternalActivation() {
        guard isActive, !isEntering, !isSpacePaused else { return }
        let session = sessionID
        let activeID = order.activeID
        let candidates = visibleWindows.map { (id: $0.id, element: $0.axElement) }
        guard !candidates.isEmpty else { return }
        // Query the focused window off the main thread so a slow app cannot
        // block the UI/event handling; route through the same switch path.
        interactionQueue.async { [weak self] in
            let focused = WindowGeometryProbe.focusedWindow()
            let targetID = focused.flatMap { focusedElement in
                candidates.first { CFEqual($0.element, focusedElement) }?.id
            }
            DispatchQueue.main.async {
                self?.adoptExternalFocus(
                    targetID,
                    session: session,
                    previousActiveID: activeID
                )
            }
        }
    }

    private func adoptExternalFocus(
        _ targetID: WindowID?,
        session: UUID,
        previousActiveID: WindowID?
    ) {
        guard isActive, !isEntering, !isSpacePaused,
              sessionID == session,
              let rawTargetID = targetID,
              let targetID = observedFocusChange(rawTargetID),
              order.ids.contains(targetID),
              !dormantIDs.contains(targetID),
              order.activeID != targetID,
              order.activeID == previousActiveID else { return }
        // The OS already focused this window; still use the same switch layout
        // as keyboard/HUD switching, without a stale-focus guard.
        selectWindow(targetID, programmatic: false)
    }

    /// Resize animation requires the "Animate window resizing" preference and
    /// is skipped when macOS Reduce Motion is enabled.
    private func resolvedResizeAnimation() -> AnimationCurve {
        guard resizeAnimationsEnabled,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            return .instant
        }
        return .resize
    }

    /// Switch animation requires the "Animate window switching" preference and
    /// is skipped when macOS Reduce Motion is enabled.
    private func resolvedSwitchAnimation() -> AnimationCurve {
        guard switchAnimationsEnabled,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            return .instant
        }
        return .resize
    }

    /// Builds the latest layout request and advances the revision, which makes
    /// any scan that started earlier stale.
    private func makeLayoutRequest(
        focus: Bool,
        animation: AnimationCurve,
        anchoredActiveX: CGFloat?,
        anchoredWindowIndex: Int?,
        animatesWindowResize: Bool,
        handsOffWindowID: WindowID?
    ) -> DriverRequest? {
        let activeWindows = visibleWindows
        guard let geometry,
              let preferredActive = order.activeID,
              let active = activeWindows.first(where: { $0.id == preferredActive })
                ?? activeWindows.first else {
            return nil
        }

        revision &+= 1
        let activeIndex = activeWindows.firstIndex(where: { $0.id == active.id }) ?? 0
        let defaultWidth = max(0, geometry.usableFrame.width / 2)
        let widths = activeWindows.map { windowWidths[$0.id] ?? defaultWidth }

        let driverWindows = activeWindows.map {
            DriverWindow(
                id: $0.id,
                pid: $0.pid,
                axElement: $0.axElement,
                knownFrame: $0.frame,
                bundleIdentifier: $0.bundleIdentifier,
                title: $0.title
            )
        }
        let focusWindow = focus
            ? DriverWindow(
                id: active.id,
                pid: active.pid,
                axElement: active.axElement,
                knownFrame: active.frame,
                bundleIdentifier: active.bundleIdentifier,
                title: active.title
            )
            : nil

        let refreshRate = Double(sessionScreen?.maximumFramesPerSecond ?? 60)
        return DriverRequest(
            revision: revision,
            sessionID: sessionID,
            geometry: geometry,
            placements: [],
            windows: driverWindows,
            focus: focusWindow,
            animation: animation,
            displayRefreshRate: refreshRate,
            packedActiveIndex: activeIndex,
            windowWidths: widths,
            anchoredActiveX: anchoredActiveX,
            anchoredWindowIndex: anchoredWindowIndex,
            animatesWindowResize: animatesWindowResize,
            // With only two windows, always keep them flush.
            windowGap: activeWindows.count <= 2 ? 0 : windowGap,
            handsOffWindowID: handsOffWindowID
        )
    }

    // MARK: Driver callbacks

    private func layoutFinished(
        revision: UInt64,
        failures: [DriverFailure],
        sizes: [WindowID: CGSize],
        frames: [WindowID: CGRect]
    ) {
        if !AXIsProcessTrusted() && isActive {
            abortForPermissionLoss()
            return
        }
        if pendingLayoutRevision == revision {
            pendingLayoutRevision = nil
        }
        if pendingFocusLayoutRevision == revision {
            pendingFocusLayoutRevision = nil
            // The driver confirmed the requested window, so any remaining
            // entries in the stale-focus set are no longer needed.
            clearProgrammaticFocusTracking()
        }
        guard isActive, revision == self.revision else { return }
        // Reconcile model frames with the driver's post-write readback.
        for index in windows.indices {
            if let actual = frames[windows[index].id] {
                windows[index].frame = actual
            }
        }
        // Adopt the size the app actually accepted so the next resize step and
        // packed layout start from reality rather than from a clamped request.
        for (id, size) in sizes where windowWidths[id] != nil {
            let requested = windowWidths[id] ?? size.width
            if size.width > requested + 0.5 {
                effectiveMinWidths[id] = max(effectiveMinWidths[id] ?? 0, size.width)
            } else if size.width < requested - 0.5 {
                effectiveMaxWidths[id] = min(effectiveMaxWidths[id] ?? .greatestFiniteMagnitude, size.width)
            }
            windowWidths[id] = size.width
        }
        guard !failures.isEmpty else { return }
        let count = visibleWindows.count
        lastStatusMessage = "Managing \(count) window\(count == 1 ? "" : "s") — \(failures[0].message)"
        onStateChanged?()
    }

    private func restoreFinished(_ summary: RestoreSummary) {
        // A new session may already have started while the barrier restore ran.
        guard !isActive, summary.revision == revision else { return }
        restoreSubmissionPending = false
        recoveryWatchdog.disarm()
        if summary.failed == 0 {
            RecoveryStore.clear()
        }
        var message = "Restored \(summary.restored) of \(summary.restored + summary.failed + summary.skipped) window\(summary.restored + summary.failed + summary.skipped == 1 ? "" : "s")"
        if summary.skipped > 0 { message += ", \(summary.skipped) kept minimized" }
        if summary.failed > 0 { message += ", \(summary.failed) unavailable" }
        if !summary.focusRestored { message += "; previous focus unavailable" }
        lastStatusMessage = message
        onStateChanged?()
    }

    // MARK: Helpers

    private static func sortByInitialPosition(_ a: WindowInfo, _ b: WindowInfo) -> Bool {
        if abs(a.frame.minX - b.frame.minX) > 0.5 { return a.frame.minX < b.frame.minX }
        if abs(a.frame.minY - b.frame.minY) > 0.5 { return a.frame.minY < b.frame.minY }
        if a.id.pid != b.id.pid { return a.id.pid < b.id.pid }
        return a.id.cgWindowID < b.id.cgWindowID
    }
}
