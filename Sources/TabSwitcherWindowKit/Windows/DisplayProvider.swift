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
        // NSScreen.screens.first is the primary display and shares its origin
        // with the Quartz global coordinate space's vertical mirror line.
        let space = CoordinateSpace(primaryFrame: screen.frame)
        let geometry = space.displayGeometry(
            appKitFrame: screen.frame,
            appKitVisibleFrame: screen.visibleFrame,
            backingScale: screen.backingScaleFactor,
            sliver: 3
        )
        return PrimaryDisplay(geometry: geometry, screen: screen)
    }

    /// AppKit frame of a Quartz-coordinate rect on the primary display.
    public static func appKitFrame(
        forQuartzFrame frame: CGRect,
        primaryScreen: NSScreen? = nil
    ) -> CGRect {
        guard let primary = primaryScreen ?? NSScreen.screens.first else { return frame }
        return CoordinateSpace(primaryFrame: primary.frame).quartzRectToAppKit(frame)
    }

    /// Quartz-coordinate rect for an AppKit global screen rect.
    public static func quartzFrame(
        forAppKitFrame frame: CGRect,
        primaryScreen: NSScreen? = nil
    ) -> CGRect {
        guard let primary = primaryScreen ?? NSScreen.screens.first else { return frame }
        return CoordinateSpace(primaryFrame: primary.frame).appKitRectToQuartz(frame)
    }
}
