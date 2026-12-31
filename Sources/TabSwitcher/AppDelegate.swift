import AppKit
import ApplicationServices
import Darwin
import Foundation
import TabSwitcherWindowKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let permissions = PermissionManager()
    private let modeController = ModeController()

    private var hotKeys: HotKeyManager!
    private var hud: HUDController!
    private var onboarding: OnboardingWindowController!
    private var statusBar: StatusBarController!

    private let preferences = Preferences()
    private var lastToggleTime: TimeInterval = 0
    private var signalSources: [DispatchSourceSignal] = []
    private var recoveryInFlight = false

    // MARK: Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Enforce a single running instance even if the binary is launched
        // directly or an older copy is still running from a previous build.
        if let bundleID = Bundle.main.bundleIdentifier {
            let ownPID = ProcessInfo.processInfo.processIdentifier
            let others = NSRunningApplication
                .runningApplications(withBundleIdentifier: bundleID)
                .filter { $0.processIdentifier != ownPID && !$0.isTerminated }
            if !others.isEmpty {
                NSApp.terminate(nil)
                return
            }
        }

        modeController.resizeAnimationsEnabled = preferences.resizeAnimationsEnabled
        modeController.switchAnimationsEnabled = preferences.switchAnimationsEnabled
        modeController.windowGap = CGFloat(preferences.windowGap)
        preferences.onChange = { [weak self] in
            self?.preferencesChanged()
        }

        hud = HUDController()
        hud.onSelectWindow = { [weak self] windowID in
            self?.modeController.focusWindow(windowID)
        }
        onboarding = OnboardingWindowController(permissions: permissions, preferences: preferences)

        hotKeys = HotKeyManager()
        hotKeys.setCustomBindings(preferences.customShortcuts)
        hotKeys.setEscapeEnabled(preferences.escapeCancelsEnabled)
        hotKeys.onAction = { [weak self] action in
            self?.handleHotKey(action)
        }
        hotKeys.onResolutionChange = { [weak self] _ in
            self?.updateLayoutDescription()
            self?.refreshUI()
        }
        hotKeys.onRegistrationChange = { [weak self] in
            self?.updateLayoutDescription()
            self?.refreshUI()
        }

        statusBar = StatusBarController()
        statusBar.onOpenSetup = { [weak self] in
            self?.showOnboarding(notice: nil)
        }
        statusBar.onToggleHUD = { [weak self] in
            self?.preferences.showHUD.toggle()
        }
        statusBar.onToggleResizeAnimations = { [weak self] in
            self?.preferences.resizeAnimationsEnabled.toggle()
        }
        statusBar.onToggleSwitchAnimations = { [weak self] in
            self?.preferences.switchAnimationsEnabled.toggle()
        }
        statusBar.onToggleEscape = { [weak self] in
            self?.preferences.escapeCancelsEnabled.toggle()
        }
        statusBar.onQuit = {
            NSApp.terminate(nil)
        }

        modeController.onStateChanged = { [weak self] in
            self?.refreshUI()
        }
        modeController.onPermissionRequired = { [weak self] in
            self?.showOnboarding(
                notice: "Accessibility access is required to enter management mode. Enable TabSwitcher in System Settings → Privacy & Security → Accessibility."
            )
        }

        permissions.onChange = { [weak self] previous, current in
            self?.permissionChanged(previous: previous, current: current)
        }
        permissions.start()

        installSignalHandlers()
        updateLayoutDescription()
        hotKeys.start()

        let trusted = permissions.refresh()
        refreshUI()

        if let snapshot = RecoveryStore.load() {
            if trusted {
                recoverPendingSession(snapshot)
            } else {
                onboarding.show(
                    notice: "A previous TabSwitcher session ended unexpectedly. Grant Accessibility access to restore the saved window positions."
                )
                permissions.refresh(prompt: true)
                refreshUI()
            }
        } else {
            onboarding.show()
            if !trusted {
                // Registers the app in the Accessibility list and shows macOS's
                // standard explanation. The user still has to flip the switch in
                // System Settings.
                permissions.refresh(prompt: true)
                refreshUI()
            }
        }
    }

    private func installSignalHandlers() {
        for signalNumber in [SIGTERM, SIGINT, SIGHUP] {
            signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
            source.setEventHandler { [weak self] in
                self?.modeController.restoreForTermination()
                exit(0)
            }
            source.resume()
            signalSources.append(source)
        }
    }

    private func recoverPendingSession(_ snapshot: RecoverySnapshot) {
        guard !recoveryInFlight else { return }
        recoveryInFlight = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = RecoveryRestorer.restore(snapshot)
            DispatchQueue.main.async {
                guard let self else { return }
                self.recoveryInFlight = false
                if result.failed == 0 {
                    RecoveryStore.clear()
                }
                let total = result.restored + result.skipped + result.failed
                var message = "Recovered a previous session: restored \(result.restored) of \(total) window\(total == 1 ? "" : "s")"
                if result.skipped > 0 { message += ", \(result.skipped) skipped" }
                if result.failed > 0 {
                    message += ", \(result.failed) unavailable — will retry on next launch"
                }
                self.modeController.noteRecoveryStatus(message)
                self.onboarding.showRecoveryNotice(message)
                self.refreshUI()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        modeController.restoreForTermination()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Opening the app while it is already running (Spotlight, Finder, `open`)
    /// brings the setup/options window to the front instead of doing nothing.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // If management mode is active, close the settings request silently so
        // the strip is not covered; the menu-bar item still opens it.
        if modeController.isActive || modeController.isEntering {
            return false
        }
        showOnboarding(notice: nil)
        return false
    }

    // MARK: Hotkeys

    private func handleHotKey(_ action: HotKeyAction) {
        switch action {
        case .toggleMode:
            // Guard against a held key or a duplicate press toggling twice.
            let now = ProcessInfo.processInfo.systemUptime
            guard now - lastToggleTime > 0.25 else { return }
            lastToggleTime = now
            handleToggle()

        case .focusLeft:
            guard ensureTrustedForManagementAction() else { return }
            modeController.focusLeft()

        case .focusRight:
            guard ensureTrustedForManagementAction() else { return }
            modeController.focusRight()

        case .moveLeft:
            guard ensureTrustedForManagementAction() else { return }
            modeController.moveLeft()

        case .moveRight:
            guard ensureTrustedForManagementAction() else { return }
            modeController.moveRight()

        case .growWindow:
            guard ensureTrustedForManagementAction() else { return }
            modeController.growActiveWindow()

        case .shrinkWindow:
            guard ensureTrustedForManagementAction() else { return }
            modeController.shrinkActiveWindow()

        case .cancel:
            guard preferences.escapeCancelsEnabled else { return }
            guard ensureTrustedForManagementAction() else { return }
            modeController.cancel()
        }
    }

    private func handleToggle() {
        let wasManaging = modeController.isActive || modeController.isEntering

        guard AXIsProcessTrusted() else {
            // Refresh first so a trust transition is reported once, then make
            // sure an active session cannot continue without permission.
            permissions.refresh()
            if wasManaging {
                modeController.abortForPermissionLoss()
                showOnboarding(
                    notice: "Accessibility access was revoked, so management mode stopped. Windows were left where they were and could not be restored without permission."
                )
            } else {
                // enterMode reports the missing permission.
                modeController.toggleMode()
            }
            return
        }

        if !wasManaging {
            // The setup window may still be open right after the user granted
            // permission. Do not let it cover the strip or keep focus.
            onboarding.dismiss()
        }
        modeController.toggleMode()
    }

    /// H/L/Escape exist only in management mode. If permission was revoked
    /// without the poller noticing yet, stop managing immediately.
    private func ensureTrustedForManagementAction() -> Bool {
        if AXIsProcessTrusted() { return true }
        permissions.refresh()
        modeController.abortForPermissionLoss()
        return false
    }

    // MARK: Permission changes

    private func permissionChanged(previous: Bool, current: Bool) {
        if current {
            onboarding.state.notice = nil
            refreshUI()
            if let snapshot = RecoveryStore.load() {
                recoverPendingSession(snapshot)
            }
            return
        }

        let wasManaging = modeController.isActive || modeController.isEntering
        if wasManaging {
            modeController.abortForPermissionLoss()
        }

        let notice: String
        if wasManaging {
            notice = "Accessibility access was revoked, so management mode stopped. Windows were left where they were and could not be restored without permission."
        } else {
            notice = "Accessibility access was revoked. Enable TabSwitcher again to manage windows."
        }

        // Defer so a hotkey handler or a trust check can finish before the
        // onboarding window becomes key.
        DispatchQueue.main.async { [weak self] in
            self?.showOnboarding(notice: notice)
            self?.refreshUI()
        }
    }

    // MARK: UI coordination

    private func showOnboarding(notice: String?) {
        onboarding.show(notice: notice)
        updateLayoutDescription()
        refreshUI()
    }

    private func preferencesChanged() {
        modeController.resizeAnimationsEnabled = preferences.resizeAnimationsEnabled
        modeController.switchAnimationsEnabled = preferences.switchAnimationsEnabled
        modeController.windowGap = CGFloat(preferences.windowGap)
        hotKeys?.setCustomBindings(preferences.customShortcuts)
        hotKeys?.setEscapeEnabled(preferences.escapeCancelsEnabled)
        refreshUI()
    }

    private func updateLayoutDescription() {
        let resolution = hotKeys.resolution
        var description: String
        if resolution.usedQWERTYFallback {
            let missing = resolution.missingLetters.map { String($0).uppercased() }.joined(separator: ", ")
            description = "The active layout “\(resolution.layoutName)” has no plain Latin \(missing) key, so QWERTY key positions are used for those shortcuts."
        } else {
            description = "Active layout: \(resolution.layoutName). Shortcuts use the keys printed Z, H and L on that layout."
        }

        if !hotKeys.failedActions.isEmpty {
            let names = hotKeys.failedActions
                .sorted { $0.rawValue < $1.rawValue }
                .map { hotKeys.displayLabel(for: $0) }
                .joined(separator: ", ")
            description += " Could not register \(names); another app may already own \(hotKeys.failedActions.count == 1 ? "it" : "them")."
        }

        onboarding.setLayoutDescription(description)
    }

    /// Menu shortcut summary using the effective bindings (including any user
    /// overrides), so the menu never advertises stale defaults.
    private func shortcutSummaryText() -> String {
        func label(_ action: HotKeyAction) -> String {
            hotKeys?.displayLabel(for: action) ?? ShortcutBinding.defaultLabel(for: action)
        }
        var parts = [
            "\(label(.toggleMode)) Toggle",
            "\(label(.focusLeft))/\(label(.focusRight)) Focus",
            "\(label(.moveLeft))/\(label(.moveRight)) Move",
            "\(label(.growWindow))/\(label(.shrinkWindow)) Resize"
        ]
        if preferences.escapeCancelsEnabled || preferences.customShortcuts[.cancel] != nil {
            parts.append("\(label(.cancel)) Cancel")
        }
        return parts.joined(separator: "  ·  ")
    }

    private func refreshUI() {
        guard let statusBar else { return }

        statusBar.update(
            statusText: modeController.statusText,
            modeActive: modeController.isActive,
            showHUD: preferences.showHUD,
            resizeAnimationsEnabled: preferences.resizeAnimationsEnabled,
            switchAnimationsEnabled: preferences.switchAnimationsEnabled,
            escapeCancelsEnabled: preferences.escapeCancelsEnabled,
            shortcutSummary: shortcutSummaryText()
        )

        // Management-only hotkeys (H/L, Shift+H/L, Escape) are registered
        // only while management mode is active and on its own desktop Space.
        // While paused in a full-screen/other Space they are unregistered so
        // Escape and typing pass through to that app (for example Esc exits
        // full-screen instead of cancelling TabSwitcher).
        hotKeys?.setManagementEnabled(modeController.isActive && !modeController.isSpacePaused)

        if preferences.showHUD, modeController.isActive,
           !modeController.isSpacePaused {
            hud.update(
                items: modeController.hudItems,
                screen: modeController.sessionScreen,
                dockBehavior: preferences.hudDockBehavior,
                opacity: preferences.hudOpacity,
                showsGlassRim: preferences.hudGlassRimEnabled
            )
        } else {
            hud.hide()
        }
    }
}
