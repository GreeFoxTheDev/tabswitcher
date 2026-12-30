import CoreGraphics
import Foundation

/// Where one strip member should be placed.
public enum WindowPlacement: Equatable, Sendable {
    /// A slot intersecting the viewport. The associated value is the slot's
    /// left edge in global top-left coordinates.
    case visible(slotX: CGFloat)

    /// Outside the viewport to the left: show only a thin right-hand sliver.
    case parkedLeft

    /// Outside the viewport to the right: show only a thin left-hand sliver.
    case parkedRight
}

/// The complete geometric result of a carousel scroll position.
public struct StripLayout: Equatable, Sendable {
    public let activeIndex: Int
    public let offset: CGFloat
    public let slotWidth: CGFloat
    public let placements: [WindowPlacement]
}

/// Geometry for a packed strip whose members have individual widths.
///
/// Every window is laid out edge-to-edge in order using its actual width, so
/// there are no gaps between neighbours even when an app clamps a window to a
/// size smaller or larger than half the display. The active window is centered
/// when the strip is wider than the viewport; the scroll offset clamps at both
/// ends so no blank space is exposed.
public struct PackedStripLayout: Equatable, Sendable {
    public let activeIndex: Int
    public let offset: CGFloat
    public let placements: [WindowPlacement]

    public init(activeIndex: Int, offset: CGFloat, placements: [WindowPlacement]) {
        self.activeIndex = activeIndex
        self.offset = offset
        self.placements = placements
    }
}

/// Pure geometry for the horizontal strip.
///
/// Window width is one slot (`usableWidth / 2`), exactly half of the viewport.
/// An active window in the middle of the strip is centered; neighboring
/// windows peek in from both sides. At either end the strip stops scrolling so
/// the active window sits in the left or right half instead of exposing blank
/// space.
public enum StripLayoutEngine {
    public static func makeLayout(
        display: DisplayGeometry,
        count: Int,
        activeIndex: Int
    ) -> StripLayout {
        let usable = display.usableFrame
        let slotWidth = max(0, usable.width / 2)

        guard count > 0, slotWidth > 0, usable.height > 0 else {
            return StripLayout(
                activeIndex: 0,
                offset: 0,
                slotWidth: slotWidth,
                placements: []
            )
        }

        let index = min(max(activeIndex, 0), count - 1)
        let maxOffset = max(0, CGFloat(count - 2) * slotWidth)
        let desiredOffset = CGFloat(index) * slotWidth - slotWidth / 2
        let offset = min(max(desiredOffset, 0), maxOffset)

        var placements: [WindowPlacement] = []
        placements.reserveCapacity(count)

        // A tiny epsilon avoids a floating-point boundary window being treated
        // as visible when it has no actual on-screen area.
        let epsilon: CGFloat = 0.0001

        for position in 0..<count {
            let slotX = usable.minX + CGFloat(position) * slotWidth - offset
            if slotX + slotWidth <= usable.minX + epsilon {
                placements.append(.parkedLeft)
            } else if slotX >= usable.maxX - epsilon {
                placements.append(.parkedRight)
            } else {
                placements.append(.visible(slotX: slotX))
            }
        }

        return StripLayout(
            activeIndex: index,
            offset: offset,
            slotWidth: slotWidth,
            placements: placements
        )
    }

    /// Builds a packed layout from each window's actual width.
    ///
    /// Visible placements carry the exact left edge of the window (not a
    /// uniform slot); call `targetFrame(for:actualSize:display:slotWidth:)`
    /// with `slotWidth == actualSize.width` so the frame starts exactly there.
    /// - Parameter anchoredActiveX: When non-nil, the left edge of the window
    ///   at `anchoredWindowIndex` (the active window by default) is pinned to
    ///   this global x coordinate instead of centering the active window. Mouse
    ///   resizing uses this so the resized window stays under the cursor while
    ///   neighbours reflow around it; setting `anchoredWindowIndex` lets any
    ///   managed window, including one on a screen edge, be the anchor.
    public static func makePackedLayout(
        display: DisplayGeometry,
        widths: [CGFloat],
        activeIndex: Int,
        anchoredActiveX: CGFloat? = nil,
        anchoredWindowIndex: Int? = nil,
        gap: CGFloat = 0
    ) -> PackedStripLayout {
        let usable = display.usableFrame
        let sanitized = widths.map { max(0, $0) }
        guard !sanitized.isEmpty, usable.width > 0, usable.height > 0 else {
            return PackedStripLayout(activeIndex: 0, offset: 0, placements: [])
        }

        let count = sanitized.count
        let index = min(max(activeIndex, 0), count - 1)
        let safeGap = max(0, gap)
        let activeStart = sanitized[0..<index].reduce(0, +) + safeGap * CGFloat(index)
        let activeWidth = sanitized[index]
        let epsilon: CGFloat = 0.0001
        var xs: [CGFloat] = []
        xs.reserveCapacity(count)
        var offset: CGFloat

        if let anchoredActiveX {
            let anchorIndex = min(max(anchoredWindowIndex ?? index, 0), count - 1)
            let anchorStart = sanitized[0..<anchorIndex].reduce(0, +)
                + safeGap * CGFloat(anchorIndex)
            let stripStartX = anchoredActiveX - anchorStart
            offset = usable.minX - stripStartX
            var cursor: CGFloat = 0
            for (position, width) in sanitized.enumerated() {
                xs.append(stripStartX + cursor)
                cursor += width
                if position < count - 1 { cursor += safeGap }
            }
        } else {
            let totalWidth = sanitized.reduce(0, +)
                + safeGap * CGFloat(max(0, count - 1))
            let maxOffset = max(0, totalWidth - usable.width)
            let desiredOffset = activeStart + activeWidth / 2 - usable.width / 2
            offset = min(max(desiredOffset, 0), maxOffset)
            var cursor: CGFloat = 0
            for (position, width) in sanitized.enumerated() {
                xs.append(usable.minX + cursor - offset)
                cursor += width
                if position < count - 1 { cursor += safeGap }
            }
        }

        var placements: [WindowPlacement] = []
        placements.reserveCapacity(count)
        for (x, width) in zip(xs, sanitized) {
            if width <= epsilon || x + width <= usable.minX + epsilon {
                placements.append(.parkedLeft)
            } else if x >= usable.maxX - epsilon {
                placements.append(.parkedRight)
            } else {
                placements.append(.visible(slotX: x))
            }
        }

        return PackedStripLayout(activeIndex: index, offset: offset, placements: placements)
    }

    /// Computes the final window frame after the app has clamped the requested
    /// size. In uniform layouts windows smaller than a slot are centered in it;
    /// larger windows overflow symmetrically. Pass a custom `slotWidth` for
    /// packed layouts, where it is the window's own layout width. Parked windows
    /// are vertically centered and leave only `display.sliver` points visible.
    public static func targetFrame(
        for placement: WindowPlacement,
        actualSize: CGSize,
        display: DisplayGeometry,
        slotWidth customSlotWidth: CGFloat? = nil
    ) -> CGRect {
        let usable = display.usableFrame
        let width = max(0, actualSize.width)
        let height = max(0, actualSize.height)
        let slotWidth = customSlotWidth ?? (usable.width / 2)
        let centeredY = usable.minY + (usable.height - height) / 2

        let frame: CGRect
        switch placement {
        case .visible(let slotX):
            frame = CGRect(
                x: slotX + (slotWidth - width) / 2,
                y: centeredY,
                width: width,
                height: height
            )

        case .parkedLeft:
            let visibleWidth = min(display.sliver, width)
            frame = CGRect(
                x: usable.minX - width + visibleWidth,
                y: centeredY,
                width: width,
                height: height
            )

        case .parkedRight:
            let visibleWidth = min(display.sliver, width)
            frame = CGRect(
                x: usable.maxX - visibleWidth,
                y: centeredY,
                width: width,
                height: height
            )
        }
        return frame.snappedToPixel(scale: display.backingScale)
    }
}
