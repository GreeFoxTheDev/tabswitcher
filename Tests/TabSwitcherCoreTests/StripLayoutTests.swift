import CoreGraphics
import XCTest
@testable import TabSwitcherCore

final class StripLayoutTests: XCTestCase {
    private let display = DisplayGeometry(
        usableFrame: CGRect(x: 0, y: 25, width: 1440, height: 800),
        fullFrame: CGRect(x: 0, y: 0, width: 1440, height: 875),
        sliver: 3
    )

    func testEmptyLayout() {
        let layout = StripLayoutEngine.makeLayout(display: display, count: 0, activeIndex: 0)
        XCTAssertEqual(layout.placements, [])
        XCTAssertEqual(layout.slotWidth, 720)
    }

    func testSingleWindowOccupiesLeftHalf() {
        let layout = StripLayoutEngine.makeLayout(display: display, count: 1, activeIndex: 0)
        XCTAssertEqual(layout.offset, 0)
        XCTAssertEqual(layout.placements, [.visible(slotX: 0)])

        let frame = StripLayoutEngine.targetFrame(
            for: layout.placements[0],
            actualSize: CGSize(width: 720, height: 800),
            display: display
        )
        XCTAssertEqual(frame, CGRect(x: 0, y: 25, width: 720, height: 800))
    }

    func testTwoWindowsFitWithoutScrolling() {
        for active in 0..<2 {
            let layout = StripLayoutEngine.makeLayout(display: display, count: 2, activeIndex: active)
            XCTAssertEqual(layout.offset, 0)
            XCTAssertEqual(layout.placements, [.visible(slotX: 0), .visible(slotX: 720)])
        }
    }

    func testMiddleWindowIsCenteredWithBothNeighborsPeeking() {
        let layout = StripLayoutEngine.makeLayout(display: display, count: 6, activeIndex: 2)
        XCTAssertEqual(layout.offset, 1080) // 2 * 720 - 360
        XCTAssertEqual(layout.placements[0], .parkedLeft)
        XCTAssertEqual(layout.placements[1], .visible(slotX: -360))
        XCTAssertEqual(layout.placements[2], .visible(slotX: 360))
        XCTAssertEqual(layout.placements[3], .visible(slotX: 1080))
        XCTAssertEqual(layout.placements[4], .parkedRight)
        XCTAssertEqual(layout.placements[5], .parkedRight)
    }

    func testFirstAndLastClamp() {
        let first = StripLayoutEngine.makeLayout(display: display, count: 6, activeIndex: 0)
        XCTAssertEqual(first.offset, 0)
        XCTAssertEqual(first.placements[0], .visible(slotX: 0))
        XCTAssertEqual(first.placements[1], .visible(slotX: 720))
        XCTAssertEqual(Array(first.placements[2...]), [.parkedRight, .parkedRight, .parkedRight, .parkedRight])

        let last = StripLayoutEngine.makeLayout(display: display, count: 6, activeIndex: 5)
        XCTAssertEqual(last.offset, 2880) // (6 - 2) * 720
        XCTAssertEqual(last.placements[4], .visible(slotX: 0))
        XCTAssertEqual(last.placements[5], .visible(slotX: 720))
        XCTAssertEqual(Array(last.placements[0..<4]), [.parkedLeft, .parkedLeft, .parkedLeft, .parkedLeft])
    }

    func testEveryActiveWindowIsFullyVisible() {
        for count in 1...8 {
            for active in 0..<count {
                let layout = StripLayoutEngine.makeLayout(display: display, count: count, activeIndex: active)
                guard case .visible(let slotX) = layout.placements[active] else {
                    return XCTFail("Active window \(active) of \(count) is not visible")
                }
                XCTAssertGreaterThanOrEqual(slotX, display.usableFrame.minX - 0.001)
                XCTAssertLessThanOrEqual(slotX + layout.slotWidth, display.usableFrame.maxX + 0.001)
            }
        }
    }

    func testParkingUsesActualWindowSizeAndKeepsSliver() {
        let parkedLeft = StripLayoutEngine.targetFrame(
            for: .parkedLeft,
            actualSize: CGSize(width: 900, height: 700),
            display: display
        )
        XCTAssertEqual(parkedLeft.minX, -897)
        XCTAssertEqual(parkedLeft.maxX, 3)
        XCTAssertEqual(parkedLeft.midY, display.usableFrame.midY)

        let parkedRight = StripLayoutEngine.targetFrame(
            for: .parkedRight,
            actualSize: CGSize(width: 900, height: 700),
            display: display
        )
        XCTAssertEqual(parkedRight.minX, 1437)
        XCTAssertEqual(parkedRight.maxX, 2337)
    }

    func testClampedSmallerWindowIsCenteredInSlot() {
        let frame = StripLayoutEngine.targetFrame(
            for: .visible(slotX: 360),
            actualSize: CGSize(width: 500, height: 600),
            display: display
        )
        XCTAssertEqual(frame, CGRect(x: 470, y: 125, width: 500, height: 600))
    }

    func testOversizedWindowOverflowsSymmetrically() {
        let frame = StripLayoutEngine.targetFrame(
            for: .visible(slotX: 0),
            actualSize: CGSize(width: 900, height: 800),
            display: display
        )
        XCTAssertEqual(frame, CGRect(x: -90, y: 25, width: 900, height: 800))
    }

    func testNonZeroScreenOrigin() {
        let secondary = DisplayGeometry(
            usableFrame: CGRect(x: -1920, y: 40, width: 1920, height: 1040),
            fullFrame: CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        )
        let layout = StripLayoutEngine.makeLayout(display: secondary, count: 4, activeIndex: 1)
        XCTAssertEqual(layout.offset, 480)
        XCTAssertEqual(layout.placements[0], .visible(slotX: -2400)) // -1920 + 0 - 480
        XCTAssertEqual(layout.placements[1], .visible(slotX: -1440))
        XCTAssertEqual(layout.placements[2], .visible(slotX: -480))
        XCTAssertEqual(layout.placements[3], .parkedRight)
    }
}
