import AppKit

/// Menu-bar item with status, setup, HUD toggle and quit.
final class StatusBarController: NSObject, NSMenuDelegate {
    var onOpenSetup: (() -> Void)?
    var onToggleHUD: (() -> Void)?
    var onToggleAnimations: (() -> Void)?
    var onToggleResizeAnimations: (() -> Void)?
    var onToggleEscape: (() -> Void)?
    var onQuit: (() -> Void)?

    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    private let statusMenuItem = NSMenuItem(title: "Ready", action: nil, keyEquivalent: "")
    private let shortcutMenuItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let hudMenuItem = NSMenuItem(title: "Show Window HUD", action: nil, keyEquivalent: "")
    private let animationsMenuItem = NSMenuItem(title: "Animate Transitions", action: nil, keyEquivalent: "")
    private let resizeAnimationsMenuItem = NSMenuItem(title: "Animate Resizing", action: nil, keyEquivalent: "")
    private let escapeMenuItem = NSMenuItem(title: "Escape Cancels Management", action: nil, keyEquivalent: "")

    override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()

        if let button = statusItem.button {
            button.image = NSImage(
                systemSymbolName: "rectangle.split.2x1",
                accessibilityDescription: "TabSwitcher"
            )
            button.image?.isTemplate = true
            button.toolTip = "TabSwitcher"
        }

        statusMenuItem.isEnabled = false
        shortcutMenuItem.title = "⌥Z Toggle  ·  ⌥H/⌥L Focus  ·  ⌥⇧H/⌥⇧L Move  ·  ⌥⇧=/⌥⇧− Resize  ·  Esc Cancel"
        shortcutMenuItem.isEnabled = false
        shortcutMenuItem.toolTip = "Shortcuts follow the printed letters on the current keyboard layout."

        let setupItem = NSMenuItem(
            title: "Open TabSwitcher…",
            action: #selector(openSetup),
            keyEquivalent: ""
        )
        setupItem.target = self

        hudMenuItem.action = #selector(toggleHUD)
        hudMenuItem.target = self
        hudMenuItem.state = .off

        animationsMenuItem.action = #selector(toggleAnimations)
        animationsMenuItem.target = self
        animationsMenuItem.state = .on

        resizeAnimationsMenuItem.action = #selector(toggleResizeAnimations)
        resizeAnimationsMenuItem.target = self
        resizeAnimationsMenuItem.state = .on

        escapeMenuItem.action = #selector(toggleEscape)
        escapeMenuItem.target = self
        escapeMenuItem.state = .off

        let quitItem = NSMenuItem(
            title: "Quit TabSwitcher",
            action: #selector(quit),
            keyEquivalent: "q"
        )
        quitItem.target = self

        menu.addItem(statusMenuItem)
        menu.addItem(.separator())
        menu.addItem(setupItem)
        menu.addItem(hudMenuItem)
        menu.addItem(animationsMenuItem)
        menu.addItem(resizeAnimationsMenuItem)
        menu.addItem(escapeMenuItem)
        menu.addItem(.separator())
        menu.addItem(shortcutMenuItem)
        menu.addItem(.separator())
        menu.addItem(quitItem)
        menu.delegate = self

        statusItem.menu = menu
    }

    func update(
        statusText: String,
        modeActive: Bool,
        showHUD: Bool,
        animationsEnabled: Bool,
        resizeAnimationsEnabled: Bool,
        escapeCancelsEnabled: Bool
    ) {
        statusMenuItem.title = statusText
        hudMenuItem.state = showHUD ? .on : .off
        animationsMenuItem.state = animationsEnabled ? .on : .off
        resizeAnimationsMenuItem.state = resizeAnimationsEnabled ? .on : .off
        escapeMenuItem.state = escapeCancelsEnabled ? .on : .off
        var shortcutTitle = "⌥Z Toggle  ·  ⌥H/⌥L Focus  ·  ⌥⇧H/⌥⇧L Move  ·  ⌥⇧=/⌥⇧− Resize"
        if escapeCancelsEnabled {
            shortcutTitle += "  ·  Esc Cancel"
        }
        shortcutMenuItem.title = shortcutTitle
        shortcutMenuItem.isHidden = !modeActive
        statusItem.button?.toolTip = "TabSwitcher — \(statusText)"
        applyIcon(modeActive: modeActive)
    }

    private func applyIcon(modeActive: Bool) {
        guard let button = statusItem.button else { return }
        let symbols = modeActive
            ? ["rectangle.split.2x1.fill", "rectangle.split.2x1"]
            : ["rectangle.split.2x1"]
        for name in symbols {
            if let image = NSImage(systemSymbolName: name, accessibilityDescription: "TabSwitcher") {
                image.isTemplate = true
                button.image = image
                button.title = ""
                statusItem.length = NSStatusItem.squareLength
                return
            }
        }
        // Fallback for unusual systems where the SF Symbol is unavailable.
        button.image = nil
        button.title = modeActive ? "TS*" : "TS"
        statusItem.length = NSStatusItem.variableLength
    }

    // MARK: Menu actions

    @objc private func openSetup() {
        onOpenSetup?()
    }

    @objc private func toggleHUD() {
        onToggleHUD?()
    }

    @objc private func toggleAnimations() {
        onToggleAnimations?()
    }

    @objc private func toggleResizeAnimations() {
        onToggleResizeAnimations?()
    }

    @objc private func toggleEscape() {
        onToggleEscape?()
    }

    @objc private func quit() {
        onQuit?()
    }
}
