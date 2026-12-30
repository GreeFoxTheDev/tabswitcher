import AppKit
import Carbon
import Combine
import Foundation

/// A customizable global shortcut: virtual key code plus Carbon modifier mask.
struct ShortcutBinding: Codable, Equatable, Sendable {
    let keyCode: UInt32
    let modifiers: UInt32
    let label: String

    var displayLabel: String {
        var result = ""
        if modifiers & UInt32(controlKey) != 0 { result += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { result += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { result += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { result += "⌘" }
        let key = label.trimmingCharacters(in: .whitespacesAndNewlines)
        return result + (key.isEmpty ? "Key \(keyCode)" : key.uppercased())
    }

    static func modifierFlags(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var modifiers: UInt32 = 0
        if flags.contains(.command) { modifiers |= UInt32(cmdKey) }
        if flags.contains(.option) { modifiers |= UInt32(optionKey) }
        if flags.contains(.control) { modifiers |= UInt32(controlKey) }
        if flags.contains(.shift) { modifiers |= UInt32(shiftKey) }
        return modifiers
    }

    static func keyName(for keyCode: UInt16, fallback: String) -> String {
        switch Int(keyCode) {
        case kVK_Space: return "Space"
        case kVK_Return: return "Return"
        case kVK_Tab: return "Tab"
        case kVK_Delete: return "Delete"
        case kVK_ForwardDelete: return "Forward Delete"
        case kVK_Escape: return "Esc"
        case kVK_LeftArrow: return "←"
        case kVK_RightArrow: return "→"
        case kVK_UpArrow: return "↑"
        case kVK_DownArrow: return "↓"
        case kVK_Home: return "Home"
        case kVK_End: return "End"
        case kVK_PageUp: return "Page Up"
        case kVK_PageDown: return "Page Down"
        case kVK_F1: return "F1"
        case kVK_F2: return "F2"
        case kVK_F3: return "F3"
        case kVK_F4: return "F4"
        case kVK_F5: return "F5"
        case kVK_F6: return "F6"
        case kVK_F7: return "F7"
        case kVK_F8: return "F8"
        case kVK_F9: return "F9"
        case kVK_F10: return "F10"
        case kVK_F11: return "F11"
        case kVK_F12: return "F12"
        default:
            let trimmed = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "Key \(keyCode)" : trimmed
        }
    }

    static func defaultLabel(for action: HotKeyAction) -> String {
        switch action {
        case .toggleMode: return "⌥Z"
        case .focusLeft: return "⌥H"
        case .focusRight: return "⌥L"
        case .moveLeft: return "⌥⇧H"
        case .moveRight: return "⌥⇧L"
        case .growWindow: return "⌥⇧="
        case .shrinkWindow: return "⌥⇧-"
        case .cancel: return "Esc"
        }
    }
}

extension HotKeyAction {
    var displayName: String {
        switch self {
        case .toggleMode: return "Toggle management mode"
        case .focusLeft: return "Focus left"
        case .focusRight: return "Focus right"
        case .moveLeft: return "Move left"
        case .moveRight: return "Move right"
        case .growWindow: return "Grow window"
        case .shrinkWindow: return "Shrink window"
        case .cancel: return "Cancel and restore"
        }
    }
}

/// Local key monitor used by the options window to record a replacement
/// shortcut. While recording, key presses are consumed so SwiftUI controls
/// don't react to them.
final class ShortcutRecorderController: ObservableObject {
    @Published private(set) var recordingAction: HotKeyAction?
    var onCapture: ((HotKeyAction, ShortcutBinding) -> Void)?

    private var monitor: Any?

    func begin(_ action: HotKeyAction) {
        recordingAction = action
        if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
                guard let self, let action = self.recordingAction else { return event }
                return self.handle(event, for: action)
            }
        }
    }

    func end() {
        recordingAction = nil
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    private func handle(_ event: NSEvent, for action: HotKeyAction) -> NSEvent? {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // Esc cancels recording so the user can back out without changing it.
        if flags.isEmpty, event.keyCode == UInt16(kVK_Escape) {
            end()
            return nil
        }

        let modifiers = ShortcutBinding.modifierFlags(from: flags)
        if modifiers == 0 {
            // Global plain-key hotkeys would swallow typing everywhere.
            NSSound.beep()
            return nil
        }

        let characters = event.charactersIgnoringModifiers ?? ""
        let label = ShortcutBinding.keyName(for: event.keyCode, fallback: characters)
        let binding = ShortcutBinding(
            keyCode: UInt32(event.keyCode),
            modifiers: modifiers,
            label: label
        )
        onCapture?(action, binding)
        end()
        return nil
    }
}
