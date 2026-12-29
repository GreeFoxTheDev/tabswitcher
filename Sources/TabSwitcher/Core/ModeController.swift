import AppKit
import ApplicationServices
import Foundation
import TabSwitcherCore
import TabSwitcherWindowKit

struct ManagedWindow {
    let id: WindowID
    let pid: pid_t
    var appName: String
    var title: String
    let axElement: AXUIElement
    var frame: CGRect
    var isFocused: Bool
}

struct HUDItem: Identifiable {
    let id: String
    let pid: pid_t
    let appName: String
    let title: String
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

    /// Called whenever mode state, window metadata, order or status changes.
    var onStateChanged: (() -> Void)?
    /// Called when Option+Z is pressed without Accessibility permission.
    var onPermissionRequired: (() -> Void)?

    var statusText: String {
        if isEntering { return "Scanning windows…" }
        if isActive {
            return "Managing \(windows.count) window\(windows.count == 1 ? "" : "s")"
        }
        return lastStatusMessage ?? "Ready"
    }

    /// Items in carousel order. Empty while not managing.
    var hudItems: [HUDItem] {
        guard isActive else { return [] }
        let byID = Dictionary(uniqueKeysWithValues: windows.map { ($0.id, $0) })
        return order.ids.compactMap { id in
            guard let window = byID[id] else { return nil }
            return HUDItem(
                id: id.description,
                pid: window.pid,
                appName: window.appName,
                title: window.title
            )
        }
    }

    // MARK: Private state

    private struct Snapshot {
        let savedWindows: [SavedWindowState]
        let focus: RestoreFocus
    }

    private var snapshot: Snapshot?
    private var sessionID = UUID()
    private var revision: UInt64 = 0

    private let scanner = WindowScanner()
    private let scannerQueue = DispatchQueue(label: "com.tabswitcher.window-scanner", qos: .userInitiated)
    private let driver = WindowDriver()

    private var scanTimer: Timer?
    private var scanInFlight = false
    private var activeScanToken: UUID?
    private var ignoreObservedFocusUntil = Date.distantPast
    /// Number of consecutive scans in which a window was not observed. A
    /// window is removed only after two misses so one transient AX timeout
    /// cannot reshuffle the strip.
    private var missingScanCounts: [WindowID: Int] = [:]

    init() {
        driver.onLayoutFinished = { [weak self] revision, failures in
            self?.layoutFinished(revision: revision, failures: failures)
        }
        driver.onRestoreFinished = { [weak self] summary in
            self?.restoreFinished(summary)
        }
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
        guard isActive, order.count > 0 else { return }
        let previous = order.activeID
        order.focusLeft()
        guard order.activeID != previous else { return }
        syncWindowsWithOrder()
        submitLayout(focus: true)
    }

    func focusRight() {
        guard isActive, order.count > 0 else { return }
        let previous = order.activeID
        order.focusRight()
        guard order.activeID != previous else { return }
        syncWindowsWithOrder()
        submitLayout(focus: true)
    }

    func moveLeft() {
        guard isActive, order.moveActiveLeft() else { return }
        syncWindowsWithOrder()
        submitLayout(focus: true)
    }

    func moveRight() {
        guard isActive, order.moveActiveRight() else { return }
        syncWindowsWithOrder()
        submitLayout(focus: true)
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
                title: $0.title,
                axElement: $0.axElement,
                frame: $0.frame,
                isFocused: $0.isFocused
            )
        }
        order = StripOrder(ids: ids, activeID: activeID)
        geometry = display.geometry
        sessionScreen = display.screen
        sessionID = UUID()
        missingScanCounts.removeAll()
        snapshot = Snapshot(
            savedWindows: result.windows.map {
                SavedWindowState(id: $0.id, pid: $0.pid, axElement: $0.axElement, frame: $0.frame)
            },
            focus: RestoreFocus(
                windowID: result.focus.focusedWindowID,
                focusedAX: result.focus.focusedAX,
                frontmostPID: result.focus.frontmostPID,
                frontmostBundleIdentifier: result.focus.frontmostBundleIdentifier
            )
        )
        isActive = true
        lastStatusMessage = "Managing \(windows.count) window\(windows.count == 1 ? "" : "s")"
        startScanTimer()
        submitLayout(focus: true)
    }

    // MARK: Leaving

    /// Option+Z while managing: keep the new arrangement and selected window.
    private func exitKeep() {
        guard isActive else { return }
        stopScanTimer()

        let request = makeLayoutRequest(focus: true)
        if let request {
            driver.submitLayout(request)
        }

        isActive = false
        snapshot = nil
        clearSessionState()
        lastStatusMessage = "Layout kept."
        onStateChanged?()
    }

    /// Escape: restore every saved window that still exists and the old focus.
    func cancel() {
        guard isActive else { return }
        stopScanTimer()

        let saved = snapshot?.savedWindows ?? []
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
        lastStatusMessage = "Restoring previous layout…"
        driver.submitRestore(request)
        onStateChanged?()
    }

    /// Called when all managed windows close or are minimized.
    private func finishBecauseNoWindowsRemain() {
        stopScanTimer()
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
        isActive = false
        isEntering = false
        snapshot = nil
        clearSessionState()
        lastStatusMessage = "Accessibility permission was revoked. Windows were left in place."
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
            // Let a previously requested Escape restore finish before exit.
            driver.flushSynchronously()
            return
        }

        stopScanTimer()
        let saved = snapshot?.savedWindows ?? []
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
        _ = driver.restoreImmediately(request)
    }

    private func clearSessionState() {
        activeScanToken = nil
        scanInFlight = false
        windows = []
        order = StripOrder()
        geometry = nil
        sessionScreen = nil
        ignoreObservedFocusUntil = .distantPast
        missingScanCounts.removeAll()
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
    }

    private func scheduleScan() {
        guard isActive, !scanInFlight, !isEntering, let geometry else { return }
        scanInFlight = true
        let token = UUID()
        activeScanToken = token
        let scanRevision = revision
        let fullFrame = geometry.fullFrame

        scannerQueue.async { [weak self] in
            guard let self else { return }
            let result = self.scanner.scan(primaryFullFrame: fullFrame)
            DispatchQueue.main.async {
                guard self.activeScanToken == token else { return }
                self.activeScanToken = nil
                self.scanInFlight = false
                guard self.isActive,
                      scanRevision == self.revision,
                      self.geometry?.fullFrame == fullFrame else {
                    return
                }
                self.processScan(result)
            }
        }
    }

    private func processScan(_ result: ScanResult) {
        guard isActive else { return }
        guard AXIsProcessTrusted() else {
            abortForPermissionLoss()
            return
        }

        let scanByID = Dictionary(uniqueKeysWithValues: result.windows.map { ($0.id, $0) })
        let currentByID = Dictionary(uniqueKeysWithValues: windows.map { ($0.id, $0) })

        // Confirm disappearance over two consecutive scans. Core Graphics can
        // briefly omit a window and an app can briefly time out on AX; neither
        // should eject a real window from the carousel.
        var removedIDs: [WindowID] = []
        for id in order.ids {
            if scanByID[id] != nil {
                missingScanCounts[id] = nil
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

        var structureChanged = false
        var shouldFocus = false

        if !removedIDs.isEmpty {
            let previousActiveID = order.activeID
            let activeWasRemoved = previousActiveID.map { removedIDs.contains($0) } ?? false
            for id in removedIDs {
                order.remove(id)
                missingScanCounts[id] = nil
            }
            structureChanged = true

            if order.ids.isEmpty {
                finishBecauseNoWindowsRemain()
                return
            }
            if activeWasRemoved {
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
            }
        }

        // A user click on another managed window changes focus natively. Adopt
        // it after a short guard period following our own focus commands.
        if Date() >= ignoreObservedFocusUntil,
           let observed = result.focus.focusedWindowID,
           order.ids.contains(observed),
           order.activeID != observed {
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
                    title: info.title,
                    axElement: info.axElement,
                    frame: info.frame,
                    isFocused: info.isFocused
                )
            }
            return currentByID[id]
        }

        windows = rebuilt

        if structureChanged {
            lastStatusMessage = "Managing \(windows.count) window\(windows.count == 1 ? "" : "s")"
            submitLayout(focus: shouldFocus)
        } else {
            // Metadata (titles, frames) may have changed even when order did not.
            onStateChanged?()
        }
    }

    // MARK: Layout submission

    private func syncWindowsWithOrder() {
        let byID = Dictionary(uniqueKeysWithValues: windows.map { ($0.id, $0) })
        windows = order.ids.compactMap { byID[$0] }
    }

    private func submitLayout(focus: Bool) {
        guard let request = makeLayoutRequest(focus: focus) else { return }
        driver.submitLayout(request)
        onStateChanged?()
    }

    /// Builds the latest layout request and advances the revision, which makes
    /// any scan that started earlier stale.
    private func makeLayoutRequest(focus: Bool) -> DriverRequest? {
        guard let geometry, let activeID = order.activeID,
              let active = windows.first(where: { $0.id == activeID }) else {
            return nil
        }

        revision &+= 1
        let layout = StripLayoutEngine.makeLayout(
            display: geometry,
            count: windows.count,
            activeIndex: order.activeIndex ?? 0
        )

        let driverWindows = windows.map {
            DriverWindow(id: $0.id, pid: $0.pid, axElement: $0.axElement, knownFrame: $0.frame)
        }
        let focusWindow = focus
            ? DriverWindow(
                id: active.id,
                pid: active.pid,
                axElement: active.axElement,
                knownFrame: active.frame
            )
            : nil

        if focus {
            // Ignore the focus reported by scans that were already in flight or
            // catch the previous window while macOS is switching apps.
            ignoreObservedFocusUntil = Date().addingTimeInterval(1.0)
        }

        return DriverRequest(
            revision: revision,
            sessionID: sessionID,
            geometry: geometry,
            placements: layout.placements,
            windows: driverWindows,
            focus: focusWindow
        )
    }

    // MARK: Driver callbacks

    private func layoutFinished(revision: UInt64, failures: [DriverFailure]) {
        if !AXIsProcessTrusted() && isActive {
            abortForPermissionLoss()
            return
        }
        guard isActive, revision == self.revision, !failures.isEmpty else { return }
        lastStatusMessage = "Managing \(windows.count) window\(windows.count == 1 ? "" : "s") — \(failures[0].message)"
        onStateChanged?()
    }

    private func restoreFinished(_ summary: RestoreSummary) {
        // A new session may already have started while the barrier restore ran.
        guard !isActive, summary.revision == revision else { return }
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
