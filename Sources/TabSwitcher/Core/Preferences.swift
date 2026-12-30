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
    static let animationsKey = "animationsEnabled"
    static let resizeAnimationsKey = "resizeAnimationsEnabled"
    static let crossfadeMillisecondsKey = "animationCrossfadeMilliseconds"
    static let showHUDKey = "showHUD"
    static let hudDockBehaviorKey = "hudDockBehavior"
    static let escapeCancelsKey = "escapeCancelsEnabled"
    static let customShortcutsKey = "customShortcuts"
    static let windowGapKey = "windowGap"
    static let slideSpeedKey = "slideSpeed"

    /// Whether window transitions slide. Default is on.
    @Published var animationsEnabled: Bool {
        didSet {
            guard oldValue != animationsEnabled else { return }
            defaults.set(animationsEnabled, forKey: Self.animationsKey)
            onChange?()
        }
    }

    /// Duration in milliseconds of the snapshot-overlay cross-fade after real
    /// windows/focus commit. Clamped to 100...300 ms; default 120 ms.
    @Published var animationCrossfadeMilliseconds: Double {
        didSet {
            let clamped = min(max(animationCrossfadeMilliseconds, 100), 300)
            if clamped != animationCrossfadeMilliseconds {
                animationCrossfadeMilliseconds = clamped
                return
            }
            guard oldValue != animationCrossfadeMilliseconds else { return }
            defaults.set(animationCrossfadeMilliseconds, forKey: Self.crossfadeMillisecondsKey)
            onChange?()
        }
    }

    /// Whether keyboard/mouse resizing animates the active window and the
    /// neighbours shifting around it. Default is on.
    @Published var resizeAnimationsEnabled: Bool {
        didSet {
            guard oldValue != resizeAnimationsEnabled else { return }
            defaults.set(resizeAnimationsEnabled, forKey: Self.resizeAnimationsKey)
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

    /// Multiplier for the slide animation speed (0.5x slower ... 2.0x faster).
    /// Default 1.0.
    @Published var slideSpeed: Double {
        didSet {
            let clamped = min(max(slideSpeed, 0.5), 2.0)
            if clamped != slideSpeed {
                slideSpeed = clamped
                return
            }
            guard oldValue != slideSpeed else { return }
            defaults.set(slideSpeed, forKey: Self.slideSpeedKey)
            onChange?()
        }
    }


    private let defaults: UserDefaults
    /// Called after a preference was changed and persisted.
    var onChange: (() -> Void)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if defaults.object(forKey: Self.animationsKey) != nil {
            animationsEnabled = defaults.bool(forKey: Self.animationsKey)
        } else {
            animationsEnabled = true
        }
        if defaults.object(forKey: Self.resizeAnimationsKey) != nil {
            resizeAnimationsEnabled = defaults.bool(forKey: Self.resizeAnimationsKey)
        } else {
            resizeAnimationsEnabled = true
        }
        if defaults.object(forKey: Self.crossfadeMillisecondsKey) != nil {
            animationCrossfadeMilliseconds = min(
                max(defaults.double(forKey: Self.crossfadeMillisecondsKey), 100),
                300
            )
        } else {
            animationCrossfadeMilliseconds = 120
        }
        showHUD = defaults.bool(forKey: Self.showHUDKey)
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
        if defaults.object(forKey: Self.slideSpeedKey) != nil {
            slideSpeed = min(max(defaults.double(forKey: Self.slideSpeedKey), 0.5), 2.0)
        } else {
            slideSpeed = 1.0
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
