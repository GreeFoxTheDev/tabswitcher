import AppKit
import ApplicationServices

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

    @discardableResult
    static func setFrame(_ element: AXUIElement, _ frame: CGRect) -> AXError {
        // Size first: some applications clamp the origin relative to the new
        // size. The final position is applied after the resize.
        let sizeResult = setSize(element, frame.size)
        let positionResult = setPosition(element, frame.origin)
        if positionResult != .success { return positionResult }
        return sizeResult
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

    /// Activates the owning app and raises/focuses the requested window.
    /// Returns true when the app was brought forward and the window reports
    /// itself focused (or, for apps with incomplete AX focus attributes, when
    /// activation succeeded).
    @discardableResult
    static func focusWindow(_ window: AXUIElement, pid: pid_t) -> Bool {
        let app = application(pid)
        let activationResult = activateApplication(pid: pid)
        debugLog("focus pid \(pid): activation=\(activationResult) frontmostBefore=\(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1)")

        let r1 = AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        let r2 = AXUIElementSetAttributeValue(app, kAXFocusedWindowAttribute as CFString, window)
        let r3 = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        let r4 = AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        let r5 = AXUIElementSetAttributeValue(window, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        let focusedFirst = waitForFocus(window, pid: pid)
        debugLog("focus attempt 1: frontmost=\(r1.rawValue) focusedWindow=\(r2.rawValue) raise=\(r3.rawValue) main=\(r4.rawValue) focused=\(r5.rawValue) isFocused=\(focusedFirst) frontmostPID=\(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1)")

        if focusedFirst { return true }

        // Activation can take a few hundred milliseconds. Re-assert focus
        // once while it settles, then treat AX success as a soft success for
        // apps with incomplete focus attributes.
        let s1 = AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        let s2 = AXUIElementSetAttributeValue(app, kAXFocusedWindowAttribute as CFString, window)
        let s3 = AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        let s4 = AXUIElementSetAttributeValue(window, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        let s5 = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        let focusedSecond = waitForFocus(window, pid: pid, attempts: 8)
        debugLog("focus attempt 2: frontmost=\(s1.rawValue) focusedWindow=\(s2.rawValue) main=\(s3.rawValue) focused=\(s4.rawValue) raise=\(s5.rawValue) isFocused=\(focusedSecond) frontmostPID=\(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1)")

        if focusedSecond { return true }

        // Some apps expose neither focus attribute reliably. Treat them as
        // focused when their application did come frontmost and the target
        // window is still present.
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            return false
        }
        let role = string(window, kAXRoleAttribute as CFString)
        return role == (kAXWindowRole as String)
    }

    /// Polls until the application is frontmost and the window reports focus.
    private static func waitForFocus(_ window: AXUIElement, pid: pid_t, attempts: Int = 6) -> Bool {
        for attempt in 0..<attempts {
            if isWindowFocused(window, pid: pid) { return true }
            if attempt + 1 < attempts {
                usleep(30_000)
            }
        }
        return false
    }
}
