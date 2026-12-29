import AppKit
import SwiftUI

struct HUDItemViewData: Identifiable {
    let id: String
    let appName: String
    let title: String
    let icon: NSImage?
}

/// Content of the optional HUD. It deliberately has no active highlight,
/// border, or focus cue: focus is shown only by the real window's native
/// active appearance.
struct HUDContentView: View {
    let items: [HUDItemViewData]
    let itemWidth: CGFloat
    let showsTitles: Bool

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
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .foregroundStyle(.primary)
                    }
                }
                .frame(width: itemWidth, alignment: .leading)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 38)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// A click-through, non-activating panel that never becomes key or main.
final class HUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Owns the floating HUD panel. It is shown with `orderFrontRegardless()` and
/// never activates TabSwitcher or takes keyboard focus.
final class HUDController {
    private let panel: HUDPanel
    private let hostingView: NSHostingView<HUDContentView>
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
        panel.ignoresMouseEvents = true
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

        hostingView = NSHostingView(
            rootView: HUDContentView(items: [], itemWidth: 120, showsTitles: true)
        )
        hostingView.frame = NSRect(x: 0, y: 0, width: 320, height: 38)
        hostingView.autoresizingMask = [.width, .height]
        panel.contentView = hostingView
    }

    func update(items: [HUDItem], screen: NSScreen?) {
        guard let screen, !items.isEmpty else {
            hide()
            return
        }

        let visible = screen.visibleFrame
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
            y: floor(visible.minY + 12),
            width: panelWidth,
            height: panelHeight
        )

        let viewData = items.map { item -> HUDItemViewData in
            HUDItemViewData(
                id: item.id,
                appName: item.appName,
                title: item.title,
                icon: icon(for: item)
            )
        }

        hostingView.rootView = HUDContentView(
            items: viewData,
            itemWidth: itemWidth,
            showsTitles: showsTitles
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
