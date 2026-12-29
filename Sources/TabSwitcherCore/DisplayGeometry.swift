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

    public init(usableFrame: CGRect, fullFrame: CGRect, sliver: CGFloat = 3) {
        self.usableFrame = usableFrame
        self.fullFrame = fullFrame
        self.sliver = max(0, sliver)
    }
}
