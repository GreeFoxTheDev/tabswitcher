import AppKit
import ApplicationServices
import Combine
import CoreGraphics
import Foundation

/// Tracks Accessibility trust and guides the user to grant it.
///
/// macOS has no public notification for Accessibility trust changes, so the
/// status is polled once per second while the app is running.
final class PermissionManager: ObservableObject {
    @Published private(set) var isTrusted: Bool
    @Published private(set) var hasScreenRecording: Bool
    @Published private(set) var hasPrompted = false

    /// Called with (oldValue, newValue) on the main queue whenever trust flips.
    var onChange: ((Bool, Bool) -> Void)?

    private var timer: Timer?
    private var activationObserver: NSObjectProtocol?

    init() {
        isTrusted = AXIsProcessTrusted()
        hasScreenRecording = CGPreflightScreenCaptureAccess()
    }

    deinit {
        timer?.invalidate()
        if let activationObserver {
            NotificationCenter.default.removeObserver(activationObserver)
        }
    }

    func start() {
        timer?.invalidate()
        let pollTimer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        RunLoop.main.add(pollTimer, forMode: .common)
        timer = pollTimer

        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refresh()
        }
    }

    /// Checks the current trust state. When `prompt` is true, macOS registers
    /// the app in the Accessibility list and shows its standard explanation.
    @discardableResult
    func refresh(prompt: Bool = false) -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        let nowTrusted = AXIsProcessTrustedWithOptions(options)
        if prompt { hasPrompted = true }
        if nowTrusted != isTrusted {
            let previous = isTrusted
            isTrusted = nowTrusted
            onChange?(previous, nowTrusted)
        }
        hasScreenRecording = CGPreflightScreenCaptureAccess()
        return nowTrusted
    }

    /// Optional permission used only for the GPU snapshot sliding overlay.
    /// Without it TabSwitcher falls back to live Accessibility window moves.
    func requestScreenRecording() {
        _ = CGRequestScreenCaptureAccess()
        hasScreenRecording = CGPreflightScreenCaptureAccess()
        let candidates = [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ScreenCapture"
        ]
        for string in candidates {
            if let url = URL(string: string), NSWorkspace.shared.open(url) {
                return
            }
        }
    }

    /// Shows the system prompt (first time) and opens the Accessibility pane.
    func requestAccess() {
        refresh(prompt: true)
        openAccessibilitySettings()
    }

    func openAccessibilitySettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility",
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        ]
        for string in candidates {
            if let url = URL(string: string), NSWorkspace.shared.open(url) {
                return
            }
        }
    }
}
