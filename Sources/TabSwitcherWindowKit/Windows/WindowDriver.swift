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
    public let bundleIdentifier: String?
    public let title: String

    public init(
        id: WindowID,
        pid: pid_t,
        axElement: AXUIElement,
        knownFrame: CGRect,
        bundleIdentifier: String? = nil,
        title: String = ""
    ) {
        self.id = id
        self.pid = pid
        self.axElement = axElement
        self.knownFrame = knownFrame
        self.bundleIdentifier = bundleIdentifier
        self.title = title
    }
}

/// Flag-gated (`TABSWITCHER_TRACE_LAYOUT=1`) layout/move diagnostics. Emits
/// bundle id, title, requested rect, actual rect and delta.
public enum LayoutTrace {
    public static let isEnabled: Bool =
        ProcessInfo.processInfo.environment["TABSWITCHER_TRACE_LAYOUT"] == "1"

    static func log(
        operation: String,
        window: DriverWindow?,
        requested: CGRect,
        actual: CGRect
    ) {
        guard isEnabled else { return }
        let bundle = window?.bundleIdentifier ?? "?"
        let title = window?.title.replacingOccurrences(of: "\n", with: " ") ?? ""
        let dx = actual.minX - requested.minX
        let dy = actual.minY - requested.minY
        let dw = actual.width - requested.width
        let dh = actual.height - requested.height
        print(String(
            format: "[layout] op=%@ bundle=%@ title=\"%@\" requested=(%.1f,%.1f,%.1f,%.1f) actual=(%.1f,%.1f,%.1f,%.1f) delta=(%.1f,%.1f,%.1f,%.1f)",
            operation, bundle, title,
            requested.minX, requested.minY, requested.width, requested.height,
            actual.minX, actual.minY, actual.width, actual.height,
            dx, dy, dw, dh
        ))
    }
}

public struct DriverRequest {
    public let revision: UInt64
    public let sessionID: UUID
    public let geometry: DisplayGeometry
    public let placements: [WindowPlacement]
    public let windows: [DriverWindow]
    public let focus: DriverWindow?
    /// Animation curve for this transition. `.instant` moves windows directly.
    public let animation: AnimationCurve
    /// Refresh rate of the target display; used to pace animation frames at the
    /// display limit (its maximum refresh rate). Defaults to 60 Hz.
    public let displayRefreshRate: Double
    /// When non-nil, the driver ignores `placements` and computes a packed
    /// variable-width layout from the windows' actual widths, centering this
    /// active index. This is what keeps windows flush with no gaps.
    public let packedActiveIndex: Int?
    /// Desired window widths for a packed layout, parallel to `windows`.
    /// Missing entries default to half the usable display width. The height is
    /// always the usable display height.
    public let windowWidths: [CGFloat]?
    /// When non-nil, a packed layout pins the left edge of the window at
    /// `anchoredWindowIndex` (the active window by default) here instead of
    /// centering it. Used while resizing/dragging with the mouse so the
    /// window stays under the cursor.
    public let anchoredActiveX: CGFloat?
    /// Window index whose left edge `anchoredActiveX` pins. Nil means active.
    public let anchoredWindowIndex: Int?
    /// True for keyboard/mouse resize requests. When the animation is animated,
    /// the driver interpolates the resizing window's width alongside the
    /// neighbouring positions instead of snapping the size first.
    public let animatesWindowResize: Bool
    /// Gap in points between adjacent windows in a packed layout (0 = flush).
    public let windowGap: CGFloat
    /// Window whose frame the pointer currently owns (mouse drag or edge
    /// resize). The driver lays neighbours out around its observed frame but
    /// never writes its position or size, so a stale probe cannot yank it back.
    public let handsOffWindowID: WindowID?

    public init(
        revision: UInt64,
        sessionID: UUID,
        geometry: DisplayGeometry,
        placements: [WindowPlacement],
        windows: [DriverWindow],
        focus: DriverWindow?,
        animation: AnimationCurve = .instant,
        displayRefreshRate: Double = 60,
        packedActiveIndex: Int? = nil,
        windowWidths: [CGFloat]? = nil,
        anchoredActiveX: CGFloat? = nil,
        anchoredWindowIndex: Int? = nil,
        animatesWindowResize: Bool = false,
        windowGap: CGFloat = 0,
        handsOffWindowID: WindowID? = nil
    ) {
        self.revision = revision
        self.sessionID = sessionID
        self.geometry = geometry
        self.placements = placements
        self.windows = windows
        self.focus = focus
        self.animation = animation
        self.displayRefreshRate = displayRefreshRate
        self.packedActiveIndex = packedActiveIndex
        self.windowWidths = windowWidths
        self.anchoredActiveX = anchoredActiveX
        self.anchoredWindowIndex = anchoredWindowIndex
        self.animatesWindowResize = animatesWindowResize
        self.windowGap = windowGap
        self.handsOffWindowID = handsOffWindowID
    }


}

public struct SavedWindowState {
    public let id: WindowID
    public let pid: pid_t
    public let axElement: AXUIElement
    public let frame: CGRect
    public let bundleIdentifier: String?
    public let title: String

    public init(
        id: WindowID,
        pid: pid_t,
        axElement: AXUIElement,
        frame: CGRect,
        bundleIdentifier: String? = nil,
        title: String = ""
    ) {
        self.id = id
        self.pid = pid
        self.axElement = axElement
        self.frame = frame
        self.bundleIdentifier = bundleIdentifier
        self.title = title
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
    /// Set by `restoreImmediately` so an in-flight animation on the worker queue
    /// yields without waiting for its full duration.
    private var cancelCurrentAnimation = false

    private var currentSessionID: UUID?
    /// Actual size observed after asking the app to fill a slot. A window that
    /// clamps its size is not asked to resize again unless its size changes.
    private var normalizedSizes: [WindowID: CGSize] = [:]
    /// Last size requested from each app. A change (for example a keyboard
    /// resize) triggers a resize even if the observed frame still matches the
    /// previous accepted size.
    private var requestedSizes: [WindowID: CGSize] = [:]
    /// Last frame size actually applied or observed for each window. Used as
    /// the start of the next resize transition and to detect mouse resizes.
    private var currentSizes: [WindowID: CGSize] = [:]
    /// Last position the driver applied to each window. This lets a new layout
    /// interrupt an in-flight resize animation and start from where the window
    /// actually is instead of jumping back to a stale scan frame.
    private var currentOrigins: [WindowID: CGPoint] = [:]
    /// One non-blocking, latest-wins position channel per window. Separate
    /// queues keep one slow app from stalling the animation frames of others.
    private var positionChannels: [WindowID: WindowPositionChannel] = [:]

    /// Called on the main queue after a layout request finishes, with the
    /// actual (app-clamped) sizes and read-back frames observed for the
    /// windows in that request.
    public var onLayoutFinished: ((UInt64, [DriverFailure], [WindowID: CGSize], [WindowID: CGRect]) -> Void)?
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
        cancelCurrentAnimation = true
        pendingLayout = nil
        pendingRestore = nil
        lock.unlock()
        return queue.sync {
            lock.lock()
            cancelCurrentAnimation = false
            lock.unlock()
            return executeRestore(request)
        }
    }

    /// Blocks until all queued driver work has finished. Used at termination.
    public func flushSynchronously() {
        queue.sync {}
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
                let result = executeLayout(request)
                DispatchQueue.main.async { [weak self] in
                    self?.onLayoutFinished?(
                        request.revision,
                        result.failures,
                        result.sizes,
                        result.frames
                    )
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

    private struct LayoutPlan {
        let window: DriverWindow
        let channel: WindowPositionChannel
        let startOrigin: CGPoint
        let targetOrigin: CGPoint
        let startSize: CGSize
        let targetSize: CGSize
        let animatesSize: Bool
        /// False for the pointer-owned window during a mouse drag/resize.
        let writes: Bool
    }

    private struct PackedAnimationContext {
        let display: DisplayGeometry
        let activeIndex: Int
        let anchoredActiveX: CGFloat?
        let anchoredWindowIndex: Int?
        let windowGap: CGFloat
    }

    private func channel(for window: DriverWindow) -> WindowPositionChannel {
        if let existing = positionChannels[window.id] {
            existing.setElement(window.axElement)
            return existing
        }
        let channel = WindowPositionChannel(
            element: window.axElement,
            label: "com.tabswitcher.position.\(window.id.pid).\(window.id.cgWindowID)"
        )
        positionChannels[window.id] = channel
        return channel
    }

    /// Cancels any queued animation points and waits briefly for in-flight
    /// writes to finish. Used before restore and before resizing a window.
    private func shutdownPositionChannels() {
        let all = positionChannels
        positionChannels.removeAll()
        let deadline = ProcessInfo.processInfo.systemUptime + 0.3
        for channel in all.values {
            let remaining = max(0.01, deadline - ProcessInfo.processInfo.systemUptime)
            _ = channel.cancelAndWait(timeout: remaining)
        }
    }

    private struct LayoutResult {
        let failures: [DriverFailure]
        let sizes: [WindowID: CGSize]
        let frames: [WindowID: CGRect]
    }

    private func executeLayout(_ request: DriverRequest) -> LayoutResult {
        // A newer request already arrived while this job was queued. Let the
        // latest-wins drain loop skip straight to it instead of flashing this
        // stale intermediate layout.
        if hasPendingJob() {
            return LayoutResult(failures: [], sizes: [:], frames: [:])
        }
        let packed = request.packedActiveIndex != nil
        if packed {
            if let widths = request.windowWidths, widths.count != request.windows.count {
                return LayoutResult(
                    failures: [DriverFailure(windowID: nil, message: "Internal width count mismatch")],
                    sizes: [:],
                    frames: [:]
                )
            }
        } else if request.windows.count != request.placements.count {
            return LayoutResult(
                failures: [DriverFailure(windowID: nil, message: "Internal layout count mismatch")],
                sizes: [:],
                frames: [:]
            )
        }

        if currentSessionID != request.sessionID {
            shutdownPositionChannels()
            currentSessionID = request.sessionID
            normalizedSizes.removeAll()
            requestedSizes.removeAll()
            currentSizes.removeAll()
            currentOrigins.removeAll()
        }

        var failures: [DriverFailure] = []
        let usable = request.geometry.usableFrame
        let defaultWidth = max(0, usable.width / 2)
        let usableHeight = max(0, usable.height)

        var plans: [LayoutPlan] = []
        plans.reserveCapacity(request.windows.count)
        var plannedSizes: [CGSize] = []
        plannedSizes.reserveCapacity(request.windows.count)
        var frames: [CGRect] = []
        frames.reserveCapacity(request.windows.count)
        var channels: [WindowPositionChannel] = []
        channels.reserveCapacity(request.windows.count)
        var animatingSizeIndices = Set<Int>()

        // First pass: normalize sizes and read back what each app accepted.
        for (index, window) in request.windows.enumerated() {
            let windowChannel = channel(for: window)
            var frame = window.knownFrame
            let desiredWidth: CGFloat
            if packed, let widths = request.windowWidths, index < widths.count {
                desiredWidth = max(0, widths[index])
            } else {
                desiredWidth = defaultWidth
            }
            let targetSize = CGSize(width: desiredWidth, height: usableHeight)

            if window.id == request.handsOffWindowID {
                // The pointer owns this window right now. Record its observed
                // geometry for the packed layout but do not write position or
                // size: a probe that is a frame old would yank it backwards.
                normalizedSizes[window.id] = frame.size
                requestedSizes[window.id] = CGSize(width: frame.size.width, height: usableHeight)
                currentSizes[window.id] = frame.size
                currentOrigins[window.id] = frame.origin
                plannedSizes.append(frame.size)
                frames.append(frame)
                channels.append(windowChannel)
                continue
            }

            // Adopt an externally observed size (mouse drag) when it already
            // matches the requested target instead of writing it back.
            if let lastNormalized = normalizedSizes[window.id],
               !sizesApproximatelyEqual(frame.size, lastNormalized),
               sizesApproximatelyEqual(frame.size, targetSize) {
                normalizedSizes[window.id] = frame.size
                requestedSizes[window.id] = CGSize(width: frame.size.width, height: usableHeight)
                currentSizes[window.id] = frame.size
                currentOrigins[window.id] = frame.origin
            }

            // Normalize size once per window per session, again if the window's
            // size changed underneath us (external resize), or when the
            // requested width changed (keyboard resize).
            let needsNormalize: Bool
            if let lastNormalized = normalizedSizes[window.id],
               let lastRequested = requestedSizes[window.id] {
                needsNormalize = !sizesApproximatelyEqual(frame.size, lastNormalized)
                    || !sizesApproximatelyEqual(lastRequested, targetSize)
            } else {
                needsNormalize = true
            }

            let startSize = currentSizes[window.id]
                ?? normalizedSizes[window.id]
                ?? frame.size

            if needsNormalize {
                let shouldAnimateSize = request.animatesWindowResize
                    && request.animation.isAnimated
                    && packed
                    && !sizesApproximatelyEqual(startSize, targetSize)
                if shouldAnimateSize {
                    // The frame loop interpolates the size and settles the
                    // exact target after the animation.
                    _ = windowChannel.cancelAndWait(timeout: 0.2)
                    if normalizedSizes[window.id] == nil {
                        normalizedSizes[window.id] = startSize
                    }
                    animatingSizeIndices.insert(index)
                    plannedSizes.append(targetSize)
                    frames.append(frame)
                } else {
                    // Do not resize while a queued animation write may still move
                    // the same window underneath the readback.
                    _ = windowChannel.cancelAndWait(timeout: 0.2)
                    // Make room before growing at the right edge; otherwise the
                    // window server or app may refuse to widen past the display.
                    if request.animatesWindowResize,
                       frame.minX + targetSize.width > usable.maxX + 0.5 {
                        let fittedX = max(usable.minX, usable.maxX - targetSize.width)
                        AXBridge.setPosition(window.axElement, CGPoint(x: fittedX, y: frame.minY))
                        frame.origin.x = fittedX
                    }
                    AXBridge.setSize(window.axElement, targetSize)
                    if let readBack = AXBridge.frame(window.axElement) {
                        frame = readBack
                    }
                    normalizedSizes[window.id] = frame.size
                    requestedSizes[window.id] = CGSize(width: frame.size.width, height: usableHeight)
                    currentSizes[window.id] = frame.size
                    // Resizing can shift the origin (for example when an app
                    // grows around its center), so read the real position.
                    currentOrigins[window.id] = frame.origin
                    plannedSizes.append(frame.size)
                    frames.append(frame)
                }
            } else {
                let acceptedSize = normalizedSizes[window.id] ?? frame.size
                currentSizes[window.id] = acceptedSize
                plannedSizes.append(acceptedSize)
                frames.append(frame)
            }
            channels.append(windowChannel)
        }

        // Second pass: compute placements. Packed layouts use the actual
        // accepted widths (or the target width for an animated resize) so
        // windows stay flush with no gaps.
        let placements: [WindowPlacement]
        if let activeIndex = request.packedActiveIndex {
            placements = StripLayoutEngine.makePackedLayout(
                display: request.geometry,
                widths: plannedSizes.map(\.width),
                activeIndex: activeIndex,
                anchoredActiveX: request.anchoredActiveX,
                anchoredWindowIndex: request.anchoredWindowIndex,
                gap: request.windowGap
            ).placements
        } else {
            placements = request.placements
        }

        for (index, window) in request.windows.enumerated() {
            let size = plannedSizes[index]
            let target = StripLayoutEngine.targetFrame(
                for: placements[index],
                actualSize: size,
                display: request.geometry,
                slotWidth: packed ? size.width : nil
            )
            let startOrigin = currentOrigins[window.id] ?? frames[index].origin
            let startSize = currentSizes[window.id] ?? size
            let writes = window.id != request.handsOffWindowID
            plans.append(
                LayoutPlan(
                    window: window,
                    channel: channels[index],
                    startOrigin: startOrigin,
                    targetOrigin: writes ? target.origin : frames[index].origin,
                    startSize: startSize,
                    targetSize: writes ? size : frames[index].size,
                    animatesSize: writes && animatingSizeIndices.contains(index),
                    writes: writes
                )
            )
        }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let focusWindow: DriverWindow? = request.focus.flatMap { focus in
            // Never try to focus our own accessory UI.
            focus.pid == ownPID ? nil : focus
        }
        let isMoving = plans.contains { plan in
            plan.writes
                && (!pointsApproximatelyEqual(plan.startOrigin, plan.targetOrigin) || plan.animatesSize)
        }
        var observedSizeArray = plannedSizes

        if request.animation.isAnimated && isMoving {
            // Confirm the target window is focused/raised before moving any
            // windows so the incoming window cannot pass behind the outgoing
            // one for a few frames during a swap.
            if let focusWindow {
                _ = AXBridge.prepareFocus(focusWindow.axElement, pid: focusWindow.pid, timeout: 0.12)
            }

            let packedContext: PackedAnimationContext? = animatingSizeIndices.isEmpty
                ? nil
                : request.packedActiveIndex.map {
                    PackedAnimationContext(
                        display: request.geometry,
                        activeIndex: $0,
                        anchoredActiveX: request.anchoredActiveX,
                        anchoredWindowIndex: request.anchoredWindowIndex,
                        windowGap: request.windowGap
                    )
                }
            let completed = animate(
                plans: plans,
                animation: request.animation,
                refreshRate: request.displayRefreshRate,
                packedContext: packedContext,
                observedSizes: &observedSizeArray,
                failures: &failures
            )
            if completed, let focusWindow {
                if !AXBridge.confirmFocus(focusWindow.axElement, pid: focusWindow.pid) {
                    failures.append(
                        DriverFailure(windowID: focusWindow.id, message: "Could not activate window")
                    )
                }
            }
        } else {
            // If a newer layout arrived while this one was preparing, do not
            // briefly focus or move windows to an intermediate layout. The
            // newest request is the only one that should become visible.
            if hasPendingJob() {
                return LayoutResult(failures: [], sizes: [:], frames: [:])
            }

            // Bring the target app/window forward before moving windows. When
            // two equally sized windows swap slots, the outgoing window is
            // still frontmost until focus changes; if the incoming window
            // reaches the center slot first it is completely covered by the
            // outgoing one for a frame. Confirming focus first keeps the
            // incoming window on top throughout the swap.
            if let focusWindow {
                _ = AXBridge.prepareFocus(focusWindow.axElement, pid: focusWindow.pid, timeout: 0.12)
            }

            // A newer request may have arrived during activation; let it take
            // over instead of applying this stale intermediate layout.
            if hasPendingJob() {
                return LayoutResult(failures: [], sizes: [:], frames: [:])
            }

            // Submit every exact target, then wait for all channels together
            // (each channel runs on its own queue). This also supersedes any
            // queued points from an interrupted animation.
            for plan in plans where plan.writes {
                if hasPendingJob() { break }
                plan.channel.submit(plan.targetOrigin)
            }

            // A newer request (for example rapid Opt+H/L presses) supersedes
            // this layout: stop waiting, never focus the stale intermediate
            // selection, and let the next job overwrite the queued positions.
            var superseded = false
            let deadline = ProcessInfo.processInfo.systemUptime + 0.45
            for plan in plans where plan.writes {
                if hasPendingJob() {
                    superseded = true
                    break
                }
                let remaining = max(0.01, deadline - ProcessInfo.processInfo.systemUptime)
                let outcome = plan.channel.waitUntilIdle(timeout: remaining)
                if !outcome.idle {
                    failures.append(
                        DriverFailure(windowID: plan.window.id, message: "Timed out moving window")
                    )
                } else if let error = outcome.error {
                    failures.append(
                        DriverFailure(
                            windowID: plan.window.id,
                            message: "Could not move window (AX error \(error.rawValue))"
                        )
                    )
                } else {
                    currentOrigins[plan.window.id] = plan.targetOrigin
                }
            }

            if !superseded, let focusWindow {
                if !AXBridge.confirmFocus(focusWindow.axElement, pid: focusWindow.pid) {
                    failures.append(
                        DriverFailure(windowID: focusWindow.id, message: "Could not activate window")
                    )
                }
            }
        }

        // Drop positions, sizes and channels of windows that left the strip.
        let validIDs = Set(request.windows.map(\.id))
        currentOrigins = currentOrigins.filter { validIDs.contains($0.key) }
        currentSizes = currentSizes.filter { validIDs.contains($0.key) }
        for id in Array(positionChannels.keys) where !validIDs.contains(id) {
            if let channel = positionChannels.removeValue(forKey: id) {
                _ = channel.cancelAndWait(timeout: 0.1)
            }
        }

        var observedSizes: [WindowID: CGSize] = [:]
        var observedFrames: [WindowID: CGRect] = [:]
        for (index, plan) in plans.enumerated() {
            let window = plan.window
            observedSizes[window.id] = observedSizeArray[index]
            let requestedFrame = CGRect(origin: plan.targetOrigin, size: plan.targetSize)
            // Always read back actual frames. Prefer the channel's read-back
            // from its last write; fall back to a fresh AX read. Reconcile
            // currentOrigins/currentSizes to what the app actually accepted so
            // the next transition starts from reality.
            let actual: CGRect
            if plan.writes {
                let channelFrame = plan.channel.actualFrame()
                actual = channelFrame ?? AXBridge.frame(window.axElement) ?? requestedFrame
            } else {
                // Hands-off window: report the observed frame the layout was
                // built around without issuing a write or extra AX read.
                actual = plan.window.knownFrame
            }
            observedFrames[window.id] = actual
            currentOrigins[window.id] = actual.origin
            currentSizes[window.id] = actual.size
            LayoutTrace.log(
                operation: request.animation.isAnimated ? "animate-layout" : "layout",
                window: window,
                requested: requestedFrame,
                actual: actual
            )
        }
        return LayoutResult(failures: failures, sizes: observedSizes, frames: observedFrames)
    }

    /// Interpolates windows from their start frames to their target frames
    /// (used by resize animations). Progress is derived from wall-clock time,
    /// so a slow Accessibility call can reduce the frame count but never
    /// stretches the animation. If a new layout or restore arrives mid-flight
    /// the loop stops immediately; the next job starts from the last origin
    /// recorded in `currentOrigins`.
    /// - Returns: `true` when the animation reached its target, `false` when it
    ///   was interrupted by a newer job.
    private func animate(
        plans: [LayoutPlan],
        animation: AnimationCurve,
        refreshRate: Double,
        packedContext: PackedAnimationContext?,
        observedSizes: inout [CGSize],
        failures: inout [DriverFailure]
    ) -> Bool {
        // Pace frames at the display's maximum refresh rate (60, 120, 144 Hz,
        // etc.) instead of applying an artificial cap, so each displayed frame
        // can get a new position.
        let rate = refreshRate > 0 ? refreshRate : 60
        let frameInterval: TimeInterval = 1.0 / rate
        let start = ProcessInfo.processInfo.systemUptime
        let duration = animation.duration
        var nextFrameTime = start
        var lastPoints: [WindowID: CGPoint] = [:]
        var lastSizes: [WindowID: CGSize] = [:]
        var channelsToSync: [WindowPositionChannel] = []
        channelsToSync.reserveCapacity(plans.count)
        let movingPlans = plans.filter {
            $0.writes
                && (!pointsApproximatelyEqual($0.startOrigin, $0.targetOrigin) || $0.animatesSize)
        }
        guard !movingPlans.isEmpty else { return true }
        let resizesWindows = plans.contains { $0.animatesSize }

        while true {
            if hasPendingJob() { return false }

            // Lockstep glue: do not emit the next frame until every window has
            // applied the previous one. Fast apps can no longer race ahead of
            // slower ones and open temporary gaps. The wait is bounded so one
            // unresponsive app falls through to the final settle instead of
            // freezing the whole animation.
            if !channelsToSync.isEmpty {
                guard waitForChannels(channelsToSync, timeout: 0.12) else { break }
                channelsToSync.removeAll(keepingCapacity: true)
            }
            if hasPendingJob() { return false }
            if ProcessInfo.processInfo.systemUptime - start >= duration { break }

            let beforeSleep = ProcessInfo.processInfo.systemUptime
            if nextFrameTime > beforeSleep {
                Thread.sleep(forTimeInterval: nextFrameTime - beforeSleep)
            }
            if hasPendingJob() { return false }

            let elapsed = ProcessInfo.processInfo.systemUptime - start
            if elapsed >= duration { break }

            let eased = CGFloat(animation.progress(at: elapsed))

            var frameSizes: [CGSize] = []
            frameSizes.reserveCapacity(plans.count)
            for plan in plans {
                if plan.animatesSize {
                    let width = plan.startSize.width
                        + (plan.targetSize.width - plan.startSize.width) * eased
                    let height = plan.startSize.height
                        + (plan.targetSize.height - plan.startSize.height) * eased
                    frameSizes.append(CGSize(width: width, height: height))
                } else {
                    frameSizes.append(plan.targetSize)
                }
            }

            var frameOrigins: [CGPoint] = []
            frameOrigins.reserveCapacity(plans.count)
            if resizesWindows, let context = packedContext {
                // Recompute the packed strip for every intermediate size so the
                // resizing window and its neighbours stay flush on every frame.
                let layout = StripLayoutEngine.makePackedLayout(
                    display: context.display,
                    widths: frameSizes.map(\.width),
                    activeIndex: context.activeIndex,
                    anchoredActiveX: context.anchoredActiveX,
                    anchoredWindowIndex: context.anchoredWindowIndex,
                    gap: context.windowGap
                )
                for (index, _) in plans.enumerated() {
                    let size = frameSizes[index]
                    let frame = StripLayoutEngine.targetFrame(
                        for: layout.placements[index],
                        actualSize: size,
                        display: context.display,
                        slotWidth: size.width
                    )
                    frameOrigins.append(frame.origin)
                }
            } else {
                for plan in plans {
                    let from = plan.startOrigin
                    let to = plan.targetOrigin
                    frameOrigins.append(
                        CGPoint(
                            x: from.x + (to.x - from.x) * eased,
                            y: from.y + (to.y - from.y) * eased
                        )
                    )
                }
            }

            for (index, plan) in plans.enumerated() {
                guard plan.writes else { continue }
                let isMoving = plan.animatesSize
                    || resizesWindows
                    || !pointsApproximatelyEqual(plan.startOrigin, plan.targetOrigin)
                guard isMoving else { continue }
                let point = frameOrigins[index]
                let size = frameSizes[index]
                if plan.animatesSize {
                    if let previousPoint = lastPoints[plan.window.id],
                       let previousSize = lastSizes[plan.window.id],
                       abs(previousPoint.x - point.x) < 0.05,
                       abs(previousPoint.y - point.y) < 0.05,
                       abs(previousSize.width - size.width) < 0.05,
                       abs(previousSize.height - size.height) < 0.05 {
                        continue
                    }
                    // Position first so the larger frame always has room inside
                    // the display, then resize; the channel writes both on its
                    // own queue without blocking the frame clock.
                    plan.channel.submit(origin: point, size: size)
                    channelsToSync.append(plan.channel)
                    lastPoints[plan.window.id] = point
                    lastSizes[plan.window.id] = size
                    currentOrigins[plan.window.id] = point
                    currentSizes[plan.window.id] = size
                } else {
                    if let previous = lastPoints[plan.window.id],
                       abs(previous.x - point.x) < 0.05,
                       abs(previous.y - point.y) < 0.05 {
                        continue
                    }
                    plan.channel.submit(point)
                    channelsToSync.append(plan.channel)
                    lastPoints[plan.window.id] = point
                    currentOrigins[plan.window.id] = point
                }
            }

            if hasPendingJob() { return false }

            nextFrameTime += frameInterval
            let after = ProcessInfo.processInfo.systemUptime
            if nextFrameTime < after {
                // We fell behind by at least a frame; do not try to catch up in
                // a burst, just schedule the next frame from now.
                nextFrameTime = after + frameInterval
            }
        }

        // Final exact targets. Waiting here guarantees the windows settle on
        // their layout (no gaps left behind by a coalesced or dropped sample).
        let settlingPlans = plans.filter {
            $0.writes
                && ($0.animatesSize
                    || resizesWindows
                    || !pointsApproximatelyEqual($0.startOrigin, $0.targetOrigin))
        }
        for plan in settlingPlans {
            if plan.animatesSize {
                plan.channel.submit(origin: plan.targetOrigin, size: plan.targetSize)
                currentSizes[plan.window.id] = plan.targetSize
            } else {
                plan.channel.submit(plan.targetOrigin)
            }
            currentOrigins[plan.window.id] = plan.targetOrigin
        }

        let deadline = ProcessInfo.processInfo.systemUptime + 0.45
        for plan in settlingPlans {
            let remaining = max(0.01, deadline - ProcessInfo.processInfo.systemUptime)
            let outcome = plan.channel.waitUntilIdle(timeout: remaining)
            if !outcome.idle {
                failures.append(
                    DriverFailure(windowID: plan.window.id, message: "Timed out moving window")
                )
            } else if let error = outcome.error {
                failures.append(
                    DriverFailure(
                        windowID: plan.window.id,
                        message: "Could not move window (AX error \(error.rawValue))"
                    )
                )
            }
        }
        if hasPendingJob() { return false }

        // If an app clamped the requested size (minimum/maximum width), the
        // final width differs from the animation target. Read it back and
        // re-seat the packed strip so no gap is left behind.
        if resizesWindows, let context = packedContext {
            var finalSizes = plans.map(\.targetSize)
            for (index, plan) in plans.enumerated() where plan.animatesSize {
                let actual = AXBridge.frame(plan.window.axElement)?.size ?? plan.targetSize
                finalSizes[index] = actual
                observedSizes[index] = actual
                normalizedSizes[plan.window.id] = actual
                requestedSizes[plan.window.id] = actual
                currentSizes[plan.window.id] = actual
            }
            let layout = StripLayoutEngine.makePackedLayout(
                display: context.display,
                widths: finalSizes.map(\.width),
                activeIndex: context.activeIndex,
                anchoredActiveX: context.anchoredActiveX,
                anchoredWindowIndex: context.anchoredWindowIndex,
                gap: context.windowGap
            )
            var correctionPlans: [LayoutPlan] = []
            for (index, plan) in plans.enumerated() where plan.writes {
                let size = finalSizes[index]
                let target = StripLayoutEngine.targetFrame(
                    for: layout.placements[index],
                    actualSize: size,
                    display: context.display,
                    slotWidth: size.width
                )
                let current = currentOrigins[plan.window.id] ?? plan.targetOrigin
                if !pointsApproximatelyEqual(current, target.origin) {
                    plan.channel.submit(target.origin)
                    currentOrigins[plan.window.id] = target.origin
                    correctionPlans.append(plan)
                }
            }
            if !correctionPlans.isEmpty {
                let correctionDeadline = ProcessInfo.processInfo.systemUptime + 0.45
                for plan in correctionPlans {
                    let remaining = max(
                        0.01,
                        correctionDeadline - ProcessInfo.processInfo.systemUptime
                    )
                    let outcome = plan.channel.waitUntilIdle(timeout: remaining)
                    if !outcome.idle {
                        failures.append(
                            DriverFailure(
                                windowID: plan.window.id,
                                message: "Timed out moving window"
                            )
                        )
                    } else if let error = outcome.error {
                        failures.append(
                            DriverFailure(
                                windowID: plan.window.id,
                                message: "Could not move window (AX error \(error.rawValue))"
                            )
                        )
                    }
                }
            }
        } else {
            for (index, plan) in plans.enumerated() where plan.animatesSize {
                observedSizes[index] = plan.targetSize
                normalizedSizes[plan.window.id] = plan.targetSize
                requestedSizes[plan.window.id] = plan.targetSize
                currentSizes[plan.window.id] = plan.targetSize
            }
        }

        return !hasPendingJob()
    }

    /// Waits for every channel in `channels` to finish its latest write before
    /// `timeout`. Returns false as soon as one does not settle in time; returns
    /// early with true if a newer job arrives so the animation can yield
    /// promptly to the latest request.
    private func waitForChannels(
        _ channels: [WindowPositionChannel],
        timeout: TimeInterval
    ) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        for channel in channels {
            while true {
                if hasPendingJob() { return true }
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                if remaining <= 0 { return false }
                let slice = min(remaining, 0.01)
                if channel.waitUntilIdle(timeout: slice).idle { break }
            }
        }
        return !hasPendingJob()
    }

    /// True when a newer layout or a restore is waiting. The current job should
    /// then stop at the next safe point and let the latest request take over.
    private func hasPendingJob() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelCurrentAnimation || pendingLayout != nil || pendingRestore != nil
    }

    // MARK: Restore

    private func executeRestore(_ request: RestoreRequest) -> RestoreSummary {
        // A restore cancels any normalization or animation bookkeeping from the old session.
        lock.lock()
        cancelCurrentAnimation = false
        lock.unlock()
        shutdownPositionChannels()
        currentSessionID = nil
        normalizedSizes.removeAll()
        requestedSizes.removeAll()
        currentSizes.removeAll()
        currentOrigins.removeAll()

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

            let outcome = AXBridge.applyFrame(saved.axElement, saved.frame, order: .sizeFirst)
            let actual = outcome.actualFrame ?? saved.frame
            LayoutTrace.log(
                operation: "restore",
                window: DriverWindow(
                    id: saved.id,
                    pid: saved.pid,
                    axElement: saved.axElement,
                    knownFrame: saved.frame,
                    bundleIdentifier: saved.bundleIdentifier,
                    title: saved.title
                ),
                requested: saved.frame,
                actual: actual
            )

            if outcome.error == .success {
                restored += 1
            } else {
                failed += 1
                let detail: String
                if let sizeError = outcome.sizeError, sizeError != .success {
                    detail = "size error \(sizeError.rawValue), position error \(outcome.positionError?.rawValue ?? 0)"
                } else {
                    detail = "AX error \(outcome.positionError?.rawValue ?? outcome.error.rawValue)"
                }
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

/// Serial, latest-wins position writer for one window.
///
/// `submit` never blocks: if a write is in flight, only the newest pending
/// position is kept. This prevents a slow or busy application from building a
/// backlog of stale frames or stalling the animation clock for other windows.
private final class WindowPositionChannel {
    private struct FrameWrite {
        let origin: CGPoint
        let size: CGSize?
    }

    private let queue: DispatchQueue
    private let condition = NSCondition()
    private var element: AXUIElement
    private var pendingWrite: FrameWrite?
    private var isSending = false
    private var lastError: AXError?
    private var lastActualFrame: CGRect?

    init(element: AXUIElement, label: String) {
        self.element = element
        self.queue = DispatchQueue(label: label, qos: .userInteractive)
    }

    func setElement(_ newElement: AXUIElement) {
        condition.lock()
        element = newElement
        condition.unlock()
    }

    func submit(_ point: CGPoint) {
        submit(origin: point, size: nil)
    }

    /// Submits a position, optionally with a new size. Size changes are written
    /// after the position so a growing window always fits inside the display.
    func submit(origin: CGPoint, size: CGSize?) {
        condition.lock()
        pendingWrite = FrameWrite(origin: origin, size: size)
        let shouldStart = !isSending
        if shouldStart { isSending = true }
        condition.unlock()

        if shouldStart {
            queue.async { [weak self] in
                self?.drain()
            }
        }
    }

    private func drain() {
        while true {
            condition.lock()
            guard let write = pendingWrite else {
                isSending = false
                condition.broadcast()
                condition.unlock()
                return
            }
            pendingWrite = nil
            let currentElement = element
            condition.unlock()

            let result: AXError
            let actual: CGRect?
            if let size = write.size {
                let outcome = AXBridge.applyFrame(
                    currentElement,
                    CGRect(origin: write.origin, size: size),
                    order: .positionFirst
                )
                result = outcome.error
                actual = outcome.actualFrame
            } else {
                result = AXBridge.setPosition(currentElement, write.origin)
                actual = AXBridge.frame(currentElement)
            }

            condition.lock()
            // Clear the previous error on success so only the most recent
            // write decides whether the window settled.
            lastError = result == .success ? nil : result
            lastActualFrame = actual
            condition.unlock()
        }
    }

    /// Actual frame read back after the channel's latest completed write.
    func actualFrame() -> CGRect? {
        condition.lock()
        defer { condition.unlock() }
        return lastActualFrame
    }

    /// Waits until the newest submitted write has been applied. A timed-out
    /// wait returns `idle == false`; any remaining in-flight call finishes on
    /// the channel queue.
    func waitUntilIdle(timeout: TimeInterval) -> (idle: Bool, error: AXError?) {
        let deadline = Date().addingTimeInterval(timeout)
        condition.lock()
        while isSending || pendingWrite != nil {
            if !condition.wait(until: deadline) { break }
        }
        let idle = !(isSending || pendingWrite != nil)
        let error = idle ? lastError : nil
        condition.unlock()
        return (idle, error)
    }

    /// Drops any queued write (the in-flight call, if any, still finishes) and
    /// waits briefly for the channel to go idle.
    @discardableResult
    func cancelAndWait(timeout: TimeInterval) -> (idle: Bool, error: AXError?) {
        condition.lock()
        pendingWrite = nil
        condition.unlock()
        return waitUntilIdle(timeout: timeout)
    }
}
