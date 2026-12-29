import AppKit
import CoreGraphics
import TabSwitcherCore

/// Converts AppKit screen geometry into the top-left global coordinate space
/// used by Accessibility and Core Graphics.
public enum DisplayProvider {
    public struct PrimaryDisplay {
        public let geometry: DisplayGeometry
        public let screen: NSScreen

        public init(geometry: DisplayGeometry, screen: NSScreen) {
            self.geometry = geometry
            self.screen = screen
        }
    }

    /// The primary display: the screen at index zero, containing the menu bar.
    public static func primaryDisplay() -> PrimaryDisplay? {
        guard let screen = NSScreen.screens.first else { return nil }
        let primaryHeight = screen.frame.maxY
        let cocoaUsable = screen.visibleFrame
        let cocoaFull = screen.frame

        let usable = CGRect(
            x: cocoaUsable.minX,
            y: primaryHeight - cocoaUsable.maxY,
            width: cocoaUsable.width,
            height: cocoaUsable.height
        )
        let full = CGRect(
            x: cocoaFull.minX,
            y: primaryHeight - cocoaFull.maxY,
            width: cocoaFull.width,
            height: cocoaFull.height
        )

        return PrimaryDisplay(
            geometry: DisplayGeometry(usableFrame: usable, fullFrame: full, sliver: 3),
            screen: screen
        )
    }
}
