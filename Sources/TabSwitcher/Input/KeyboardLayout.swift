import Carbon
import Foundation

/// The result of translating the printed letters Z/H/L into virtual keycodes
/// for the currently selected keyboard layout.
struct KeycodeResolution {
    let keycodes: [Character: CGKeyCode]
    let layoutName: String
    let usedQWERTYFallback: Bool
    let missingLetters: [Character]
}

/// Resolves printed letters to Carbon virtual keycodes using the active
/// keyboard layout. Carbon hotkeys are registered by keycode, so this lookup is
/// what makes Dvorak, Colemak, AZERTY and similar layouts behave according to
/// the letter printed on the key.
enum KeyboardLayoutResolver {
    private static let letters: [Character] = ["z", "h", "l"]
    /// Keys printed `=` and `-` are used with Option+Shift for resizing.
    private static let resizeSymbols: [Character] = ["=", "-"]

    /// QWERTY physical positions, used only as documented fallbacks when the
    /// active layout has no plain Latin letter for one of the shortcuts.
    private static let qwertyFallback: [Character: CGKeyCode] = [
        "z": CGKeyCode(kVK_ANSI_Z),
        "h": CGKeyCode(kVK_ANSI_H),
        "l": CGKeyCode(kVK_ANSI_L)
    ]

    /// QWERTY positions for the resize symbols. These never block the layout
    /// from being reported as fully resolved; they are a silent fallback.
    private static let qwertySymbolFallback: [Character: CGKeyCode] = [
        "=": CGKeyCode(kVK_ANSI_Equal),
        "-": CGKeyCode(kVK_ANSI_Minus)
    ]

    static func resolve() -> KeycodeResolution {
        var resolved: [Character: CGKeyCode] = [:]
        var layoutName = "Current keyboard layout"
        var layoutData: Data?

        if let source = currentLayoutSource() {
            layoutName = localizedName(of: source) ?? layoutName
            layoutData = unicodeLayoutData(of: source)
        }

        if layoutData == nil, let asciiSource = asciiCapableLayoutSource() {
            layoutName = localizedName(of: asciiSource) ?? layoutName
            layoutData = unicodeLayoutData(of: asciiSource)
        }

        if let layoutData {
            let keyboardType = UInt32(LMGetKbdType())
            let wanted = letters + resizeSymbols
            layoutData.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.bindMemory(to: UCKeyboardLayout.self).baseAddress else {
                    return
                }
                for keycode in 0..<128 {
                    if let character = translate(
                        keycode: CGKeyCode(keycode),
                        layout: base,
                        keyboardType: keyboardType
                    ), wanted.contains(character), resolved[character] == nil {
                        resolved[character] = CGKeyCode(keycode)
                    }
                }
            }
        }

        var missing: [Character] = []
        for letter in letters where resolved[letter] == nil {
            resolved[letter] = qwertyFallback[letter]
            missing.append(letter)
        }
        for symbol in resizeSymbols where resolved[symbol] == nil {
            resolved[symbol] = qwertySymbolFallback[symbol]
        }

        return KeycodeResolution(
            keycodes: resolved,
            layoutName: layoutName,
            usedQWERTYFallback: !missing.isEmpty,
            missingLetters: missing
        )
    }

    // MARK: TIS helpers

    private static func currentLayoutSource() -> TISInputSource? {
        guard let unmanaged = TISCopyCurrentKeyboardLayoutInputSource() else { return nil }
        return unmanaged.takeRetainedValue()
    }

    private static func asciiCapableLayoutSource() -> TISInputSource? {
        guard let unmanaged = TISCopyCurrentASCIICapableKeyboardLayoutInputSource() else { return nil }
        return unmanaged.takeRetainedValue()
    }

    private static func localizedName(of source: TISInputSource) -> String? {
        guard let pointer = TISGetInputSourceProperty(source, kTISPropertyLocalizedName) else {
            return nil
        }
        let value = Unmanaged<CFString>.fromOpaque(pointer).takeUnretainedValue()
        return value as String
    }

    private static func unicodeLayoutData(of source: TISInputSource) -> Data? {
        guard let pointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
            return nil
        }
        let value = Unmanaged<CFData>.fromOpaque(pointer).takeUnretainedValue()
        return value as Data
    }

    // MARK: Key translation

    private static func translate(
        keycode: CGKeyCode,
        layout: UnsafePointer<UCKeyboardLayout>,
        keyboardType: UInt32
    ) -> Character? {
        var deadKeyState: UInt32 = 0
        var characters = [UniChar](repeating: 0, count: 4)
        var length = 0

        let status = UCKeyTranslate(
            layout,
            UInt16(keycode),
            UInt16(kUCKeyActionDown),
            0,
            keyboardType,
            OptionBits(kUCKeyTranslateNoDeadKeysMask),
            &deadKeyState,
            characters.count,
            &length,
            &characters
        )
        guard status == noErr, length == 1 else { return nil }
        guard let scalar = UnicodeScalar(characters[0]), scalar.isASCII else { return nil }
        let character = Character(String(scalar)).lowercased().first
        guard let character else { return nil }
        if character.isLetter || resizeSymbols.contains(character) {
            return character
        }
        return nil
    }
}
