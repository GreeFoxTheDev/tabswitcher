import CoreGraphics
import Foundation

/// Converts between AppKit's bottom-left global screen coordinates and
/// Quartz/Accessibility's top-left global coordinates (origin at the top-left
/// of the primary display, Y increasing downward, negative origins allowed for
/// secondary displays).
///
/// AppKit and Quartz share the horizontal axis: secondary displays to the left
/// have negative X in both spaces. The vertical axis is mirrored about the top
/// edge of the primary display, so converting a rect flips its min/max Y while
/// preserving its height.
public struct CoordinateSpace: Equatable, Sendable {
    /// The AppKit frame of the primary display. Its `maxY` is the horizontal
    /// mirror line between the two coordinate spaces.
    public let primaryFrame: CGRect

    public init(primaryFrame: CGRect) {
        self.primaryFrame = primaryFrame
    }

    public init(primaryHeight: CGFloat) {
        self.primaryFrame = CGRect(x: 0, y: 0, width: 0, height: primaryHeight)
    }

    public func appKitPointToQuartz(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x, y: primaryFrame.maxY - point.y)
    }

    public func quartzPointToAppKit(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x, y: primaryFrame.maxY - point.y)
    }

    public func appKitRectToQuartz(_ rect: CGRect) -> CGRect {
        let minY = primaryFrame.maxY - rect.maxY
        return CGRect(x: rect.minX, y: minY, width: rect.width, height: rect.height)
    }

    public func quartzRectToAppKit(_ rect: CGRect) -> CGRect {
        let minY = primaryFrame.maxY - rect.maxY
        return CGRect(x: rect.minX, y: minY, width: rect.width, height: rect.height)
    }

    /// Builds the canonical Quartz geometry for one AppKit screen, preserving
    /// the menu-bar/Dock inset already encoded in `visibleFrame` and recording
    /// the display's backing scale for pixel snapping.
    public func displayGeometry(
        appKitFrame: CGRect,
        appKitVisibleFrame: CGRect,
        backingScale: CGFloat,
        sliver: CGFloat = 3
    ) -> DisplayGeometry {
        DisplayGeometry(
            usableFrame: appKitRectToQuartz(appKitVisibleFrame),
            fullFrame: appKitRectToQuartz(appKitFrame),
            sliver: sliver,
            backingScale: max(0.5, backingScale)
        )
    }
}

public extension CGFloat {
    /// Rounds to the nearest device pixel edge for the given backing scale.
    func snappedToPixel(scale: CGFloat) -> CGFloat {
        guard scale > 0, isFinite else { return self }
        return (self * scale).rounded(.toNearestOrAwayFromZero) / scale
    }
}

public extension CGPoint {
    func snappedToPixel(scale: CGFloat) -> CGPoint {
        CGPoint(x: x.snappedToPixel(scale: scale), y: y.snappedToPixel(scale: scale))
    }
}

public extension CGRect {
    /// Snaps every edge independently to the backing pixel grid. Two adjacent
    /// rects sharing an edge (`a.maxX == b.minX`) remain exactly flush because
    /// the shared edge rounds to the same pixel.
    func snappedToPixel(scale: CGFloat) -> CGRect {
        guard scale > 0,
              minX.isFinite, maxX.isFinite,
              minY.isFinite, maxY.isFinite else { return self }
        let minX = self.minX.snappedToPixel(scale: scale)
        let maxX = self.maxX.snappedToPixel(scale: scale)
        let minY = self.minY.snappedToPixel(scale: scale)
        let maxY = self.maxY.snappedToPixel(scale: scale)
        return CGRect(
            x: minX,
            y: minY,
            width: max(0, maxX - minX),
            height: max(0, maxY - minY)
        )
    }
}
