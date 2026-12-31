import AppKit
import ApplicationServices
import CoreGraphics
import TabSwitcherCore

/// One eligible, currently on-screen window.
public struct WindowInfo {
    public let id: WindowID
    public let pid: pid_t
    public let appName: String
    public let bundleIdentifier: String?
    public let title: String
    public let axElement: AXUIElement
    public let frame: CGRect
    public var isFocused: Bool

    public init(
        id: WindowID,
        pid: pid_t,
        appName: String,
        title: String,
        axElement: AXUIElement,
        frame: CGRect,
        isFocused: Bool,
        bundleIdentifier: String? = nil
    ) {
        self.id = id
        self.pid = pid
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.title = title
        self.axElement = axElement
        self.frame = frame
        self.isFocused = isFocused
    }
}

/// Everything focus-related captured by a scan. `focusedAX` may refer to an
/// ineligible window (for example a dialog); that reference is kept so Escape
/// can try to restore focus to it later.
public struct FocusSnapshot {
    public let frontmostPID: pid_t?
    public let frontmostBundleIdentifier: String?
    public let focusedWindowID: WindowID?
    public let focusedAX: AXUIElement?

    public init(
        frontmostPID: pid_t?,
        frontmostBundleIdentifier: String?,
        focusedWindowID: WindowID?,
        focusedAX: AXUIElement?
    ) {
        self.frontmostPID = frontmostPID
        self.frontmostBundleIdentifier = frontmostBundleIdentifier
        self.focusedWindowID = focusedWindowID
        self.focusedAX = focusedAX
    }

    public static let empty = FocusSnapshot(
        frontmostPID: nil,
        frontmostBundleIdentifier: nil,
        focusedWindowID: nil,
        focusedAX: nil
    )
}

public struct ScanResult {
    public let windows: [WindowInfo]
    public let focus: FocusSnapshot
    /// True when the active Space is a full-screen app Space. Full-screen
    /// windows are deliberately excluded from `windows`; management mode uses
    /// this to pause and preserve the desktop strip state instead of dropping
    /// its windows when the active Space temporarily changes.
    public let isFullScreenSpace: Bool
    /// All layer-0 window identities that currently exist, including windows
    /// on other Spaces and minimized windows. Used to tell a Space switch apart
    /// from a window actually closing.
    public let existingWindowIDs: Set<WindowID>
    /// Processes whose Accessibility window list could not be read reliably
    /// this scan (timeout, app busy, partially failed element reads). Windows
    /// of these processes must be treated as "unknown", not as moved to another
    /// Space or closed: a single slow AX response must never reflow the strip.
    public let unknownPIDs: Set<pid_t>

    public init(
        windows: [WindowInfo],
        focus: FocusSnapshot,
        isFullScreenSpace: Bool = false,
        existingWindowIDs: Set<WindowID> = [],
        unknownPIDs: Set<pid_t> = []
    ) {
        self.windows = windows
        self.focus = focus
        self.isFullScreenSpace = isFullScreenSpace
        self.existingWindowIDs = existingWindowIDs
        self.unknownPIDs = unknownPIDs
    }
}

/// Enumerates standard windows on the primary display and current Space.
///
/// This class is **not** thread-safe: create it and call `scan` exclusively
/// from the scanner queue.
public final class WindowScanner {
    public init() {}

    private struct CGWindow {
        let id: CGWindowID
        let pid: pid_t
        let frame: CGRect
        let title: String?
    }

    private struct AXCandidate {
        let element: AXUIElement
        let title: String
        let frame: CGRect
    }

    /// AX element for each window bound in the previous scan. Bindings are kept
    /// while the window is still present so moves in progress cannot confuse
    /// the geometric matcher.
    private var bindings: [WindowID: AXUIElement] = [:]

    /// Clears all remembered AX/CG bindings. Call before a new session.
    public func reset() {
        bindings.removeAll()
    }

    public func scan(primaryFullFrame: CGRect) -> ScanResult {
        guard AXIsProcessTrusted() else {
            return ScanResult(windows: [], focus: .empty)
        }

        let (cgByPID, existingWindowIDs) = currentCGWindows(on: primaryFullFrame)
        var nextBindings: [WindowID: AXUIElement] = [:]
        var collected: [(info: WindowInfo, element: AXUIElement)] = []
        var unknownPIDs = Set<pid_t>()
        // Fallback full-screen detection from CG frames in case an app's
        // full-screen window is not exposed as a standard AX window.
        var foundFullScreenWindow = cgByPID.values.contains { cgWindows in
            cgWindows.contains {
                DisplayGeometry.coversFullScreen($0.frame, fullFrame: primaryFullFrame)
            }
        }

        for pid in cgByPID.keys.sorted() {
            guard let cgWindows = cgByPID[pid], !cgWindows.isEmpty else { continue }
            guard let application = NSRunningApplication(processIdentifier: pid),
                  !application.isTerminated else { continue }

            let appName = application.localizedName ?? "Unknown Application"
            let bundleIdentifier = application.bundleIdentifier
            let appElement = AXBridge.application(pid)

            guard let rawWindows = AXBridge.children(
                appElement,
                kAXWindowsAttribute as CFString
            ) else {
                // AX timed out or the app is busy. Do not treat its windows as
                // gone/on another Space for this scan.
                unknownPIDs.insert(pid)
                continue
            }

            var elementReadFailed = false
            let candidates = rawWindows.compactMap {
                candidate(from: $0, readFailed: &elementReadFailed)
            }
            if elementReadFailed {
                // Some elements could not be read (AX timeout). The app's
                // windows are only partially known this scan.
                unknownPIDs.insert(pid)
            }
            guard !candidates.isEmpty else { continue }

            // Keep previous bindings whose CG window still exists and whose AX
            // element is still among the eligible windows of this process.
            var prior: [Int: Int] = [:]
            var usedCG = Set<Int>()
            for (axIndex, candidate) in candidates.enumerated() {
                for (windowID, boundElement) in bindings where windowID.pid == pid {
                    guard CFEqual(boundElement, candidate.element),
                          let cgIndex = cgWindows.firstIndex(where: { $0.id == windowID.cgWindowID }),
                          !usedCG.contains(cgIndex) else { continue }
                    prior[axIndex] = cgIndex
                    usedCG.insert(cgIndex)
                    break
                }
            }

            let matches = WindowMatcher.match(
                ax: candidates.map { MatchableWindow(frame: $0.frame, title: $0.title) },
                cg: cgWindows.map { MatchableWindow(frame: $0.frame, title: $0.title) },
                prior: prior
            )

            for match in matches {
                let candidate = candidates[match.axIndex]
                let cgWindow = cgWindows[match.cgIndex]

                // Full-screen windows live on their own Space. In the active
                // Space they are recognizable by covering the whole display,
                // including the menu-bar strip. This intentionally avoids the
                // non-public AXFullScreen attribute.
                if DisplayGeometry.coversFullScreen(candidate.frame, fullFrame: primaryFullFrame) {
                    foundFullScreenWindow = true
                    continue
                }

                let windowID = WindowID(pid: pid, cgWindowID: cgWindow.id)
                nextBindings[windowID] = candidate.element
                collected.append((
                    WindowInfo(
                        id: windowID,
                        pid: pid,
                        appName: appName,
                        title: candidate.title,
                        axElement: candidate.element,
                        frame: candidate.frame,
                        isFocused: false,
                        bundleIdentifier: bundleIdentifier
                    ),
                    candidate.element
                ))
            }
        }

        bindings = nextBindings

        let focus = captureFocus(eligible: collected)

        let windows = collected.map { entry -> WindowInfo in
            var info = entry.info
            if let focusedID = focus.focusedWindowID {
                info.isFocused = info.id == focusedID
            } else if let focusedAX = focus.focusedAX {
                info.isFocused = CFEqual(entry.element, focusedAX)
            }
            return info
        }

        return ScanResult(
            windows: windows,
            focus: focus,
            isFullScreenSpace: foundFullScreenWindow,
            existingWindowIDs: existingWindowIDs,
            unknownPIDs: unknownPIDs
        )
    }

    // MARK: Core Graphics

    /// Enumerates CG windows once: on-screen movable candidates grouped by
    /// PID, plus every layer-0 window identity that currently exists (including
    /// other Spaces and minimized windows). The identities are used to tell a
    /// Space switch apart from a window actually closing.
    private func currentCGWindows(
        on primaryFullFrame: CGRect
    ) -> (byPID: [pid_t: [CGWindow]], existingIDs: Set<WindowID>) {
        guard let rawList = CGWindowListCopyWindowInfo(
            [.optionAll, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return ([:], [])
        }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        var result: [pid_t: [CGWindow]] = [:]
        var ids = Set<WindowID>()

        for entry in rawList {
            guard let pidNumber = entry[kCGWindowOwnerPID as String] as? NSNumber else { continue }
            let pid = pid_t(pidNumber.int32Value)
            guard pid != ownPID else { continue }

            guard let layerNumber = entry[kCGWindowLayer as String] as? NSNumber,
                  layerNumber.intValue == 0 else { continue }
            guard let idNumber = entry[kCGWindowNumber as String] as? NSNumber else { continue }
            let cgWindowID = CGWindowID(idNumber.uint32Value)
            ids.insert(WindowID(pid: pid, cgWindowID: cgWindowID))

            // Only on-screen, opaque, reasonably large windows intersecting the
            // primary display are tiling candidates. `optionAll` lists windows
            // from every Space; `kCGWindowIsOnscreen` restricts to the active one.
            if let onScreen = entry[kCGWindowIsOnscreen as String] as? NSNumber,
               !onScreen.boolValue {
                continue
            }

            guard let alphaNumber = entry[kCGWindowAlpha as String] as? NSNumber,
                  alphaNumber.doubleValue > 0.01 else { continue }

            guard let boundsDictionary = entry[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: boundsDictionary) else {
                continue
            }

            guard frame.width >= 60, frame.height >= 60, frame.intersects(primaryFullFrame) else {
                continue
            }

            let window = CGWindow(
                id: cgWindowID,
                pid: pid,
                frame: frame,
                title: entry[kCGWindowName as String] as? String
            )
            // CGWindowList order (front to back) is preserved by appending.
            result[pid, default: []].append(window)
        }

        return (result, ids)
    }

    // MARK: Accessibility

    private func candidate(from element: AXUIElement, readFailed: inout Bool) -> AXCandidate? {
        guard AXBridge.string(element, kAXRoleAttribute as CFString) == (kAXWindowRole as String) else {
            return nil
        }

        // Only regular document-style windows are movable/resizable and stable
        // enough to tile. Dialogs, system dialogs, sheets and floating panels
        // are deliberately excluded.
        guard AXBridge.string(element, kAXSubroleAttribute as CFString) ==
                (kAXStandardWindowSubrole as String) else {
            return nil
        }

        if AXBridge.bool(element, kAXMinimizedAttribute as CFString) == true { return nil }
        if AXBridge.bool(element, kAXModalAttribute as CFString) == true { return nil }

        // Standard tiled windows must be movable and resizable. Non-resizable
        // panels/popups/utility windows stay as overlays instead of joining
        // the strip as new windows.
        guard AXBridge.isSettable(element, kAXPositionAttribute as CFString),
              AXBridge.isSettable(element, kAXSizeAttribute as CFString) else {
            return nil
        }
        guard let frame = AXBridge.frame(element) else {
            // The window looked eligible but its frame could not be read
            // (typically an AX timeout on a busy app): inconclusive, not gone.
            readFailed = true
            return nil
        }

        let title = AXBridge.string(element, kAXTitleAttribute as CFString) ?? ""
        return AXCandidate(element: element, title: title, frame: frame)
    }

    private func captureFocus(
        eligible: [(info: WindowInfo, element: AXUIElement)]
    ) -> FocusSnapshot {
        let frontmost = NSWorkspace.shared.frontmostApplication
        let frontPID = frontmost?.processIdentifier
        let bundleID = frontmost?.bundleIdentifier

        var focusedAX: AXUIElement?
        if let frontPID {
            focusedAX = AXBridge.focusedWindow(pid: frontPID)
        }
        if focusedAX == nil {
            focusedAX = AXBridge.focusedWindowFromSystem()
        }

        var focusedWindowID: WindowID?
        if let focusedAX {
            if let match = eligible.first(where: { CFEqual($0.element, focusedAX) }) {
                focusedWindowID = match.info.id
            }
        } else if let frontPID {
            // Fallback for apps that expose focus only on the window itself.
            let focusedCandidates = eligible.filter {
                $0.info.pid == frontPID &&
                (AXBridge.bool($0.element, kAXFocusedAttribute as CFString) == true ||
                 AXBridge.bool($0.element, kAXMainAttribute as CFString) == true)
            }
            if focusedCandidates.count == 1 {
                focusedWindowID = focusedCandidates[0].info.id
                focusedAX = focusedCandidates[0].element
            }
        }

        return FocusSnapshot(
            frontmostPID: frontPID,
            frontmostBundleIdentifier: bundleID,
            focusedWindowID: focusedWindowID,
            focusedAX: focusedAX
        )
    }

}
