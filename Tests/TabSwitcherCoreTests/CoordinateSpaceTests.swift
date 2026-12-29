import CoreGraphics
import XCTest
@testable import TabSwitcherCore

final class CoordinateSpaceTests: XCTestCase {
    private let primary = CGRect(x: 0, y: 0, width: 1512, height: 982)
    private var space: CoordinateSpace { CoordinateSpace(primaryFrame: primary) }

    func testSingleDisplayConversionRoundTripsAndRespectsInsets() {
        let appKitFrame = CGRect(x: 0, y: 75, width: 1512, height: 907)
        let quartz = space.appKitRectToQuartz(appKitFrame)
        XCTAssertEqual(quartz, CGRect(x: 0, y: 0, width: 1512, height: 907))
        XCTAssertEqual(space.quartzRectToAppKit(quartz), appKitFrame)

        let geometry = space.displayGeometry(
            appKitFrame: primary,
            appKitVisibleFrame: CGRect(x: 0, y: 75, width: 1512, height: 882),
            backingScale: 2
        )
        // 25 pt menu bar, 907 pt usable, 959 pt full.
        XCTAssertEqual(geometry.fullFrame, CGRect(x: 0, y: 0, width: 1512, height: 982))
        XCTAssertEqual(geometry.usableFrame, CGRect(x: 0, y: 25, width: 1512, height: 882))
        XCTAssertEqual(geometry.backingScale, 2)
    }

    func testDualDisplayWithNegativeOrigin() {
        // Secondary display to the left of the primary, same vertical band.
        let secondaryAppKit = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        let converted = space.appKitRectToQuartz(secondaryAppKit)
        XCTAssertEqual(converted, CGRect(x: -1920, y: -98, width: 1920, height: 1080))
        XCTAssertEqual(space.quartzRectToAppKit(converted), secondaryAppKit)
    }

    func testTripleDisplayWithNegativeXAndY() {
        // Display below the primary: AppKit Y is negative, Quartz Y is positive.
        let belowAppKit = CGRect(x: 0, y: -900, width: 1200, height: 900)
        let below = space.appKitRectToQuartz(belowAppKit)
        XCTAssertEqual(below, CGRect(x: 0, y: 982, width: 1200, height: 900))

        // Display left and above the primary: negative X, positive Y in both.
        let aboveLeftAppKit = CGRect(x: -1600, y: 200, width: 1600, height: 900)
        let aboveLeft = space.appKitRectToQuartz(aboveLeftAppKit)
        XCTAssertEqual(aboveLeft, CGRect(x: -1600, y: -118, width: 1600, height: 900))
        XCTAssertEqual(space.quartzRectToAppKit(aboveLeft), aboveLeftAppKit)

        let pointAppKit = CGPoint(x: -1600, y: 1100)
        let pointQuartz = space.appKitPointToQuartz(pointAppKit)
        XCTAssertEqual(pointQuartz, CGPoint(x: -1600, y: -118))
        XCTAssertEqual(space.quartzPointToAppKit(pointQuartz), pointAppKit)
    }

    func testPixelSnappingMixedRetinaAndNonRetina() {
        let rect = CGRect(x: 10.25, y: 20.75, width: 100.4, height: 50.2)
        let retina = rect.snappedToPixel(scale: 2)
        XCTAssertEqual(retina.minX, 10.5)
        XCTAssertEqual(retina.maxX, 110.5)
        XCTAssertEqual(retina.minY, 21.0)
        XCTAssertEqual(retina.maxY, 71.0)

        let nonRetina = rect.snappedToPixel(scale: 1)
        XCTAssertEqual(nonRetina, CGRect(x: 10, y: 21, width: 101, height: 50))
    }

    func testPixelSnappingKeepsAdjacentEdgesFlush() {
        let a = CGRect(x: 0.0, y: 0, width: 321.3, height: 400)
        let b = CGRect(x: 321.3, y: 0, width: 400.4, height: 400)
        for scale in [1.0, 2.0, 3.0] as [CGFloat] {
            let snappedA = a.snappedToPixel(scale: scale)
            let snappedB = b.snappedToPixel(scale: scale)
            XCTAssertEqual(snappedA.maxX, snappedB.minX, accuracy: 0.0001)
        }
    }

    func testNotchedMenuBarAndDockInsetsPreserved() {
        // MacBook-like screen: notch menu bar (37 pt) and Dock (70 pt).
        let full = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let visible = CGRect(x: 0, y: 70, width: 1512, height: 875)
        let geometry = space.displayGeometry(
            appKitFrame: full,
            appKitVisibleFrame: visible,
            backingScale: 2
        )
        XCTAssertEqual(geometry.usableFrame, CGRect(x: 0, y: 37, width: 1512, height: 875))
        XCTAssertEqual(geometry.usableFrame.maxY, geometry.fullFrame.maxY - 70)
    }
}
