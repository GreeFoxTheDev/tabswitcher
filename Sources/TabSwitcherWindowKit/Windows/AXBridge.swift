import AppKit
import ApplicationServices

/// Public frame reader for the app layer (used by the mouse-resize monitor).
public enum WindowGeometryProbe {
    public static func frame(of element: AXUIElement) -> CGRect? {
        AXBridge.frame(element)
    }

    public static func isMinimized(_ element: AXUIElement) -> Bool {
        AXBridge.bool(element, kAXMinimizedAttribute as CFString) == true
    }

    /// Like `isMinimized`, but distinguishes "not minimized" from "could not
    /// read the attribute" (AX timeout), which must not be treated as absent.
    public static func minimizedState(_ element: AXUIElement) -> Bool? {
        AXBridge.bool(element, kAXMinimizedAttribute as CFString)
    }

    /// Currently focused window of the frontmost (or system-focused) app.
    /// Used by the fast external-activation hook for Cmd+Tab / app switches.
    public static func isWindow(_ element: AXUIElement) -> Bool {
        AXBridge.string(element, kAXRoleAttribute as CFString) == (kAXWindowRole as String)
    }

    public static func focusedWindow() -> AXUIElement? {
        if let front = NSWorkspace.shared.frontmostApplication?.processIdentifier,
           let window = AXBridge.focusedWindow(pid: front) {
            return window
        }
        return AXBridge.focusedWindowFromSystem()
    }

    public static func role(of element: AXUIElement) -> String? {
        AXBridge.string(element, kAXRoleAttribute as CFString)
    }

    public static func children(of element: AXUIElement, attribute: CFString) -> [AXUIElement]? {
        AXBridge.children(element, attribute)
    }
}

/// Thin, typed wrapper around the Accessibility C API.
///
/// Every function is safe to call from a background queue. Callers use short
/// messaging timeouts so one unresponsive application cannot stall the app.
enum AXBridge {
    static let defaultTimeout: Float = 0.25

    static func application(_ pid: pid_t, timeout: Float = defaultTimeout) -> AXUIElement {
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, timeout)
        return element
    }

    // MARK: Attribute reading

    static func copyValue(_ element: AXUIElement, _ attribute: CFString) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else {
            return nil
        }
        return value
    }

    static func string(_ element: AXUIElement, _ attribute: CFString) -> String? {
        copyValue(element, attribute) as? String
    }

    static func bool(_ element: AXUIElement, _ attribute: CFString) -> Bool? {
        if let value = copyValue(element, attribute) as? NSNumber {
            return value.boolValue
        }
        return nil
    }

    static func children(_ element: AXUIElement, _ attribute: CFString) -> [AXUIElement]? {
        copyValue(element, attribute) as? [AXUIElement]
    }

    static func point(_ element: AXUIElement, _ attribute: CFString) -> CGPoint? {
        guard let raw = copyValue(element, attribute),
              CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        let value = raw as! AXValue
        var point = CGPoint.zero
        guard AXValueGetValue(value, .cgPoint, &point) else { return nil }
        return point
    }

    static func size(_ element: AXUIElement, _ attribute: CFString) -> CGSize? {
        guard let raw = copyValue(element, attribute),
              CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        let value = raw as! AXValue
        var size = CGSize.zero
        guard AXValueGetValue(value, .cgSize, &size) else { return nil }
        return size
    }

    /// Current frame in AX/CG top-left global coordinates.
    static func frame(_ element: AXUIElement) -> CGRect? {
        guard let origin = point(element, kAXPositionAttribute as CFString),
              let size = size(element, kAXSizeAttribute as CFString),
              origin.x.isFinite, origin.y.isFinite,
              size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else {
            return nil
        }
        return CGRect(origin: origin, size: size)
    }

    // MARK: Setters

    static func isSettable(_ element: AXUIElement, _ attribute: CFString) -> Bool {
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(element, attribute, &settable) == .success else {
            return false
        }
        return settable.boolValue
    }

    @discardableResult
    static func setBool(_ element: AXUIElement, _ attribute: CFString, _ value: Bool) -> AXError {
        AXUIElementSetAttributeValue(element, attribute, value as CFBoolean)
    }

    @discardableResult
    static func setPosition(_ element: AXUIElement, _ origin: CGPoint) -> AXError {
        var point = origin
        guard let value = AXValueCreate(.cgPoint, &point) else { return .failure }
        return AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value)
    }

    @discardableResult
    static func setSize(_ element: AXUIElement, _ size: CGSize) -> AXError {
        var size = size
        guard let value = AXValueCreate(.cgSize, &size) else { return .failure }
        return AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value)
    }

    enum FrameWriteOrder {
        /// Position first so a window growing near a display edge fits before
        /// the size write; then size, then re-apply position in case the app
        /// shifted its origin while resizing.
        case positionFirst
        /// Size first, then position. Some apps clamp origin relative to size.
        case sizeFirst
    }

    struct FrameWriteResult {
        let error: AXError
        let actualFrame: CGRect?
        let sizeError: AXError?
        let positionError: AXError?
    }

    /// Writes a frame using a safe order and always reads back the actual
    /// position/size so callers can detect clamping or stepped resizing.
    @discardableResult
    static func applyFrame(
        _ element: AXUIElement,
        _ frame: CGRect,
        order: FrameWriteOrder
    ) -> FrameWriteResult {
        var sizeError: AXError = .success
        var positionError: AXError = .success

        switch order {
        case .positionFirst:
            positionError = setPosition(element, frame.origin)
            sizeError = setSize(element, frame.size)
        case .sizeFirst:
            sizeError = setSize(element, frame.size)
            positionError = setPosition(element, frame.origin)
        }

        var actual = self.frame(element)
        // If the app shifted the origin while resizing, re-apply once and
        // read back again. Avoid an unconditional second position write: it
        // costs an extra AX round-trip on every animation frame.
        if let current = actual,
           abs(current.minX - frame.minX) > 0.5 || abs(current.minY - frame.minY) > 0.5 {
            let retry = setPosition(element, frame.origin)
            if retry != .success && positionError == .success {
                positionError = retry
            }
            actual = self.frame(element) ?? current
        }

        let error: AXError
        if positionError != .success {
            error = positionError
        } else if sizeError != .success {
            error = sizeError
        } else {
            error = .success
        }
        return FrameWriteResult(
            error: error,
            actualFrame: actual,
            sizeError: sizeError,
            positionError: positionError
        )
    }

    // MARK: Focus

    /// AX attributes are untyped CF values. Only treat a value as an element
    /// when Core Foundation confirms its type, so a misbehaving app cannot
    /// trigger a bridging trap.
    private static func element(from raw: CFTypeRef?) -> AXUIElement? {
        guard let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        return (raw as! AXUIElement)
    }

    static func focusedWindow(pid: pid_t) -> AXUIElement? {
        let app = application(pid)
        return element(from: copyValue(app, kAXFocusedWindowAttribute as CFString))
    }

    /// A window counts as focused only when its application is frontmost and
    /// the window reports focus through AX. Checking AX alone is not enough:
    /// an application can update its own AXFocusedWindow while another app is
    /// still frontmost.
    static func isWindowFocused(_ window: AXUIElement, pid: pid_t) -> Bool {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            return false
        }
        let app = application(pid)
        if let focused = element(from: copyValue(app, kAXFocusedWindowAttribute as CFString)),
           CFEqual(focused, window) {
            return true
        }
        if bool(window, kAXFocusedAttribute as CFString) == true { return true }
        if bool(window, kAXMainAttribute as CFString) == true { return true }
        return false
    }

    /// Walks from the system-wide focused UI element up to its enclosing
    /// window. Useful for applications that do not implement AXFocusedWindow.
    static func focusedWindowFromSystem() -> AXUIElement? {
        let system = AXUIElementCreateSystemWide()
        guard var current = element(from: copyValue(system, kAXFocusedUIElementAttribute as CFString)) else {
            return nil
        }
        for _ in 0..<12 {
            let role = string(current, kAXRoleAttribute as CFString)
            if role == (kAXWindowRole as String) {
                return current
            }
            guard let parent = element(from: copyValue(current, kAXParentAttribute as CFString)) else {
                return nil
            }
            current = parent
        }
        return nil
    }

    private static var debugEnabled: Bool {
        ProcessInfo.processInfo.environment["TABSWITCHER_AX_DEBUG"] == "1"
    }

    private static func debugLog(_ message: @autoclosure () -> String) {
        guard debugEnabled else { return }
        fputs("[AX] \(message())\n", stderr)
    }

    @discardableResult
    static func activateApplication(pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid) else {
            debugLog("activate pid \(pid): no running application")
            return false
        }
        // Activation succeeds because the request originates from a user
        // hotkey. `.activateAllWindows` brings the whole app forward; the
        // target window is then raised and focused explicitly below.
        let result = app.activate(options: [.activateAllWindows])
        debugLog("activate pid \(pid) -> \(result)")
        return result
    }

    /// Starts activating the owning app and asks AX to focus/raise the window.
    /// Returns immediately after issuing the requests so a caller can run an
    /// animation while AppKit processes the activation. Call `confirmFocus`
    /// afterwards to wait for and verify the result.
    @discardableResult
    static func beginFocus(_ window: AXUIElement, pid: pid_t) -> Bool {
        let app = application(pid)
        let activationResult = activateApplication(pid: pid)
        let r1 = AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        let r2 = AXUIElementSetAttributeValue(app, kAXFocusedWindowAttribute as CFString, window)
        let r3 = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        let r4 = AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        let r5 = AXUIElementSetAttributeValue(window, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        debugLog("focus request pid \(pid): activation=\(activationResult) frontmost=\(r1.rawValue) focusedWindow=\(r2.rawValue) raise=\(r3.rawValue) main=\(r4.rawValue) focused=\(r5.rawValue) frontmostPID=\(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1)")
        return activationResult
    }

    /// Waits briefly for the application to become frontmost. Used after
    /// issuing a focus request and before moving windows, so the incoming
    /// window is already in front while the frames swap instead of being
    /// covered by the outgoing frontmost window for a frame.
    static func waitForFrontmost(pid: pid_t, timeout: TimeInterval = 0.05) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while true {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
                return true
            }
            if ProcessInfo.processInfo.systemUptime >= deadline {
                return false
            }
            usleep(2_000)
        }
    }

    /// Makes sure `window` is actually focused (its app frontmost and the
    /// window reporting focus/main) before the driver moves any windows, so a
    /// swap or focus change cannot draw the incoming window behind the
    /// outgoing one for a few frames. Bounded: returns false on timeout.
    static func prepareFocus(_ window: AXUIElement, pid: pid_t, timeout: TimeInterval) -> Bool {
        if isWindowFocused(window, pid: pid) { return true }
        _ = beginFocus(window, pid: pid)
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        repeat {
            if isWindowFocused(window, pid: pid) { return true }
            usleep(4_000)
        } while ProcessInfo.processInfo.systemUptime < deadline
        return false
    }

    /// Waits for the application to become frontmost and the window to report
    /// focus. Retries the AX focus attributes once if activation was slow.
    static func confirmFocus(_ window: AXUIElement, pid: pid_t) -> Bool {
        if waitForFocus(window, pid: pid, attempts: 4) { return true }

        let app = application(pid)
        let s1 = AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        let s2 = AXUIElementSetAttributeValue(app, kAXFocusedWindowAttribute as CFString, window)
        let s3 = AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        let s4 = AXUIElementSetAttributeValue(window, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        let s5 = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        let focused = waitForFocus(window, pid: pid, attempts: 8)
        debugLog("focus confirm retry pid \(pid): frontmost=\(s1.rawValue) focusedWindow=\(s2.rawValue) main=\(s3.rawValue) focused=\(s4.rawValue) raise=\(s5.rawValue) isFocused=\(focused) frontmostPID=\(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1)")

        if focused { return true }

        // Some apps expose neither focus attribute reliably. Treat them as
        // focused when their application did come frontmost and the target
        // window is still present.
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            return false
        }
        return string(window, kAXRoleAttribute as CFString) == (kAXWindowRole as String)
    }

    /// Activates the owning app, raises/focuses the requested window and waits
    /// briefly for the change to take effect.
    @discardableResult
    static func focusWindow(_ window: AXUIElement, pid: pid_t) -> Bool {
        if isWindowFocused(window, pid: pid) { return true }
        _ = beginFocus(window, pid: pid)
        return confirmFocus(window, pid: pid)
    }

    /// Polls until the application is frontmost and the window reports focus.
    private static func waitForFocus(_ window: AXUIElement, pid: pid_t, attempts: Int) -> Bool {
        for attempt in 0..<attempts {
            if isWindowFocused(window, pid: pid) { return true }
            if attempt + 1 < attempts {
                usleep(30_000)
            }
        }
        return false
    }
}
