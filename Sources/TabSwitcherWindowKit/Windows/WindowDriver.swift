import AppKit
import ApplicationServices
import CoreGraphics
import TabSwitcherCore

/// Everything the driver needs to move/focus one managed window.
public struct DriverWindow {
    public let id: WindowID
    public let pid: pid_t
    public let axElement: AXUIElement
    public let knownFrame: CGRect

    public init(id: WindowID, pid: pid_t, axElement: AXUIElement, knownFrame: CGRect) {
        self.id = id
        self.pid = pid
        self.axElement = axElement
        self.knownFrame = knownFrame
    }
}

public struct DriverRequest {
    public let revision: UInt64
    public let sessionID: UUID
    public let geometry: DisplayGeometry
    public let placements: [WindowPlacement]
    public let windows: [DriverWindow]
    public let focus: DriverWindow?

    public init(
        revision: UInt64,
        sessionID: UUID,
        geometry: DisplayGeometry,
        placements: [WindowPlacement],
        windows: [DriverWindow],
        focus: DriverWindow?
    ) {
        self.revision = revision
        self.sessionID = sessionID
        self.geometry = geometry
        self.placements = placements
        self.windows = windows
        self.focus = focus
    }
}

public struct SavedWindowState {
    public let id: WindowID
    public let pid: pid_t
    public let axElement: AXUIElement
    public let frame: CGRect

    public init(id: WindowID, pid: pid_t, axElement: AXUIElement, frame: CGRect) {
        self.id = id
        self.pid = pid
        self.axElement = axElement
        self.frame = frame
    }
}

public struct RestoreFocus {
    public let windowID: WindowID?
    public let focusedAX: AXUIElement?
    public let frontmostPID: pid_t?
    public let frontmostBundleIdentifier: String?

    public init(
        windowID: WindowID?,
        focusedAX: AXUIElement?,
        frontmostPID: pid_t?,
        frontmostBundleIdentifier: String?
    ) {
        self.windowID = windowID
        self.focusedAX = focusedAX
        self.frontmostPID = frontmostPID
        self.frontmostBundleIdentifier = frontmostBundleIdentifier
    }
}

public struct RestoreRequest {
    public let revision: UInt64
    public let savedWindows: [SavedWindowState]
    public let focus: RestoreFocus

    public init(revision: UInt64, savedWindows: [SavedWindowState], focus: RestoreFocus) {
        self.revision = revision
        self.savedWindows = savedWindows
        self.focus = focus
    }
}

public struct DriverFailure {
    public let windowID: WindowID?
    public let message: String

    public init(windowID: WindowID?, message: String) {
        self.windowID = windowID
        self.message = message
    }
}

public struct RestoreSummary {
    public let revision: UInt64
    public let restored: Int
    public let skipped: Int
    public let failed: Int
    public let focusRestored: Bool
    public let failures: [DriverFailure]

    public init(
        revision: UInt64,
        restored: Int,
        skipped: Int,
        failed: Int,
        focusRestored: Bool,
        failures: [DriverFailure]
    ) {
        self.revision = revision
        self.restored = restored
        self.skipped = skipped
        self.failed = failed
        self.focusRestored = focusRestored
        self.failures = failures
    }
}

/// Serializes all operations that change or focus other applications' windows.
///
/// Layout operations are "latest wins": rapid key presses collapse into the
/// most recent arrangement. Restore jobs are barriers: they clear stale pending
/// layouts and always run before any layout submitted afterwards.
public final class WindowDriver {
    public init() {}

    private let queue = DispatchQueue(label: "com.tabswitcher.window-driver", qos: .userInitiated)
    private let lock = NSLock()

    private var pendingLayout: DriverRequest?
    private var pendingRestore: RestoreRequest?
    private var isDraining = false

    private var currentSessionID: UUID?
    /// Actual size observed after asking the app to fill a slot. A window that
    /// clamps its size is not asked to resize again unless its size changes.
    private var normalizedSizes: [WindowID: CGSize] = [:]

    /// Called on the main queue after a layout request finishes.
    public var onLayoutFinished: ((UInt64, [DriverFailure]) -> Void)?
    /// Called on the main queue after a restore request finishes.
    public var onRestoreFinished: ((RestoreSummary) -> Void)?

    // MARK: Submission

    public func submitLayout(_ request: DriverRequest) {
        lock.lock()
        pendingLayout = request
        let shouldStart = !isDraining
        if shouldStart { isDraining = true }
        lock.unlock()
        if shouldStart { queue.async { [weak self] in self?.drain() } }
    }

    public func submitRestore(_ request: RestoreRequest) {
        lock.lock()
        pendingLayout = nil
        pendingRestore = request
        let shouldStart = !isDraining
        if shouldStart { isDraining = true }
        lock.unlock()
        if shouldStart { queue.async { [weak self] in self?.drain() } }
    }

    /// Runs a restore synchronously, superseding everything queued so far.
    /// Used only during application termination.
    public func restoreImmediately(_ request: RestoreRequest) -> RestoreSummary {
        lock.lock()
        pendingLayout = nil
        pendingRestore = nil
        lock.unlock()
        return queue.sync {
            executeRestore(request)
        }
    }

    /// Blocks until all queued driver work has finished. Used at termination.
    public func flushSynchronously() {
        queue.sync {}
    }

    /// Runs a layout synchronously. Intended for diagnostics and the command
    /// line probe, not for the interactive app.
    public func layoutImmediately(_ request: DriverRequest) -> [DriverFailure] {
        lock.lock()
        pendingLayout = nil
        pendingRestore = nil
        lock.unlock()
        return queue.sync {
            executeLayout(request)
        }
    }

    // MARK: Worker

    private func drain() {
        while true {
            lock.lock()
            let job: DriverJob?
            if let restore = pendingRestore {
                pendingRestore = nil
                job = .restore(restore)
            } else if let layout = pendingLayout {
                pendingLayout = nil
                job = .layout(layout)
            } else {
                isDraining = false
                job = nil
            }
            lock.unlock()

            guard let job else { return }

            switch job {
            case .layout(let request):
                let failures = executeLayout(request)
                DispatchQueue.main.async { [weak self] in
                    self?.onLayoutFinished?(request.revision, failures)
                }
            case .restore(let request):
                let summary = executeRestore(request)
                DispatchQueue.main.async { [weak self] in
                    self?.onRestoreFinished?(summary)
                }
            }
        }
    }

    private enum DriverJob {
        case layout(DriverRequest)
        case restore(RestoreRequest)
    }

    // MARK: Layout

    private func executeLayout(_ request: DriverRequest) -> [DriverFailure] {
        guard request.windows.count == request.placements.count else {
            return [DriverFailure(windowID: nil, message: "Internal layout count mismatch")]
        }

        if currentSessionID != request.sessionID {
            currentSessionID = request.sessionID
            normalizedSizes.removeAll()
        }

        var failures: [DriverFailure] = []
        let targetSize = CGSize(
            width: max(0, request.geometry.usableFrame.width / 2),
            height: max(0, request.geometry.usableFrame.height)
        )

        for (index, window) in request.windows.enumerated() {
            let placement = request.placements[index]
            var frame = window.knownFrame

            // Normalize size once per window per session, or again if the
            // window's size changed underneath us (for example, a user resize).
            let needsNormalize: Bool
            if let lastNormalized = normalizedSizes[window.id] {
                needsNormalize = !sizesApproximatelyEqual(frame.size, lastNormalized)
            } else {
                needsNormalize = true
            }

            if needsNormalize {
                AXBridge.setSize(window.axElement, targetSize)
                if let readBack = AXBridge.frame(window.axElement) {
                    frame = readBack
                }
                normalizedSizes[window.id] = frame.size
            }

            let target = StripLayoutEngine.targetFrame(
                for: placement,
                actualSize: frame.size,
                display: request.geometry
            )

            if !pointsApproximatelyEqual(frame.origin, target.origin) {
                let result = AXBridge.setPosition(window.axElement, target.origin)
                if result != .success {
                    failures.append(
                        DriverFailure(
                            windowID: window.id,
                            message: "Could not move window (AX error \(result.rawValue))"
                        )
                    )
                }
            }
        }

        if let focus = request.focus {
            if ProcessInfo.processInfo.processIdentifier == focus.pid {
                // Never try to focus our own accessory UI.
            } else if !AXBridge.focusWindow(focus.axElement, pid: focus.pid) {
                failures.append(
                    DriverFailure(
                        windowID: focus.id,
                        message: "Could not activate window"
                    )
                )
            }
        }

        return failures
    }

    // MARK: Restore

    private func executeRestore(_ request: RestoreRequest) -> RestoreSummary {
        // A restore cancels any normalization bookkeeping from the old session.
        currentSessionID = nil
        normalizedSizes.removeAll()

        var restored = 0
        var skipped = 0
        var failed = 0
        var failures: [DriverFailure] = []

        for saved in request.savedWindows {
            guard AXBridge.string(saved.axElement, kAXRoleAttribute as CFString) ==
                    (kAXWindowRole as String) else {
                failed += 1
                failures.append(
                    DriverFailure(windowID: saved.id, message: "Window no longer exists")
                )
                continue
            }

            if AXBridge.bool(saved.axElement, kAXMinimizedAttribute as CFString) == true {
                skipped += 1
                continue
            }

            let sizeResult = AXBridge.setSize(saved.axElement, saved.frame.size)
            let positionResult = AXBridge.setPosition(saved.axElement, saved.frame.origin)

            if positionResult == .success {
                restored += 1
            } else {
                failed += 1
                let detail = sizeResult == .success
                    ? "AX error \(positionResult.rawValue)"
                    : "size error \(sizeResult.rawValue), position error \(positionResult.rawValue)"
                failures.append(
                    DriverFailure(
                        windowID: saved.id,
                        message: "Could not restore frame (\(detail))"
                    )
                )
            }
        }

        let focusRestored = restoreFocus(request)

        return RestoreSummary(
            revision: request.revision,
            restored: restored,
            skipped: skipped,
            failed: failed,
            focusRestored: focusRestored,
            failures: failures
        )
    }

    private func restoreFocus(_ request: RestoreRequest) -> Bool {
        // 1. If the originally focused window was one of the managed windows
        //    and still exists, focus it through its saved AX reference.
        if let focusedID = request.focus.windowID,
           let saved = request.savedWindows.first(where: { $0.id == focusedID }) {
            let role = AXBridge.string(saved.axElement, kAXRoleAttribute as CFString)
            let minimized = AXBridge.bool(saved.axElement, kAXMinimizedAttribute as CFString) == true
            if role == (kAXWindowRole as String), !minimized,
               AXBridge.focusWindow(saved.axElement, pid: saved.pid) {
                return true
            }
        }

        // 2. The originally focused element may have been ineligible (for
        //    example a dialog). Try that element directly.
        if let focusedAX = request.focus.focusedAX {
            var pid: pid_t = 0
            if AXUIElementGetPid(focusedAX, &pid) == .success,
               AXBridge.string(focusedAX, kAXRoleAttribute as CFString) == (kAXWindowRole as String),
               AXBridge.bool(focusedAX, kAXMinimizedAttribute as CFString) != true,
               AXBridge.focusWindow(focusedAX, pid: pid) {
                return true
            }
        }

        // 3. Fall back to re-activating the app that was frontmost.
        if let pid = request.focus.frontmostPID,
           let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated {
            app.activate(options: [.activateAllWindows])
            return true
        }
        if let bundleID = request.focus.frontmostBundleIdentifier,
           let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
            app.activate(options: [.activateAllWindows])
            return true
        }

        return false
    }

    // MARK: Comparisons

    private func pointsApproximatelyEqual(_ a: CGPoint, _ b: CGPoint) -> Bool {
        abs(a.x - b.x) < 0.75 && abs(a.y - b.y) < 0.75
    }

    private func sizesApproximatelyEqual(_ a: CGSize, _ b: CGSize) -> Bool {
        abs(a.width - b.width) < 1.0 && abs(a.height - b.height) < 1.0
    }
}
