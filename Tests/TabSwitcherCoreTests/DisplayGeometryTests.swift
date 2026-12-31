import CoreGraphics
import XCTest
@testable import TabSwitcherCore

final class DisplayGeometryTests: XCTestCase {
    private let full = CGRect(x: 0, y: 0, width: 1512, height: 982)

    func testCoversFullScreenAcceptsExactAndSlightlyOverhangingFrames() {
        XCTAssertTrue(DisplayGeometry.coversFullScreen(full, fullFrame: full))
        XCTAssertTrue(
            DisplayGeometry.coversFullScreen(
                CGRect(x: -2, y: 0, width: 1516, height: 982),
                fullFrame: full
            )
        )
        // Within the 4 pt tolerance at every edge.
        XCTAssertTrue(
            DisplayGeometry.coversFullScreen(
                CGRect(x: 3, y: 3, width: 1506, height: 976),
                fullFrame: full
            )
        )
    }

    func testCoversFullScreenRejectsUsableFrameAndPartialWindows() {
        // A normal tiled window that respects the menu bar is not full-screen.
        XCTAssertFalse(
            DisplayGeometry.coversFullScreen(
                CGRect(x: 0, y: 25, width: 1512, height: 882),
                fullFrame: full
            )
        )
        // Wider than the tolerance on one edge.
        XCTAssertFalse(
            DisplayGeometry.coversFullScreen(
                CGRect(x: 5, y: 0, width: 1507, height: 982),
                fullFrame: full
            )
        )
        XCTAssertFalse(
            DisplayGeometry.coversFullScreen(
                CGRect(x: 0, y: 0, width: 756, height: 982),
                fullFrame: full
            )
        )
    }
}
