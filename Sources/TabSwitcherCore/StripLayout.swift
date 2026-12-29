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

    /// Computes the final window frame after the app has clamped the requested
    /// size. Windows smaller than a slot are centered in it; larger windows
    /// overflow symmetrically. Parked windows are vertically centered and
    /// leave only `display.sliver` points visible at the edge.
    public static func targetFrame(
        for placement: WindowPlacement,
        actualSize: CGSize,
        display: DisplayGeometry
    ) -> CGRect {
        let usable = display.usableFrame
        let width = max(0, actualSize.width)
        let height = max(0, actualSize.height)
        let slotWidth = usable.width / 2
        let centeredY = usable.minY + (usable.height - height) / 2

        switch placement {
        case .visible(let slotX):
            return CGRect(
                x: slotX + (slotWidth - width) / 2,
                y: centeredY,
                width: width,
                height: height
            )

        case .parkedLeft:
            let visibleWidth = min(display.sliver, width)
            return CGRect(
                x: usable.minX - width + visibleWidth,
                y: centeredY,
                width: width,
                height: height
            )

        case .parkedRight:
            let visibleWidth = min(display.sliver, width)
            return CGRect(
                x: usable.maxX - visibleWidth,
                y: centeredY,
                width: width,
                height: height
            )
        }
    }
}
