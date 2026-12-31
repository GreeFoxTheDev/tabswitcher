import Combine
import Foundation

/// What the optional bottom HUD should do while the macOS Dock is visible.
enum HUDDockBehavior: String, CaseIterable, Identifiable {
    /// Hide the HUD whenever the Dock is shown (default).
    case hide
    /// Keep the HUD visible, shifted up above the Dock.
    case moveUp

    var id: String { rawValue }

    var title: String {
        switch self {
        case .hide:
            return "Hide the bottom bar switcher"
        case .moveUp:
            return "Move the bottom bar switcher up with the Dock"
        }
    }
}

/// User preferences shared between the menu-bar menu and the settings window.
/// Values are stored in `UserDefaults` and changes are forwarded immediately.
final class Preferences: ObservableObject {
    static let resizeAnimationsKey = "resizeAnimationsEnabled"
    static let switchAnimationsKey = "switchAnimationsEnabled"
    static let showHUDKey = "showHUD"
    static let hudOpacityKey = "hudOpacity"
    static let hudGlassRimKey = "hudGlassRimEnabled"
    static let hudDockBehaviorKey = "hudDockBehavior"
    static let escapeCancelsKey = "escapeCancelsEnabled"
    static let customShortcutsKey = "customShortcuts"
    static let windowGapKey = "windowGap"

    /// Whether keyboard/mouse resizing animates the active window and the
    /// neighbours shifting around it. Default is on.
    @Published var resizeAnimationsEnabled: Bool {
        didSet {
            guard oldValue != resizeAnimationsEnabled else { return }
            defaults.set(resizeAnimationsEnabled, forKey: Self.resizeAnimationsKey)
            onChange?()
        }
    }

    /// Whether switching/reordering windows animates the strip moving to the
    /// new selection (⌥H/L, HUD clicks, Cmd+Tab). Default is on.
    @Published var switchAnimationsEnabled: Bool {
        didSet {
            guard oldValue != switchAnimationsEnabled else { return }
            defaults.set(switchAnimationsEnabled, forKey: Self.switchAnimationsKey)
            onChange?()
        }
    }

    /// Whether the optional non-activating HUD panel is shown in mode.
    /// Default is off.
    @Published var showHUD: Bool {
        didSet {
            guard oldValue != showHUD else { return }
            defaults.set(showHUD, forKey: Self.showHUDKey)
            onChange?()
        }
    }

    /// Opacity of the window HUD, clamped to 0.2...1.0. Default 0.7 (70%).
    @Published var hudOpacity: Double {
        didSet {
            let clamped = min(max(hudOpacity, Self.minHUDOpacity), 1.0)
            if clamped != hudOpacity {
                hudOpacity = clamped
                return
            }
            guard oldValue != hudOpacity else { return }
            defaults.set(hudOpacity, forKey: Self.hudOpacityKey)
            onChange?()
        }
    }

    static let minHUDOpacity = 0.2
    static let defaultHUDOpacity = 0.7

    /// Whether the HUD pill draws the optional glass rim highlight. Off by default.
    @Published var hudGlassRimEnabled: Bool {
        didSet {
            guard oldValue != hudGlassRimEnabled else { return }
            defaults.set(hudGlassRimEnabled, forKey: Self.hudGlassRimKey)
            onChange?()
        }
    }

    /// What the HUD does while the Dock is visible/active. Default is to hide.
    @Published var hudDockBehavior: HUDDockBehavior {
        didSet {
            guard oldValue != hudDockBehavior else { return }
            defaults.set(hudDockBehavior.rawValue, forKey: Self.hudDockBehaviorKey)
            onChange?()
        }
    }

    /// Whether Escape cancels management mode and restores the saved frames.
    /// Default is off: Option+Z alone toggles management mode on and off.
    @Published var escapeCancelsEnabled: Bool {
        didSet {
            guard oldValue != escapeCancelsEnabled else { return }
            defaults.set(escapeCancelsEnabled, forKey: Self.escapeCancelsKey)
            onChange?()
        }
    }

    /// User overrides for the global shortcuts. Missing actions use their
    /// layout-aware defaults.
    @Published var customShortcuts: [HotKeyAction: ShortcutBinding] {
        didSet {
            guard oldValue != customShortcuts else { return }
            let encoded = Dictionary(
                uniqueKeysWithValues: customShortcuts.map {
                    (String($0.key.rawValue), $0.value)
                }
            )
            if let data = try? JSONEncoder().encode(encoded) {
                defaults.set(data, forKey: Self.customShortcutsKey)
            }
            onChange?()
        }
    }

    /// Gap in pixels between neighbouring managed windows, clamped to 0...120.
    /// Default 12; 0 means flush edge-to-edge.
    @Published var windowGap: Double {
        didSet {
            let clamped = min(max(windowGap, 0), 120)
            if clamped != windowGap {
                windowGap = clamped
                return
            }
            guard oldValue != windowGap else { return }
            defaults.set(windowGap, forKey: Self.windowGapKey)
            onChange?()
        }
    }


    private let defaults: UserDefaults
    /// Called after a preference was changed and persisted.
    var onChange: (() -> Void)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if defaults.object(forKey: Self.resizeAnimationsKey) != nil {
            resizeAnimationsEnabled = defaults.bool(forKey: Self.resizeAnimationsKey)
        } else {
            resizeAnimationsEnabled = true
        }
        if defaults.object(forKey: Self.switchAnimationsKey) != nil {
            switchAnimationsEnabled = defaults.bool(forKey: Self.switchAnimationsKey)
        } else {
            switchAnimationsEnabled = true
        }
        showHUD = defaults.bool(forKey: Self.showHUDKey)
        if defaults.object(forKey: Self.hudOpacityKey) != nil {
            hudOpacity = min(
                max(defaults.double(forKey: Self.hudOpacityKey), Self.minHUDOpacity),
                1.0
            )
        } else {
            hudOpacity = Self.defaultHUDOpacity
        }
        hudGlassRimEnabled = defaults.bool(forKey: Self.hudGlassRimKey)
        if let raw = defaults.string(forKey: Self.hudDockBehaviorKey),
           let behavior = HUDDockBehavior(rawValue: raw) {
            hudDockBehavior = behavior
        } else {
            hudDockBehavior = .hide
        }
        escapeCancelsEnabled = defaults.bool(forKey: Self.escapeCancelsKey)
        if defaults.object(forKey: Self.windowGapKey) != nil {
            windowGap = min(max(defaults.double(forKey: Self.windowGapKey), 0), 120)
        } else {
            windowGap = 12
        }
        var loadedShortcuts: [HotKeyAction: ShortcutBinding] = [:]
        if let data = defaults.data(forKey: Self.customShortcutsKey),
           let decoded = try? JSONDecoder().decode([String: ShortcutBinding].self, from: data) {
            for (raw, binding) in decoded {
                if let action = HotKeyAction(rawValue: UInt32(raw) ?? 0) {
                    loadedShortcuts[action] = binding
                }
            }
        }
        customShortcuts = loadedShortcuts
    }

    func setShortcut(_ binding: ShortcutBinding, for action: HotKeyAction) {
        customShortcuts[action] = binding
    }

    func resetShortcut(_ action: HotKeyAction) {
        customShortcuts.removeValue(forKey: action)
    }

    func resetAllShortcuts() {
        customShortcuts.removeAll()
    }

    func shortcutLabel(for action: HotKeyAction) -> String {
        customShortcuts[action]?.displayLabel ?? ShortcutBinding.defaultLabel(for: action)
    }
}
