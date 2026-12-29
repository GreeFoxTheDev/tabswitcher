import AppKit
import SwiftUI

final class OnboardingState: ObservableObject {
    @Published var notice: String?
    @Published var layoutDescription: String = ""
}

struct OnboardingView: View {
    @ObservedObject var permissions: PermissionManager
    @ObservedObject var state: OnboardingState
    @ObservedObject var preferences: Preferences
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var trusted: Bool { permissions.isTrusted }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "rectangle.split.2x1")
                    .font(.system(size: 30, weight: .regular))
                    .frame(width: 52, height: 52)
                    .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                    .foregroundStyle(Color.accentColor)

                VStack(alignment: .leading, spacing: 4) {
                    Text("TabSwitcher")
                        .font(.system(size: 24, weight: .semibold))
                    Text("A keyboard-driven horizontal window strip for macOS.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }

            statusPill

            if let notice = state.notice {
                Label(notice, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("Animate window transitions", isOn: $preferences.animationsEnabled)
                        .toggleStyle(.switch)
                    Text("Windows slide smoothly when focusing, reordering, or when windows are added or removed. Cancelling with Esc is always instant.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Toggle("Escape cancels management mode", isOn: $preferences.escapeCancelsEnabled)
                        .toggleStyle(.switch)
                    Text("Off by default: Option+Z alone toggles management mode on and off. When on, Esc cancels management and restores the previous window positions and focus.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Toggle("Animate window resizing", isOn: $preferences.resizeAnimationsEnabled)
                        .toggleStyle(.switch)
                    Text("Windows and their neighbours resize and shift smoothly when using ⌥⇧= / ⌥⇧- or dragging a window edge with the mouse.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Animation crossfade")
                                .font(.callout)
                            Spacer(minLength: 0)
                            Text("\(Int(preferences.animationCrossfadeMilliseconds.rounded())) ms")
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(
                            value: $preferences.animationCrossfadeMilliseconds,
                            in: 100...300,
                            step: 10
                        )
                        Text("How long the snapshot overlay cross-fades into the real committed windows after a slide, smoothing contrast and shadow changes.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, 2)

                    if reduceMotion {
                        Label("Reduce Motion is enabled in macOS, so transitions and resizing will stay instant until it is turned off.", systemImage: "figure.walk.motion")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Divider()

                    Toggle("Show window HUD", isOn: $preferences.showHUD)
                        .toggleStyle(.switch)
                    Text("Shows an optional click-through panel listing the windows in strip order while managing. It stays compact with icons only and expands to show window titles while the pointer is over it; click a tab to focus that window. No overlay is ever drawn over the windows themselves.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    VStack(alignment: .leading, spacing: 5) {
                        Text("When the Dock is active:")
                            .font(.callout)
                            .fontWeight(.medium)
                        Picker("When the Dock is active", selection: $preferences.hudDockBehavior) {
                            ForEach(HUDDockBehavior.allCases) { behavior in
                                Text(behavior.title).tag(behavior)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.radioGroup)
                        Text("Applies while the Dock is visible or slides into view, including an auto-hidden Dock.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, 2)

                    Divider()

                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: permissions.hasScreenRecording
                            ? "checkmark.circle.fill"
                            : "info.circle")
                            .foregroundStyle(permissions.hasScreenRecording ? .green : .orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(permissions.hasScreenRecording
                                ? "Smooth snapshot sliding is enabled"
                                : "Smooth snapshot sliding needs Screen Recording")
                                .font(.callout)
                                .fontWeight(.medium)
                            Text("Sideways slides use cached thumbnails on a GPU overlay. Without Screen Recording, TabSwitcher falls back to moving real windows over Accessibility.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                        if !permissions.hasScreenRecording {
                            Button("Enable…") {
                                permissions.requestScreenRecording()
                            }
                        }
                    }
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    if trusted {
                        Label("Accessibility access is granted. You can close this window and start using the shortcuts.", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text("TabSwitcher needs Accessibility access to read window titles and positions and to move and focus other apps' windows. It does not need Screen Recording, Full Disk Access, or any private API.")
                            .fixedSize(horizontal: false, vertical: true)

                        VStack(alignment: .leading, spacing: 7) {
                            instruction(1, "Click “Request Access” below. macOS will add TabSwitcher to the Accessibility list.")
                            instruction(2, "In System Settings → Privacy & Security → Accessibility, turn TabSwitcher on.")
                            instruction(3, "Return here. This screen updates automatically; if it does not, use “Recheck” or relaunch the app.")
                        }
                    }
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack(spacing: 10) {
                if trusted {
                    Button("Close") {
                        NSApp.keyWindow?.performClose(nil)
                    }
                    .keyboardShortcut(.defaultAction)
                } else {
                    Button("Request Access") {
                        permissions.requestAccess()
                    }
                    .keyboardShortcut(.defaultAction)
                }

                Button("Open System Settings") {
                    permissions.openAccessibilitySettings()
                }

                Button("Recheck") {
                    permissions.refresh()
                }

                Spacer(minLength: 0)
            }

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                Text("Shortcuts")
                    .font(.headline)

                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 7) {
                    shortcutRow("⌥ Z", "Enter management mode; exit restores every window to its previous position and keeps the selected window focused")
                    shortcutRow("⌥ H  /  ⌥ L", "Focus the window to the left / right (wraps at the ends)")
                    shortcutRow("⌥ ⇧ H  /  ⌥ ⇧ L", "Move the focused window left / right (stops at the ends)")
                    shortcutRow("⌥ ⇧ =  /  ⌥ ⇧ -", "Widen / narrow the focused window; neighbours keep their sizes and shift around it")
                    shortcutRow("Mouse drag", "Drag any managed window's edge (including at screen edges) to resize it; neighbours stay glued and reflow around it")
                    shortcutRow("Esc (optional)", "When Escape cancels management mode is enabled: cancel and restore the previous window positions and focus")
                }
                .font(.callout)

                Text("H / L / Z follow the printed letter on the current keyboard layout. H/L and Shift+H/L are active only in management mode. Escape is not captured unless the Escape setting is turned on.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if !state.layoutDescription.isEmpty {
                    Text(state.layoutDescription)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
            .padding(26)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .frame(width: 580, height: 640)
    }

    private var statusPill: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(trusted ? Color.green : Color.orange)
                .frame(width: 9, height: 9)
            Text(trusted ? "Accessibility access granted" : "Accessibility access required")
                .font(.system(size: 13, weight: .semibold))
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            (trusted ? Color.green : Color.orange).opacity(0.11),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
    }

    private func instruction(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(number).")
                .fontWeight(.semibold)
                .monospacedDigit()
                .frame(width: 16, alignment: .trailing)
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func shortcutRow(_ keys: String, _ description: String) -> some View {
        GridRow {
            Text(keys)
                .font(.system(.callout, design: .monospaced, weight: .semibold))
                .frame(minWidth: 128, alignment: .leading)
            Text(description)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

final class OnboardingWindowController {
    let state = OnboardingState()
    private let permissions: PermissionManager
    private let window: NSWindow

    init(permissions: PermissionManager, preferences: Preferences) {
        self.permissions = permissions

        let content = OnboardingView(permissions: permissions, state: state, preferences: preferences)
        let hostingView = NSHostingView(rootView: content)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 580, height: 640),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "TabSwitcher"
        window.contentView = hostingView
        window.isReleasedWhenClosed = false
        window.center()
        window.setFrameAutosaveName("TabSwitcherOnboardingWindow")
        self.window = window
    }

    var isVisible: Bool {
        window.isVisible
    }

    func show(notice: String? = nil) {
        state.notice = notice
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        // Also bring the window forward when the app is an accessory process
        // reopened from Spotlight/Finder while another app is frontmost.
        window.orderFrontRegardless()
    }

    func setLayoutDescription(_ text: String) {
        state.layoutDescription = text
    }

    /// Hides the setup window when entering management mode so it cannot keep
    /// keyboard focus or cover the strip. The menu-bar item can reopen it.
    func dismiss() {
        if window.isVisible {
            window.orderOut(nil)
            // Return activation to the previously active application so the
            // carousel starts from the user's real working window.
            NSApp.deactivate()
        }
    }
}
