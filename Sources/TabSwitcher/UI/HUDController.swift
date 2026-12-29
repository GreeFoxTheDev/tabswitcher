import AppKit
import ApplicationServices
import SwiftUI
import TabSwitcherCore

/// Horizontal swipe direction on the HUD, normalised to physical finger
/// movement (left means the fingers moved toward the left edge).
enum HUDSwipeDirection {
    case left
    case right
}

struct HUDItemViewData: Identifiable {
    let id: String
    let windowID: WindowID
    let appName: String
    let title: String
    let icon: NSImage?
    let isActive: Bool
}

/// Content of the optional bottom HUD. The active tab is shown in bold with a
/// subtle fill and every tab is clickable to focus that window.
struct HUDContentView: View {
    let items: [HUDItemViewData]
    let itemWidth: CGFloat
    let showsTitles: Bool
    let onSelect: (WindowID) -> Void
    @State private var hoveredID: WindowID?

    var body: some View {
        HStack(spacing: 6) {
            ForEach(items) { item in
                HStack(spacing: 6) {
                    if let icon = item.icon {
                        Image(nsImage: icon)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: 18, height: 18)
                    } else {
                        Image(systemName: "macwindow")
                            .font(.system(size: 14, weight: .regular))
                            .frame(width: 18, height: 18)
                    }

                    if showsTitles {
                        Text(item.title.isEmpty ? item.appName : item.title)
                            .font(.system(size: 11, weight: item.isActive ? .bold : .medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .foregroundStyle(item.isActive ? .primary : .secondary)
                    }
                }
                .padding(.horizontal, 6)
                .frame(width: itemWidth, height: 28, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(backgroundFill(for: item))
                )
                .contentShape(Rectangle())
                .onTapGesture {
                    onSelect(item.windowID)
                }
                .onHover { hovering in
                    if hovering {
                        hoveredID = item.windowID
                    } else if hoveredID == item.windowID {
                        hoveredID = nil
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(item.title.isEmpty ? item.appName : item.title)
                .accessibilityAddTraits(item.isActive ? [.isButton, .isSelected] : [.isButton])
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 38)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func backgroundFill(for item: HUDItemViewData) -> Color {
        if item.isActive {
            return Color.primary.opacity(0.14)
        }
        if hoveredID == item.windowID {
            return Color.primary.opacity(0.07)
        }
        return Color.clear
    }
}

/// Accepts the first click even though the HUD is never the key or active
/// window, so tabs can be clicked without activating TabSwitcher first.
/// Also turns two-finger horizontal swipes over the bar into window switching.
private final class HUDHostingView: NSHostingView<HUDContentView> {
    var onSwipe: ((HUDSwipeDirection) -> Void)?

    private var swipeAccumulator: CGFloat = 0
    private var swipeTriggered = false
    private var lastScrollTime: TimeInterval = 0
    private static let swipeThreshold: CGFloat = 42

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func scrollWheel(with event: NSEvent) {
        // Ignore inertial scrolling after the fingers lift so one swipe only
        // switches once.
        if event.momentumPhase != [] { return }

        let now = ProcessInfo.processInfo.systemUptime
        if event.phase == .began || event.phase == .mayBegin
            || now - lastScrollTime > 0.25 {
            swipeAccumulator = 0
            swipeTriggered = false
        }
        lastScrollTime = now

        if event.phase == .ended || event.phase == .cancelled {
            swipeAccumulator = 0
            swipeTriggered = false
            return
        }

        // Only horizontal gestures; vertical wheel scrolling passes through.
        guard abs(event.scrollingDeltaX) >= abs(event.scrollingDeltaY) else { return }

        // scrollingDeltaX follows the user's natural-scrolling preference;
        // flip it when inverted so "left" is always physical fingers left.
        let physicalDelta = event.isDirectionInvertedFromDevice
            ? -event.scrollingDeltaX
            : event.scrollingDeltaX
        swipeAccumulator += physicalDelta

        guard !swipeTriggered, abs(swipeAccumulator) >= Self.swipeThreshold else { return }
        swipeTriggered = true
        onSwipe?(swipeAccumulator < 0 ? .left : .right)
    }
}

/// A non-activating panel that never becomes key or main. Its tabs are
/// clickable without switching focus to TabSwitcher itself.
final class HUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Owns the floating HUD panel. It is shown with `orderFrontRegardless()` and
/// never activates TabSwitcher or takes keyboard focus.
final class HUDController {
    var onSelectWindow: ((WindowID) -> Void)?
    /// Called for a two-finger swipe over the HUD: left goes to the next
    /// (right-hand) window, right goes to the previous (left-hand) window.
    var onSwipe: ((HUDSwipeDirection) -> Void)?

    private let panel: HUDPanel
    private let hostingView: HUDHostingView
    private var iconCache: [String: NSImage] = [:]

    init() {
        panel = HUDPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 38),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle
        ]
        panel.isReleasedWhenClosed = false

        hostingView = HUDHostingView(
            rootView: HUDContentView(
                items: [],
                itemWidth: 120,
                showsTitles: true,
                onSelect: { _ in }
            )
        )
        hostingView.frame = NSRect(x: 0, y: 0, width: 320, height: 38)
        hostingView.autoresizingMask = [.width, .height]
        hostingView.onSwipe = { [weak self] direction in
            self?.onSwipe?(direction)
        }
        panel.contentView = hostingView
    }

    func update(items: [HUDItem], screen: NSScreen?, dockBehavior: HUDDockBehavior = .hide) {
        guard let screen, !items.isEmpty else {
            hide()
            return
        }

        let visible = screen.visibleFrame
        let dock = dockInfo(for: screen)
        if dock.visible && dockBehavior == .hide {
            hide()
            return
        }

        // When the Dock is visible and the user chose to move the HUD up,
        // clear the Dock's actual top edge (important for an auto-hidden Dock
        // that slides over the screen without changing visibleFrame).
        var bottomY = visible.minY
        if dock.visible, dockBehavior == .moveUp, let dockTop = dock.bottomDockedTop {
            bottomY = max(bottomY, dockTop)
        }

        let horizontalMargin: CGFloat = 16
        let available = max(200, visible.width - horizontalMargin * 2)
        let count = CGFloat(items.count)
        let spacing: CGFloat = 6
        let horizontalPadding: CGFloat = 20

        let rawItemWidth = floor(
            (available - horizontalPadding - spacing * max(0, count - 1)) / max(1, count)
        )
        let itemWidth = min(150, max(20, rawItemWidth))
        let showsTitles = itemWidth >= 78
        let naturalWidth = horizontalPadding + count * itemWidth + spacing * max(0, count - 1)
        let panelWidth = min(available, max(100, naturalWidth))
        let panelHeight: CGFloat = 38

        let frame = NSRect(
            x: floor(visible.midX - panelWidth / 2),
            y: floor(bottomY + 12),
            width: panelWidth,
            height: panelHeight
        )

        let viewData = items.map { item -> HUDItemViewData in
            HUDItemViewData(
                id: item.id,
                windowID: item.windowID,
                appName: item.appName,
                title: item.title,
                icon: icon(for: item),
                isActive: item.isActive
            )
        }

        hostingView.rootView = HUDContentView(
            items: viewData,
            itemWidth: itemWidth,
            showsTitles: showsTitles,
            onSelect: { [weak self] windowID in
                self?.onSelectWindow?(windowID)
            }
        )
        panel.setFrame(frame, display: true, animate: false)
        if !panel.isVisible {
            panel.orderFrontRegardless()
        }
    }

    func hide() {
        if panel.isVisible {
            panel.orderOut(nil)
        }
    }

    // MARK: Dock detection

    /// Returns whether the Dock is currently shown on-screen and, when it is
    /// a bottom Dock, the AppKit y coordinate of its top edge.
    private func dockInfo(for screen: NSScreen) -> (visible: Bool, bottomDockedTop: CGFloat?) {
        guard let dockPID = NSRunningApplication
            .runningApplications(withBundleIdentifier: "com.apple.dock")
            .first?.processIdentifier else {
            return (false, nil)
        }

        // Core Graphics lists the Dock's layer-20 window only while the Dock
        // is actually on screen (including when an auto-hidden Dock slides up).
        let cgList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] ?? []
        let dockOnScreen = cgList.contains { info in
            let ownerPID = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
            let ownerName = info[kCGWindowOwnerName as String] as? String
            return ownerPID == dockPID || ownerName == "Dock"
        }
        guard dockOnScreen else { return (false, nil) }

        // The Dock's window bounds are the full screen, so read the real Dock
        // bar frame from the Dock's accessibility list.
        let app = AXUIElementCreateApplication(dockPID)
        AXUIElementSetMessagingTimeout(app, 0.15)
        guard let dockAXFrame = dockBarFrame(in: app) else {
            // Fall back to the screen's visible frame for a permanently shown
            // Dock; an auto-hidden Dock popped up without an AX frame keeps
            // the normal HUD position.
            return (true, nil)
        }

        let primary = NSScreen.screens.first ?? screen
        // AX frames use global top-left coordinates; AppKit uses bottom-left.
        let appKitFrame = CGRect(
            x: dockAXFrame.minX,
            y: primary.frame.maxY - dockAXFrame.maxY,
            width: dockAXFrame.width,
            height: dockAXFrame.height
        )
        let isBottomDock = appKitFrame.height < screen.frame.height * 0.5
        return (true, isBottomDock ? appKitFrame.maxY : nil)
    }

    private func dockBarFrame(in app: AXUIElement) -> CGRect? {
        func value(_ element: AXUIElement, _ attribute: CFString) -> CFTypeRef? {
            var raw: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, attribute, &raw) == .success else {
                return nil
            }
            return raw
        }
        func axFrame(of element: AXUIElement) -> CGRect? {
            guard let rawPos = value(element, kAXPositionAttribute as CFString),
                  let rawSize = value(element, kAXSizeAttribute as CFString),
                  CFGetTypeID(rawPos) == AXValueGetTypeID(),
                  CFGetTypeID(rawSize) == AXValueGetTypeID() else { return nil }
            var pos = CGPoint.zero
            var size = CGSize.zero
            guard AXValueGetValue(rawPos as! AXValue, .cgPoint, &pos),
                  AXValueGetValue(rawSize as! AXValue, .cgSize, &size),
                  size.width > 0, size.height > 0 else { return nil }
            return CGRect(origin: pos, size: size)
        }
        func findList(_ element: AXUIElement, depth: Int) -> CGRect? {
            if let role = value(element, kAXRoleAttribute as CFString) as? String,
               role == (kAXListRole as String),
               let listFrame = axFrame(of: element) {
                return listFrame
            }
            guard depth < 2,
                  let children = value(element, kAXChildrenAttribute as CFString) as? [AXUIElement] else {
                return nil
            }
            for child in children {
                if let found = findList(child, depth: depth + 1) { return found }
            }
            return nil
        }
        return findList(app, depth: 0)
    }

    private func icon(for item: HUDItem) -> NSImage? {
        let app = NSRunningApplication(processIdentifier: item.pid)
        let key = app?.bundleIdentifier ?? "pid:\(item.pid)"
        if let cached = iconCache[key] {
            return cached
        }

        var image = app?.icon
        if image == nil, let bundleURL = app?.bundleURL {
            image = NSWorkspace.shared.icon(forFile: bundleURL.path)
        }
        if let image {
            iconCache[key] = image
        }
        return image
    }
}
