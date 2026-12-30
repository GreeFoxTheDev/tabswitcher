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

    /// Set by the app from the "Animate transitions" preference. When false
    /// (or when Reduce Motion is enabled) all layouts are instant.
    var animationsEnabled = true
    /// Set by the app from the "Animate resizing" preference. When false (or
    /// when Reduce Motion is enabled) size changes snap immediately.
    var resizeAnimationsEnabled = true
    /// Duration of the post-commit snapshot overlay cross-fade (100...300 ms).
    var animationCrossfadeDuration: TimeInterval = 0.12
    /// Multiplier for animation duration (0.5x...2.0x). Default 1.0.
    var slideSpeed: Double = 1.0
    /// Gap in pixels between neighbouring windows (0...120). Default 12.
    var windowGap: CGFloat = 12 {
        didSet {
            guard oldValue != windowGap,
                  isActive, !isSpacePaused, !overlayTransitionActive else { return }
            submitLayout(focus: false, animation: .update, guardResize: true)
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
        let byID = Dictionary(uniqueKeysWithValues: windows.map { ($0.id, $0) })
        return visibleIDsInOrder.compactMap { byID[$0] }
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
        let byID = Dictionary(uniqueKeysWithValues: windows.map { ($0.id, $0) })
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
    private let snapshotCache = WindowSnapshotCache()
    private let slideOverlay = SlideOverlayController()
    private var restoreSubmissionPending = false
    private var overlayTransitionActive = false
    private var overlayRequest: DriverRequest?
    private var overlayCommitRevision: UInt64?
    private var overlayGeneration: Int = 0

    private var scanTimer: Timer?
    private var scanInFlight = false
    private var activeScanToken: UUID?
    private var resizeMonitorTimer: Timer?
    private var resizeCheckInFlight = false
    /// Ignore observed frame changes (our own animated layouts/normalization)
    /// until this time. Mouse drags and edge resizes are adopted only after
    /// it passes.
    private var ignoreObservedResizeUntil = Date.distantPast
    private var ignoreObservedFocusUntil = Date.distantPast
    /// Number of consecutive scans in which a window was not observed. A
    /// window is removed only after two misses so one transient AX timeout
    /// cannot reshuffle the strip.
    private var missingScanCounts: [WindowID: Int] = [:]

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
        // Cmd+Tab / app activation changes should start the same smooth
        // overlay slide immediately instead of waiting for the 300 ms scan.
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
        // Capture the outgoing window's thumbnail as focus leaves it.
        prefetchSnapshots(for: visibleWindows)
        order.select(target)
        syncWindowsWithOrder()
        submitLayout(focus: true, animation: .focus)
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
        submitLayout(focus: true, animation: .reorder)
    }

    /// Focuses a specific managed window, used by clicking a HUD tab.
    func focusWindow(_ id: WindowID) {
        guard isActive, !isSpacePaused,
              order.ids.contains(id), !dormantIDs.contains(id),
              order.activeID != id else { return }
        prefetchSnapshots(for: visibleWindows)
        order.select(id)
        syncWindowsWithOrder()
        submitLayout(focus: true, animation: .focus)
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
            animation: .resize,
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
            uniqueKeysWithValues: ids.map { ($0, display.geometry.usableFrame.width / 2) }
        )
        geometry = display.geometry
        sessionScreen = display.screen
        sessionID = UUID()
        isSpacePaused = false
        missingScanCounts.removeAll()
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
        prefetchSnapshots(for: visibleWindows)
        submitLayout(focus: true, animation: .entry, guardResize: true)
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
        revision &+= 1
        let request = RestoreRequest(revision: revision, savedWindows: saved, focus: focus)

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

        revision &+= 1
        let request = RestoreRequest(revision: revision, savedWindows: saved, focus: focus)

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
        revision &+= 1
        let request = RestoreRequest(revision: revision, savedWindows: saved, focus: focus)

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
        if overlayTransitionActive {
            applyOverlayFramesToModel()
            cancelOverlayForInstantLayout()
        }
        let maxWidth = display.geometry.usableFrame.width
        for id in windowWidths.keys {
            windowWidths[id] = min(windowWidths[id] ?? maxWidth, maxWidth)
        }
        guard !isSpacePaused else { return }
        submitLayout(focus: false, animation: .instant, guardResize: true)
    }

    func noteRecoveryStatus(_ message: String) {
        guard !isActive else { return }
        lastStatusMessage = message
        onStateChanged?()
    }

    private func clearSessionState() {
        activeScanToken = nil
        scanInFlight = false
        overlayGeneration &+= 1
        overlayTransitionActive = false
        overlayRequest = nil
        overlayCommitRevision = nil
        slideOverlay.hide()
        snapshotCache.clear()
        windows = []
        order = StripOrder()
        geometry = nil
        sessionScreen = nil
        isSpacePaused = false
        ignoreObservedFocusUntil = .distantPast
        missingScanCounts.removeAll()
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
              !overlayTransitionActive,
              !resizeCheckInFlight,
              Date() >= ignoreObservedResizeUntil,
              geometry != nil else { return }
        let activeID = order.activeID
        let cursor = cursorInAXCoordinates()
        let edgeHotZone: CGFloat = 10

        // The active window is always probed (body drag / edge resize).
        // Non-active windows are probed only when the cursor is on their
        // vertical edge, keeping the fast path cheap while still making
        // partially visible/edge windows resizable with the mouse.
        var candidates: [(id: WindowID, element: AXUIElement)] = []
        candidates.reserveCapacity(2)
        for window in visibleWindows {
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
        let focusCandidates = visibleWindows.map { (id: $0.id, element: $0.axElement) }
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
                    session: session
                )
            }
        }
    }

    private func processObservedInteraction(
        _ observed: [(id: WindowID, frame: CGRect?)],
        focusedID: WindowID?,
        session: UUID
    ) {
        resizeCheckInFlight = false
        guard isActive, !isSpacePaused, !overlayTransitionActive,
              self.sessionID == session,
              Date() >= ignoreObservedResizeUntil,
              let geometry else { return }
        // Fast same-app/window click detection: switch as soon as the focus
        // poll sees a different managed window, without waiting for the 300 ms
        // full scan (which caused a visible active-state flash).
        if Date() >= ignoreObservedFocusUntil,
           let focusedID,
           order.ids.contains(focusedID),
           !dormantIDs.contains(focusedID),
           order.activeID != focusedID {
            prefetchSnapshots(for: visibleWindows)
            order.select(focusedID)
            syncWindowsWithOrder()
            submitLayout(focus: false, animation: .focus, guardResize: true)
            return
        }
        let usable = geometry.usableFrame
        let full = geometry.fullFrame
        if observed.contains(where: { item in
            guard let frame = item.frame else { return false }
            return Self.coversFullScreen(frame, fullFrame: full)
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
        // slide animation runs here: any delay would visibly open a gap while
        // the user is still dragging.
        submitLayout(
            focus: false,
            animation: .instant,
            usesResizeAnimation: false,
            guardResize: false,
            anchoredActiveX: adoption.frame.minX,
            anchoredWindowIndex: adoption.index,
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
              !overlayTransitionActive, let geometry else { return }
        scanInFlight = true
        let token = UUID()
        activeScanToken = token
        let scanRevision = revision
        let fullFrame = geometry.fullFrame
        let managedSnapshot = windows.map { (id: $0.id, element: $0.axElement) }

        scannerQueue.async { [weak self] in
            guard let self else { return }
            let result = self.scanner.scan(primaryFullFrame: fullFrame)
            let visibleIDs = Set(result.windows.map(\.id))
            var dormant = Set<WindowID>()
            var confirmedClosed = Set<WindowID>()
            for item in managedSnapshot where !visibleIDs.contains(item.id) {
                // Missing from CG's all-window list: definitely closed.
                guard result.existingWindowIDs.contains(item.id) else {
                    confirmedClosed.insert(item.id)
                    continue
                }
                // Still exists elsewhere and is not minimized: it is on
                // another Space / full-screen Space, not gone.
                if !WindowGeometryProbe.isMinimized(item.element) {
                    dormant.insert(item.id)
                }
            }
            let outcome = ScanOutcome(
                result: result,
                dormantIDs: dormant,
                confirmedClosedIDs: confirmedClosed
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

        let scanByID = Dictionary(uniqueKeysWithValues: result.windows.map { ($0.id, $0) })
        let currentByID = Dictionary(uniqueKeysWithValues: windows.map { ($0.id, $0) })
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
        }

        var structureChanged = false
        var shouldFocus = false
        let newDormant = Set(order.ids.filter { outcome.dormantIDs.contains($0) })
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
                    }
                }
            }
        }

        // Confirm disappearance over two consecutive scans. Core Graphics can
        // briefly omit a window and an app can briefly time out on AX; neither
        // should eject a real window from the carousel. Dormant windows are
        // on another Space and are preserved rather than removed.
        var removedIDs: [WindowID] = []
        var closingSnapshots: [WindowID: CGImage] = [:]
        var closingFrames: [WindowID: CGRect] = [:]
        for id in order.ids {
            if dormantIDs.contains(id) {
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
            for id in removedIDs {
                if let image = snapshotCache.snapshot(for: id) {
                    closingSnapshots[id] = image
                }
                if let window = windows.first(where: { $0.id == id }) {
                    closingFrames[id] = window.frame
                }
            }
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

        // A user click on another managed window changes focus natively. Adopt
        // it after a short guard period following our own focus commands.
        if Date() >= ignoreObservedFocusUntil,
           let observed = result.focus.focusedWindowID,
           order.ids.contains(observed),
           !dormantIDs.contains(observed),
           order.activeID != observed {
            // Capture the outgoing window right as focus moves away.
            prefetchSnapshots(for: visibleWindows)
            order.select(observed)
            structureChanged = true
            // The user already focused this window; do not fight the OS.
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
            submitLayout(focus: false, animation: .update, guardResize: true)
        } else if structureChanged || resizeAdopted {
            if structureChanged {
                let count = visibleWindows.count
                lastStatusMessage = "Managing \(count) window\(count == 1 ? "" : "s")"
                submitLayout(
                    focus: shouldFocus,
                    animation: .update,
                    guardResize: true,
                    closingSnapshots: closingSnapshots,
                    closingFrames: closingFrames
                )
            } else if resizeAdopted {
                // Fallback for an edge resize the fast probe missed: keep the
                // resized window anchored and glue neighbours instantly.
                submitLayout(
                    focus: false,
                    animation: .instant,
                    usesResizeAnimation: false,
                    guardResize: false,
                    anchoredActiveX: anchoredResizeX,
                    anchoredWindowIndex: anchoredResizeIndex,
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
        resizeCheckInFlight = false
        onStateChanged?()
    }

    private static func coversFullScreen(_ frame: CGRect, fullFrame: CGRect) -> Bool {
        let tolerance: CGFloat = 4
        return frame.minX <= fullFrame.minX + tolerance &&
            frame.minY <= fullFrame.minY + tolerance &&
            frame.maxX >= fullFrame.maxX - tolerance &&
            frame.maxY >= fullFrame.maxY - tolerance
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
            return !Self.coversFullScreen(frame, fullFrame: fullFrame)
        }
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
            dormantIDs.remove(id)
            windowWidths.removeValue(forKey: id)
            effectiveMinWidths.removeValue(forKey: id)
            effectiveMaxWidths.removeValue(forKey: id)
            snapshotCache.remove(id)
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
        let wasOverlay = overlayTransitionActive
        var closingSnapshots: [WindowID: CGImage] = [:]
        var closingFrames: [WindowID: CGRect] = [:]
        for id in targets {
            if let image = snapshotCache.snapshot(for: id) {
                closingSnapshots[id] = image
            }
            if let window = windows.first(where: { $0.id == id }) {
                closingFrames[id] = window.frame
            }
        }
        if wasOverlay {
            // Closed window during an active slide: cancel immediately and
            // reflow the survivors without waiting for commit.
            applyOverlayFramesToModel()
            cancelOverlayForInstantLayout()
        }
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
            animation: wasOverlay ? .instant : .update,
            guardResize: true,
            closingSnapshots: wasOverlay ? [:] : closingSnapshots,
            closingFrames: wasOverlay ? [:] : closingFrames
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
        let byID = Dictionary(uniqueKeysWithValues: windows.map { ($0.id, $0) })
        windows = order.ids.compactMap { byID[$0] }
    }

    private func submitLayout(
        focus: Bool,
        animation: AnimationCurve,
        usesResizeAnimation: Bool = false,
        guardResize: Bool = true,
        anchoredActiveX: CGFloat? = nil,
        anchoredWindowIndex: Int? = nil,
        closingSnapshots: [WindowID: CGImage] = [:],
        closingFrames: [WindowID: CGRect] = [:],
        notify: Bool = true
    ) {
        let resolved = usesResizeAnimation
            ? resolvedResizeAnimation(animation)
            : resolvedAnimation(animation)
        if guardResize {
            // Ignore our own animated/instant layout frames while they settle
            // so they are never mistaken for a mouse drag or edge resize.
            let margin: TimeInterval = resolved.isAnimated ? 0.35 : 0.20
            let until = Date().addingTimeInterval(resolved.duration + margin)
            ignoreObservedResizeUntil = max(ignoreObservedResizeUntil, until)
        }
        let wantsOverlay = resolved.isAnimated
            && !usesResizeAnimation
            && anchoredActiveX == nil
        // When sliding transitions are off, focus changes still cross-fade:
        // keep a static snapshot of the current layout, commit the real
        // windows instantly behind it, then fade the overlay out.
        let crossfadeOnly = animation == .focus
            && !resolved.isAnimated
            && !usesResizeAnimation
            && anchoredActiveX == nil
            && !animationsEnabled
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if overlayTransitionActive, !wantsOverlay, !crossfadeOnly {
            // A live resize/drag superseded an overlay slide: reconcile the
            // model with what is visually on screen, then hide the overlay.
            applyOverlayFramesToModel()
            cancelOverlayForInstantLayout()
        }
        guard let request = makeLayoutRequest(
            focus: focus,
            animation: resolved,
            anchoredActiveX: anchoredActiveX,
            anchoredWindowIndex: anchoredWindowIndex,
            animatesWindowResize: usesResizeAnimation
        ) else {
            return
        }
        if wantsOverlay {
            if presentOverlay(
                request: request,
                animation: resolved,
                closingSnapshots: closingSnapshots,
                closingFrames: closingFrames
            ) {
                if notify {
                    onStateChanged?()
                }
                return
            }
            // No GPU overlay available/ready: sideways transitions are
            // animation-less. There is deliberately no live-AX slide fallback.
            if overlayTransitionActive {
                applyOverlayFramesToModel()
                cancelOverlayForInstantLayout()
            }
            driver.submitLayout(request.withAnimation(.instant, animatesWindowResize: false))
        } else if crossfadeOnly, presentCrossfadeOverlay(request: request) {
            if notify {
                onStateChanged?()
            }
            return
        } else {
            if overlayTransitionActive {
                applyOverlayFramesToModel()
                cancelOverlayForInstantLayout()
            }
            driver.submitLayout(request)
        }
        if notify {
            onStateChanged?()
        }
    }

    // MARK: External focus (Cmd+Tab, app/window activation)

    private func handleExternalActivation() {
        guard isActive, !isEntering, !isSpacePaused, !overlayTransitionActive else { return }
        // Ignore activation notifications caused by our own focus calls. With
        // animations off there is no overlay guard, so a late notification for
        // an intermediate target (after another Opt+H/L press) would otherwise
        // select that old window and bounce the strip back and forth.
        guard Date() >= ignoreObservedFocusUntil else { return }
        // Refresh thumbnails at focus-loss time so the outgoing window's last
        // content is available for closing/exit animations.
        prefetchSnapshots(for: visibleWindows)
        let session = sessionID
        let activeID = order.activeID
        let candidates = visibleWindows.map { (id: $0.id, element: $0.axElement) }
        guard !candidates.isEmpty else { return }
        // Probe synchronously in this notification turn so the overlay covers
        // the real window before macOS can paint a one-frame active flash.
        let focused = WindowGeometryProbe.focusedWindow()
        let targetID = focused.flatMap { focusedElement in
            candidates.first { CFEqual($0.element, focusedElement) }?.id
        }
        adoptExternalFocus(
            targetID,
            session: session,
            previousActiveID: activeID
        )
    }

    private func adoptExternalFocus(
        _ targetID: WindowID?,
        session: UUID,
        previousActiveID: WindowID?
    ) {
        guard isActive, !isEntering, !isSpacePaused, !overlayTransitionActive,
              Date() >= ignoreObservedFocusUntil,
              sessionID == session,
              let targetID,
              order.ids.contains(targetID),
              !dormantIDs.contains(targetID),
              order.activeID != targetID,
              order.activeID == previousActiveID else { return }
        prefetchSnapshots(for: visibleWindows)
        order.select(targetID)
        syncWindowsWithOrder()
        // The OS already focused this window; slide/layout to center it but do
        // not steal/refocus at settle (focus: false).
        submitLayout(focus: false, animation: .focus, guardResize: true)
    }

    // MARK: Compositor overlay sliding

    private func prefetchSnapshots(for windows: [ManagedWindow]) {
        // Thumbnails are used by the compositor overlay, including the focus
        // crossfade which stays enabled when sliding transitions are off.
        // Skip ScreenCaptureKit captures only when Reduce Motion forces every
        // transition to be instant.
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let geometry, let screen = sessionScreen, !windows.isEmpty else { return }
        let snapshotWindows = windows.map {
            SnapshotWindow(id: $0.id, frame: $0.frame)
        }
        snapshotCache.prefetch(windows: snapshotWindows, geometry: geometry, screen: screen)
    }

    private func overlayTargetFrames(for request: DriverRequest) -> [WindowID: CGRect]? {
        guard let activeIndex = request.packedActiveIndex,
              let widths = request.windowWidths,
              !request.windows.isEmpty,
              widths.count == request.windows.count else { return nil }
        let layout = StripLayoutEngine.makePackedLayout(
            display: request.geometry,
            widths: widths.map { max(0, $0) },
            activeIndex: activeIndex,
            anchoredActiveX: request.anchoredActiveX,
            anchoredWindowIndex: request.anchoredWindowIndex,
            gap: request.windowGap
        )
        let height = max(0, request.geometry.usableFrame.height)
        var frames: [WindowID: CGRect] = [:]
        frames.reserveCapacity(request.windows.count)
        for (index, window) in request.windows.enumerated() {
            let width = max(0, widths[index])
            let size = CGSize(width: width, height: height)
            let frame = StripLayoutEngine.targetFrame(
                for: layout.placements[index],
                actualSize: size,
                display: request.geometry,
                slotWidth: size.width
            )
            frames[window.id] = frame
        }
        return frames
    }

    /// Crossfade-only focus transition: show the current layout as a static
    /// snapshot overlay, commit the target layout/focus instantly behind it,
    /// and let `layoutFinished` fade the overlay out over the configured
    /// crossfade duration. Returns false when the overlay is unavailable.
    private func presentCrossfadeOverlay(request: DriverRequest) -> Bool {
        guard let geometry,
              let screen = sessionScreen else {
            return false
        }
        let ids = request.windows.map(\.id)
        guard snapshotCache.hasSnapshots(for: ids),
              let backdrop = snapshotCache.backdrop else { return false }
        if slideOverlay.isPresented {
            let existing = Set(slideOverlay.presentedWindowIDs)
            guard existing == Set(ids) else { return false }
        }
        var snapshots: [WindowID: CGImage] = [:]
        snapshots.reserveCapacity(ids.count)
        for id in ids {
            guard let image = snapshotCache.snapshot(for: id) else { return false }
            snapshots[id] = image
        }
        let byID = Dictionary(uniqueKeysWithValues: windows.map { ($0.id, $0) })
        var startFrames: [WindowID: CGRect] = [:]
        startFrames.reserveCapacity(ids.count)
        for window in request.windows {
            startFrames[window.id] = byID[window.id]?.frame ?? window.knownFrame
        }

        if !slideOverlay.isPresented {
            slideOverlay.show(
                snapshots: snapshots,
                backdrop: backdrop,
                screen: screen,
                geometry: geometry
            )
        }
        slideOverlay.hold(frames: startFrames)

        overlayGeneration &+= 1
        overlayTransitionActive = true
        overlayRequest = request
        overlayCommitRevision = nil
        let margin: TimeInterval = 0.35
        let total = max(animationCrossfadeDuration, 0.1) + margin
        ignoreObservedResizeUntil = max(
            ignoreObservedResizeUntil,
            Date().addingTimeInterval(total)
        )
        driver.submitLayout(request.withAnimation(.instant, animatesWindowResize: false))
        return true
    }

    /// Presents a GPU-composited snapshot slide when Screen Recording is
    /// available and every window has a cached snapshot. Returns false when
    /// the caller should submit an animation-less instant layout.
    private func presentOverlay(
        request: DriverRequest,
        animation: AnimationCurve,
        closingSnapshots: [WindowID: CGImage] = [:],
        closingFrames: [WindowID: CGRect] = [:]
    ) -> Bool {
        guard animation.isAnimated,
              let geometry,
              let screen = sessionScreen,
              let targets = overlayTargetFrames(for: request) else {
            return false
        }
        let ids = request.windows.map(\.id)
        guard snapshotCache.hasSnapshots(for: ids),
              let backdrop = snapshotCache.backdrop else { return false }
        if slideOverlay.isPresented {
            let existing = Set(slideOverlay.presentedWindowIDs)
            guard closingSnapshots.isEmpty, existing == Set(ids) else { return false }
        }
        var snapshots: [WindowID: CGImage] = [:]
        snapshots.reserveCapacity(ids.count + closingSnapshots.count)
        for id in ids {
            guard let image = snapshotCache.snapshot(for: id) else { return false }
            snapshots[id] = image
        }
        for (id, image) in closingSnapshots where snapshots[id] == nil {
            snapshots[id] = image
        }

        let byID = Dictionary(uniqueKeysWithValues: windows.map { ($0.id, $0) })
        let overlayFrames = slideOverlay.frames
        var startFrames: [WindowID: CGRect] = [:]
        startFrames.reserveCapacity(ids.count + closingFrames.count)
        for window in request.windows {
            if let current = overlayFrames[window.id] {
                startFrames[window.id] = current
            } else if let modelFrame = byID[window.id]?.frame {
                startFrames[window.id] = modelFrame
            } else {
                startFrames[window.id] = window.knownFrame
            }
        }
        for (id, frame) in closingFrames where snapshots[id] != nil {
            startFrames[id] = frame
        }

        if !slideOverlay.isPresented {
            slideOverlay.show(
                snapshots: snapshots,
                backdrop: backdrop,
                screen: screen,
                geometry: geometry
            )
        } else {
            slideOverlay.cancelAnimation()
        }

        overlayGeneration &+= 1
        let generation = overlayGeneration
        overlayTransitionActive = true
        overlayRequest = request
        overlayCommitRevision = nil
        let margin: TimeInterval = 0.35
        ignoreObservedResizeUntil = max(
            ignoreObservedResizeUntil,
            Date().addingTimeInterval(animation.duration + margin)
        )
        slideOverlay.animate(
            from: startFrames,
            to: targets,
            animation: animation
        ) { [weak self] in
            self?.overlayAnimationFinished(generation: generation)
        }
        return true
    }

    private func overlayAnimationFinished(generation: Int) {
        guard isActive, overlayTransitionActive,
              generation == overlayGeneration,
              let request = overlayRequest else { return }
        // Real windows stay untouched until the slide settles; then commit the
        // exact target rects/focus once over AX behind the still-visible
        // overlay, and hide it after the driver confirms the readback.
        overlayCommitRevision = request.revision
        driver.submitLayout(request.withAnimation(.instant, animatesWindowResize: false))
    }

    private func applyOverlayFramesToModel() {
        let frames = slideOverlay.frames
        guard !frames.isEmpty else { return }
        for index in windows.indices {
            if let frame = frames[windows[index].id] {
                windows[index].frame = frame
            }
        }
    }

    private func cancelOverlayForInstantLayout() {
        guard overlayTransitionActive || slideOverlay.isPresented else { return }
        overlayGeneration &+= 1
        overlayTransitionActive = false
        overlayRequest = nil
        overlayCommitRevision = nil
        slideOverlay.hide()
    }

    /// Returns the requested curve unless animations are disabled or the user
    /// asked macOS to reduce motion, in which case sliding transitions are
    /// instant. Focus switching still cross-fades in that case (see
    /// `presentCrossfadeOverlay`).
    private func resolvedAnimation(_ preset: AnimationCurve) -> AnimationCurve {
        guard animationsEnabled else { return .instant }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { return .instant }
        return preset.scaled(speed: slideSpeed)
    }

    /// Resize animation also requires the "Animate window resizing" preference
    /// and the GPU overlay capability (Screen Recording). Without the overlay
    /// permission, resizing snaps animation-less as well.
    private func resolvedResizeAnimation(_ preset: AnimationCurve) -> AnimationCurve {
        guard snapshotCache.isAuthorized,
              animationsEnabled, resizeAnimationsEnabled else { return .instant }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { return .instant }
        return preset.scaled(speed: slideSpeed)
    }

    /// Builds the latest layout request and advances the revision, which makes
    /// any scan that started earlier stale.
    private func makeLayoutRequest(
        focus: Bool,
        animation: AnimationCurve,
        anchoredActiveX: CGFloat?,
        anchoredWindowIndex: Int?,
        animatesWindowResize: Bool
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

        if focus {
            // Ignore the focus reported by scans/polls that were already in
            // flight or catch the previous window while macOS is switching
            // apps. Scale the guard with the actual transition duration so a
            // user click right after a slow slide is not delayed.
            ignoreObservedFocusUntil = Date().addingTimeInterval(
                max(0.45, animation.duration + 0.3)
            )
        }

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
            windowGap: activeWindows.count <= 2 ? 0 : windowGap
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
        let isOverlayCommit = overlayTransitionActive
            && overlayCommitRevision == revision
        if isOverlayCommit {
            overlayCommitRevision = nil
            overlayTransitionActive = false
            overlayRequest = nil
            // Cross-fade to the real committed windows so active-app contrast
            // and window shadows transition smoothly instead of popping.
            slideOverlay.fadeOutAndHide(duration: animationCrossfadeDuration)
        }
        guard isActive, revision == self.revision else { return }
        // Reconcile model frames with the driver's post-write readback.
        for index in windows.indices {
            if let actual = frames[windows[index].id] {
                windows[index].frame = actual
            }
        }
        let snapshotIDs = visibleWindows.map(\.id)
        if isOverlayCommit
            || !snapshotCache.hasSnapshots(for: snapshotIDs)
            || snapshotCache.backdrop == nil {
            prefetchSnapshots(for: visibleWindows)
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
