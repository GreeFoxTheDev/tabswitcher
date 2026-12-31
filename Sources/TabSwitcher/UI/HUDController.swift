import AppKit
import ApplicationServices
import QuartzCore
import SwiftUI
import TabSwitcherCore
import TabSwitcherWindowKit

struct HUDItemViewData: Identifiable {
    let id: String
    let windowID: WindowID
    let appName: String
    let title: String
    let icon: NSImage?
    let isActive: Bool
}

/// Visual metrics for the collapsed and hovered HUD. Both states show icons
/// only; hovering enlarges the panel and icons without revealing titles.
struct HUDLayout: Equatable {
    static let animationDuration: TimeInterval = 0.18

    let itemWidth: CGFloat
    let iconSize: CGFloat
    let itemHeight: CGFloat
    let itemSpacing: CGFloat
    let horizontalPadding: CGFloat
    let panelHeight: CGFloat
    let panelCornerRadius: CGFloat
    let bottomOffset: CGFloat
}

/// Shared HUD content model so layout changes animate in place instead of
/// replacing the SwiftUI root view on every hover transition.
final class HUDContentModel: ObservableObject {
    @Published var items: [HUDItemViewData] = []
    @Published var layout: HUDLayout
    @Published var showsGlassRim: Bool = false
    var onSelect: ((WindowID) -> Void)?

    init(layout: HUDLayout) {
        self.layout = layout
    }
}

/// Native Liquid Glass capsule on macOS 26+, with a material capsule fallback
/// on older systems.
private struct HUDGlassBackdrop: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: .capsule)
        } else {
            content.background(.regularMaterial, in: Capsule())
        }
    }
}

/// Content of the optional bottom HUD. Tabs are icons only, the active tab is
/// highlighted, and every tab is clickable to focus that window.
struct HUDContentView: View {
    @ObservedObject var model: HUDContentModel
    @State private var hoveredID: WindowID?

    var body: some View {
        let layout = model.layout
        HStack(spacing: layout.itemSpacing) {
            ForEach(model.items) { item in
                Group {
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
                }
                .frame(width: layout.itemWidth, height: layout.itemHeight, alignment: .center)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(backgroundFill(for: item))
                )
                .contentShape(Rectangle())
                .onTapGesture {
                    model.onSelect?(item.windowID)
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
        .modifier(HUDGlassBackdrop())
        .overlay {
            if model.showsGlassRim {
                glassBorder
            }
        }
        .animation(.easeInOut(duration: HUDLayout.animationDuration), value: layout)
    }

    /// Optional crisp Liquid Glass rim: a hairline outer edge plus a specular
    /// highlight that catches the top of the capsule.
    private var glassBorder: some View {
        ZStack {
            Capsule()
                .strokeBorder(Color.black.opacity(0.22), lineWidth: 0.75)
            Capsule()
                .inset(by: 0.75)
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.6),
                            Color.white.opacity(0.12),
                            Color.white.opacity(0.28)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.75
                )
        }
        .allowsHitTesting(false)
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
    private let contentModel: HUDContentModel
    private var iconCache: [String: NSImage] = [:]
    private var isExpanded = false
    private var currentItems: [HUDItem] = []
    private var currentScreen: NSScreen?
    private var currentBottomY: CGFloat = 0
    private var lastTargetFrame: NSRect?
    private var lastContentSignature: HUDContentSignature?
    /// Latest Dock visibility/position, cached so the 300 ms status refresh
    /// does not run a CG window list query and a cross-process AX query on the
    /// main thread every time.
    private var dockCache: (
        screenFrame: NSRect,
        time: TimeInterval,
        visible: Bool,
        bottomDockedTop: CGFloat?
    )?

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
        let initialLayout = Self.makeLayout(
            count: 1,
            visible: NSRect(x: 0, y: 0, width: 320, height: 40),
            expanded: false
        )
        let model = HUDContentModel(layout: initialLayout)
        contentModel = model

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
        // Liquid Glass draws its own edge/shadow; a transparent window shadow
        // otherwise renders as a dark outline around the capsule.
        panel.hasShadow = false
        panel.level = .statusBar
        panel.acceptsMouseMovedEvents = true
        panel.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle
        ]
        panel.isReleasedWhenClosed = false

        let hosting = HUDHostingView(rootView: HUDContentView(model: model))
        hostingView = hosting
        hosting.frame = NSRect(x: 0, y: 0, width: 320, height: 40)
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting

        hosting.onHoverChange = { [weak self] hovering in
            self?.hoverChanged(hovering)
        }
        model.onSelect = { [weak self] windowID in
            self?.onSelectWindow?(windowID)
        }
    }

    func update(
        items: [HUDItem],
        screen: NSScreen?,
        dockBehavior: HUDDockBehavior = .hide,
        opacity: Double = Preferences.defaultHUDOpacity,
        showsGlassRim: Bool = false
    ) {
        guard let screen, !items.isEmpty else {
            hide()
            return
        }

        panel.alphaValue = CGFloat(min(max(opacity, 0), 1))
        if contentModel.showsGlassRim != showsGlassRim {
            contentModel.showsGlassRim = showsGlassRim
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

    private func hoverChanged(_ hovering: Bool) {
        guard hovering != isExpanded else { return }
        guard !currentItems.isEmpty, currentScreen != nil else { return }
        isExpanded = hovering
        // Animate the model change explicitly so icon/panel metrics
        // interpolate gradually instead of snapping to the expanded layout.
        withAnimation(.easeInOut(duration: HUDLayout.animationDuration)) {
            applyLayout(animated: true)
        }
    }

    /// Computes bar metrics and frame for the current items and state. Both
    /// states are icons-only; hovering enlarges the panel, tabs and icons.
    private static func makeLayout(
        count: Int,
        visible: NSRect,
        expanded: Bool
    ) -> HUDLayout {
        let horizontalMargin: CGFloat = 16
        let available = max(120, visible.width - horizontalMargin * 2)
        let countF = CGFloat(max(1, count))

        let spacing: CGFloat = expanded ? 8 : 4
        let horizontalPadding: CGFloat = expanded ? 12 : 8
        let maxItemWidth: CGFloat = expanded ? 52 : 30
        let rawItemWidth = floor(
            (available - horizontalPadding * 2 - spacing * (countF - 1)) / countF
        )
        let itemWidth = max(12, min(maxItemWidth, rawItemWidth))
        let itemHeight: CGFloat = expanded ? 44 : 24
        let availableIcon = min(
            itemWidth - 6,
            itemHeight - (expanded ? 12 : 4)
        )
        let iconSize = max(8, min(expanded ? 28 : 18, availableIcon))
        return HUDLayout(
            itemWidth: itemWidth,
            iconSize: iconSize,
            itemHeight: itemHeight,
            itemSpacing: spacing,
            horizontalPadding: horizontalPadding,
            panelHeight: expanded ? 56 : 32,
            panelCornerRadius: expanded ? 16 : 12,
            // Keep the bottom edge fixed so a pointer inside the collapsed bar
            // stays inside the expanded bar while the transition runs.
            bottomOffset: 12
        )
    }

    private static func panelWidth(layout: HUDLayout, count: Int, available: CGFloat) -> CGFloat {
        let countF = CGFloat(count)
        let naturalWidth = layout.horizontalPadding * 2
            + countF * layout.itemWidth
            + layout.itemSpacing * (countF - 1)
        return min(available, max(40, naturalWidth))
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
        let panelWidth = Self.panelWidth(
            layout: layout,
            count: currentItems.count,
            available: available
        )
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
            contentModel.items = viewData
            contentModel.layout = layout
        }

        // Skip identical frame updates (the 300 ms scan calls update often)
        // so they cannot interrupt an in-flight hover expansion/collapse.
        guard lastTargetFrame != frame || !panel.isVisible else { return }
        lastTargetFrame = frame
        if animated && panel.isVisible {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = HUDLayout.animationDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                panel.animator().setFrame(frame, display: true)
            }
        } else {
            panel.setFrame(frame, display: true, animate: false)
        }
    }

    // MARK: Dock detection

    /// Returns whether the Dock is currently shown on-screen and, when it is
    /// a bottom Dock, the AppKit y coordinate of its top edge. Cached briefly
    /// per screen: enabling the HUD calls `update` on every scan tick, and the
    /// uncached query blocks the main thread on the Dock's Accessibility
    /// interface.
    private func dockInfo(for screen: NSScreen) -> (visible: Bool, bottomDockedTop: CGFloat?) {
        let now = ProcessInfo.processInfo.systemUptime
        if let cache = dockCache,
           cache.screenFrame == screen.frame,
           now - cache.time < 0.5 {
            return (cache.visible, cache.bottomDockedTop)
        }
        let info = computeDockInfo(for: screen)
        dockCache = (screen.frame, now, info.visible, info.bottomDockedTop)
        return info
    }

    private func computeDockInfo(for screen: NSScreen) -> (visible: Bool, bottomDockedTop: CGFloat?) {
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
        let appKitFrame = DisplayProvider.appKitFrame(
            forQuartzFrame: dockAXFrame,
            primaryScreen: primary
        )
        let isBottomDock = appKitFrame.height < screen.frame.height * 0.5
        return (true, isBottomDock ? appKitFrame.maxY : nil)
    }

    private func dockBarFrame(in app: AXUIElement) -> CGRect? {
        func findList(_ element: AXUIElement, depth: Int) -> CGRect? {
            if WindowGeometryProbe.role(of: element) == (kAXListRole as String),
               let listFrame = WindowGeometryProbe.frame(of: element) {
                return listFrame
            }
            guard depth < 2,
                  let children = WindowGeometryProbe.children(
                    of: element,
                    attribute: kAXChildrenAttribute as CFString
                  ) else {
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
