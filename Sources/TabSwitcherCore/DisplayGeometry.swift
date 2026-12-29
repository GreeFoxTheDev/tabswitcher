import CoreGraphics
import Foundation

/// The primary display geometry expressed in top-left global coordinates,
/// matching both Accessibility positions and `CGWindowBounds`.
public struct DisplayGeometry: Equatable, Sendable {
    /// The usable area: between the menu bar and the Dock.
    public let usableFrame: CGRect

    /// The complete display frame, including the menu bar and Dock.
    public let fullFrame: CGRect

    /// How many points of a parked window remain visible at the screen edge.
    public let sliver: CGFloat

    /// Backing scale of the display (2 for Retina, 1 for non-Retina). Used to
    /// snap resting window edges to device pixels and eliminate 1 px seams.
    public let backingScale: CGFloat

    public init(
        usableFrame: CGRect,
        fullFrame: CGRect,
        sliver: CGFloat = 3,
        backingScale: CGFloat = 1
    ) {
        self.usableFrame = usableFrame
        self.fullFrame = fullFrame
        self.sliver = max(0, sliver)
        self.backingScale = max(0.5, backingScale)
    }
}
