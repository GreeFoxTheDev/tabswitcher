import AppKit
import ApplicationServices
import QuartzCore
import SwiftUI
import TabSwitcherCore

struct HUDItemViewData: Identifiable {
    let id: String
    let windowID: WindowID
    let appName: String
    let title: String
    let icon: NSImage?
    let isActive: Bool
}

/// Visual metrics for the collapsed (icons-only) and expanded (hovered) HUD.
struct HUDLayout: Equatable {
    let itemWidth: CGFloat
    let showsTitles: Bool
    let iconSize: CGFloat
    let titleFontSize: CGFloat
    let itemHeight: CGFloat
    let itemSpacing: CGFloat
    let itemPadding: CGFloat
    let horizontalPadding: CGFloat
    let panelHeight: CGFloat
    let bottomOffset: CGFloat
}

/// Content of the optional bottom HUD. The active tab is shown in bold with a
/// subtle fill and every tab is clickable to focus that window.
struct HUDContentView: View {
    let items: [HUDItemViewData]
    let layout: HUDLayout
    let onSelect: (WindowID) -> Void
    @State private var hoveredID: WindowID?

    var body: some View {
        HStack(spacing: layout.itemSpacing) {
            ForEach(items) { item in
                HStack(spacing: layout.itemSpacing) {
                    if let icon = item.icon {
                        Image(nsImage: icon)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: layout.iconSize, height: layout.iconSize)
                    } else {
                        Image(systemName: "macwindow")
                            .font(.system(size: layout.iconSize * 0.78, weight: .regular))
                            .frame(width: layout.iconSize, height: layout.iconSize)
                    }

                    if layout.showsTitles {
                        Text(item.title.isEmpty ? item.appName : item.title)
                            .font(.system(size: layout.titleFontSize, weight: item.isActive ? .bold : .medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .foregroundStyle(item.isActive ? .primary : .secondary)
                    }
                }
                .padding(.horizontal, layout.itemPadding)
                .frame(width: layout.itemWidth, height: layout.itemHeight, alignment: layout.showsTitles ? .leading : .center)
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
        .padding(.horizontal, layout.horizontalPadding)
        .frame(height: layout.panelHeight)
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
/// Tracks pointer entry/exit so the bar can expand while hovered.
private final class HUDHostingView: NSHostingView<HUDContentView> {
    var onHoverChange: ((Bool) -> Void)?
    private var hoverTrackingArea: NSTrackingArea?
    private var isHovering = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        // Keep one persistent tracking area. Removing and re-adding it while
        // the panel frame animates produces spurious exit/enter events that
        // make the HUD oscillate between collapsed and expanded. With
        // `.inVisibleRect` the area follows the view's bounds automatically.
        if let hoverTrackingArea, trackingAreas.contains(where: { $0 === hoverTrackingArea }) {
            return
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        guard !isHovering else { return }
        isHovering = true
        onHoverChange?(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        guard isHovering else { return }
        // Ignore spurious exits while the frame is changing under the pointer.
        if let window, window.frame.contains(NSEvent.mouseLocation) { return }
        isHovering = false
        onHoverChange?(false)
    }

    func resetHover() {
        isHovering = false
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

    private let panel: HUDPanel
    private let hostingView: HUDHostingView
    private var iconCache: [String: NSImage] = [:]
    private var isExpanded = false
    private var currentItems: [HUDItem] = []
    private var currentScreen: NSScreen?
    private var currentBottomY: CGFloat = 0
    private var lastTargetFrame: NSRect?
    private var lastContentSignature: HUDContentSignature?

    private struct HUDContentSignature: Equatable {
        struct Item: Equatable {
            let id: String
            let windowID: WindowID
            let appName: String
            let title: String
            let isActive: Bool
            let hasIcon: Bool
        }

        let items: [Item]
        let layout: HUDLayout
    }

    init() {
        panel = HUDPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 40),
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
        panel.acceptsMouseMovedEvents = true
        panel.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle
        ]
        panel.isReleasedWhenClosed = false

        let initialLayout = Self.makeLayout(
            count: 1,
            visible: NSRect(x: 0, y: 0, width: 320, height: 40),
            expanded: false
        )
        hostingView = HUDHostingView(
            rootView: HUDContentView(
                items: [],
                layout: initialLayout,
                onSelect: { _ in }
            )
        )
        hostingView.frame = NSRect(x: 0, y: 0, width: 320, height: 40)
        hostingView.autoresizingMask = [.width, .height]
        hostingView.onHoverChange = { [weak self] hovering in
            self?.hoverChanged(hovering)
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
            collapseAndHide()
            return
        }

        // When the Dock is visible and the user chose to move the HUD up,
        // clear the Dock's actual top edge (important for an auto-hidden Dock
        // that slides over the screen without changing visibleFrame).
        var bottomY = visible.minY
        if dock.visible, dockBehavior == .moveUp, let dockTop = dock.bottomDockedTop {
            bottomY = max(bottomY, dockTop)
        }

        currentItems = items
        currentScreen = screen
        currentBottomY = bottomY
        applyLayout(animated: false)
        if !panel.isVisible {
            hostingView.resetHover()
            panel.orderFrontRegardless()
        }
    }

    func hide() {
        isExpanded = false
        currentItems = []
        currentScreen = nil
        lastTargetFrame = nil
        lastContentSignature = nil
        hostingView.resetHover()
        if panel.isVisible {
            panel.orderOut(nil)
        }
    }

    private func collapseAndHide() {
        hide()
    }

    private func hoverChanged(_ hovering: Bool) {
        guard hovering != isExpanded else { return }
        guard !currentItems.isEmpty, currentScreen != nil else { return }
        isExpanded = hovering
        applyLayout(animated: true)
    }

    /// Computes bar metrics and frame for the current items and state. The
    /// collapsed state is icons-only; the expanded state is larger than the
    /// former fixed 38 pt bar and reveals window titles.
    private static func makeLayout(
        count: Int,
        visible: NSRect,
        expanded: Bool
    ) -> HUDLayout {
        let horizontalMargin: CGFloat = 16
        let available = max(120, visible.width - horizontalMargin * 2)
        let countF = CGFloat(max(1, count))

        // Expanded matches the pre-overhaul HUD size (38 pt bar, 150 pt max tabs).
        let spacing: CGFloat = expanded ? 6 : 4
        let horizontalPadding: CGFloat = expanded ? 20 : 16
        let maxItemWidth: CGFloat = expanded ? 150 : 30
        let rawItemWidth = floor(
            (available - horizontalPadding - spacing * (countF - 1)) / countF
        )
        let itemWidth = max(12, min(maxItemWidth, rawItemWidth))
        let showsTitles = expanded && itemWidth >= 78
        return HUDLayout(
            itemWidth: itemWidth,
            showsTitles: showsTitles,
            iconSize: expanded ? 18 : 18,
            titleFontSize: 11,
            itemHeight: expanded ? 28 : 24,
            itemSpacing: spacing,
            itemPadding: expanded ? 6 : 0,
            horizontalPadding: horizontalPadding / 2,
            panelHeight: expanded ? 38 : 32,
            // Keep the bottom edge fixed so a pointer inside the collapsed bar
            // stays inside the expanded bar while the transition runs.
            bottomOffset: 12
        )
    }

    private func applyLayout(animated: Bool) {
        guard let screen = currentScreen, !currentItems.isEmpty else { return }
        let visible = screen.visibleFrame
        let layout = Self.makeLayout(
            count: currentItems.count,
            visible: visible,
            expanded: isExpanded
        )

        let horizontalMargin: CGFloat = 16
        let available = max(120, visible.width - horizontalMargin * 2)
        let countF = CGFloat(currentItems.count)
        let naturalWidth = layout.horizontalPadding * 2
            + countF * layout.itemWidth
            + layout.itemSpacing * (countF - 1)
        let panelWidth = min(available, max(40, naturalWidth))
        let frame = NSRect(
            x: floor(visible.midX - panelWidth / 2),
            y: floor(currentBottomY + layout.bottomOffset),
            width: panelWidth,
            height: layout.panelHeight
        )

        let viewData = currentItems.map { item -> HUDItemViewData in
            HUDItemViewData(
                id: item.id,
                windowID: item.windowID,
                appName: item.appName,
                title: item.title,
                icon: icon(for: item),
                isActive: item.isActive
            )
        }

        let signature = HUDContentSignature(
            items: viewData.map {
                .init(
                    id: $0.id,
                    windowID: $0.windowID,
                    appName: $0.appName,
                    title: $0.title,
                    isActive: $0.isActive,
                    hasIcon: $0.icon != nil
                )
            },
            layout: layout
        )
        if signature != lastContentSignature {
            lastContentSignature = signature
            hostingView.rootView = HUDContentView(
                items: viewData,
                layout: layout,
                onSelect: { [weak self] windowID in
                    self?.onSelectWindow?(windowID)
                }
            )
        }

        // Skip identical frame updates (the 300 ms scan calls update often)
        // so they cannot interrupt an in-flight hover expansion/collapse.
        guard lastTargetFrame != frame || !panel.isVisible else { return }
        lastTargetFrame = frame
        if animated && panel.isVisible {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.16
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                panel.animator().setFrame(frame, display: true)
            }
        } else {
            panel.setFrame(frame, display: true, animate: false)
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
