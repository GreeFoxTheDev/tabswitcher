import AppKit
import Carbon

enum HotKeyAction: UInt32, CaseIterable {
    case toggleMode = 1
    case focusLeft = 2
    case focusRight = 3
    case moveLeft = 4
    case moveRight = 5
    case cancel = 6
    case growWindow = 7
    case shrinkWindow = 8

    var isManagementOnly: Bool {
        self != .toggleMode
    }
}

private let hotKeySignature: OSType = 0x5441_4257 // 'TABW'
private let escapeKeyCode = CGKeyCode(kVK_Escape)

/// Registers global Carbon hotkeys. RegisterEventHotKey is used instead of an
/// event tap because it consumes the key (so Escape does not also reach the
/// focused app) and does not require Input Monitoring permission.
final class HotKeyManager {
    var onAction: ((HotKeyAction) -> Void)?
    var onResolutionChange: ((KeycodeResolution) -> Void)?
    /// Called after every registration pass, including when management-only
    /// hotkeys are added/removed or when a shortcut fails to register.
    var onRegistrationChange: (() -> Void)?

    private var eventHandler: EventHandlerRef?
    private var hotKeyRefs: [HotKeyAction: EventHotKeyRef] = [:]
    private var managementEnabled = false
    private var escapeEnabled = false
    private var customBindings: [HotKeyAction: ShortcutBinding] = [:]
    private var layoutObserver: NSObjectProtocol?

    private(set) var resolution: KeycodeResolution
    private(set) var failedActions: Set<HotKeyAction> = []
    private(set) var isInstalled = false

    init() {
        resolution = KeyboardLayoutResolver.resolve()
        installHandler()
        layoutObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshForLayoutChange()
        }
    }

    deinit {
        if let layoutObserver {
            DistributedNotificationCenter.default().removeObserver(layoutObserver)
        }
        unregisterAll()
        if let eventHandler {
            RemoveEventHandler(eventHandler)
        }
    }

    /// Registers the always-active Option+Z toggle.
    func start() {
        registerAll()
    }

    /// H/L and Shift+H/L exist only while management mode is active.
    func setManagementEnabled(_ enabled: Bool) {
        guard enabled != managementEnabled else { return }
        managementEnabled = enabled
        registerAll()
    }

    /// Escape is optional and off by default (Option+Z alone toggles mode).
    func setEscapeEnabled(_ enabled: Bool) {
        guard enabled != escapeEnabled else { return }
        escapeEnabled = enabled
        registerAll()
    }

    /// Replaces per-action custom bindings and re-registers active hotkeys.
    func setCustomBindings(_ bindings: [HotKeyAction: ShortcutBinding]) {
        guard bindings != customBindings else { return }
        customBindings = bindings
        if isInstalled {
            registerAll()
        }
    }

    func displayLabel(for action: HotKeyAction) -> String {
        customBindings[action]?.displayLabel ?? ShortcutBinding.defaultLabel(for: action)
    }

    /// Re-resolves the current layout's printed letters and re-registers every
    /// hotkey that should currently be active.
    func refreshForLayoutChange() {
        let updated = KeyboardLayoutResolver.resolve()
        resolution = updated
        onResolutionChange?(updated)
        if isInstalled {
            registerAll()
        }
    }

    // MARK: Registration

    private func registerAll() {
        unregisterAll()
        failedActions.removeAll()

        for action in HotKeyAction.allCases {
            if action.isManagementOnly && !managementEnabled { continue }
            if action == .cancel && !escapeEnabled && customBindings[.cancel] == nil {
                continue
            }
            if register(action) == false {
                failedActions.insert(action)
            }
        }
        onRegistrationChange?()
    }

    private func register(_ action: HotKeyAction) -> Bool {
        let binding: ShortcutBinding
        if let custom = customBindings[action] {
            binding = custom
        } else {
            guard let keyCode = keyCode(for: action) else { return false }
            binding = ShortcutBinding(
                keyCode: UInt32(keyCode),
                modifiers: modifiers(for: action),
                label: ""
            )
        }
        var reference: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: hotKeySignature, id: action.rawValue)
        let status = RegisterEventHotKey(
            binding.keyCode,
            binding.modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &reference
        )
        guard status == noErr, let reference else { return false }
        hotKeyRefs[action] = reference
        return true
    }

    private func unregisterAll() {
        for (_, reference) in hotKeyRefs {
            UnregisterEventHotKey(reference)
        }
        hotKeyRefs.removeAll()
    }

    private func keyCode(for action: HotKeyAction) -> CGKeyCode? {
        switch action {
        case .toggleMode: return resolution.keycodes["z"]
        case .focusLeft, .moveLeft: return resolution.keycodes["h"]
        case .focusRight, .moveRight: return resolution.keycodes["l"]
        case .growWindow: return resolution.keycodes["="]
        case .shrinkWindow: return resolution.keycodes["-"]
        case .cancel: return escapeKeyCode
        }
    }

    private func modifiers(for action: HotKeyAction) -> UInt32 {
        let option = UInt32(optionKey)
        let shift = UInt32(shiftKey)
        switch action {
        case .toggleMode, .focusLeft, .focusRight:
            return option
        case .moveLeft, .moveRight, .growWindow, .shrinkWindow:
            return option | shift
        case .cancel:
            return 0
        }
    }

    // MARK: Carbon handler

    private func installHandler() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            hotKeyEventHandler,
            1,
            &eventType,
            Unmanaged.passUnretained(self).toOpaque(),
            &eventHandler
        )
        isInstalled = status == noErr
    }

    fileprivate func handle(_ action: HotKeyAction) {
        onAction?(action)
    }
}

private let hotKeyEventHandler: EventHandlerUPP = { _, event, userData in
    guard let event, let userData else { return OSStatus(eventNotHandledErr) }

    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )
    guard status == noErr,
          hotKeyID.signature == hotKeySignature,
          let action = HotKeyAction(rawValue: hotKeyID.id) else {
        return OSStatus(eventNotHandledErr)
    }

    let manager = Unmanaged<HotKeyManager>.fromOpaque(userData).takeUnretainedValue()
    DispatchQueue.main.async {
        manager.handle(action)
    }
    return noErr
}
