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

    // MARK: Packed (variable-width) layout

    func testPackedUniformWidthsMatchClassicLayout() {
        let classic = StripLayoutEngine.makeLayout(display: display, count: 6, activeIndex: 2)
        let packed = StripLayoutEngine.makePackedLayout(
            display: display,
            widths: Array(repeating: 720, count: 6),
            activeIndex: 2
        )
        XCTAssertEqual(packed.activeIndex, classic.activeIndex)
        XCTAssertEqual(packed.offset, classic.offset, accuracy: 0.001)
        XCTAssertEqual(packed.placements, classic.placements)
    }

    func testPackedNarrowerWindowsAreFlushWithoutGaps() {
        let widths: [CGFloat] = [500, 500, 500]
        let packed = StripLayoutEngine.makePackedLayout(
            display: display,
            widths: widths,
            activeIndex: 1
        )
        XCTAssertEqual(packed.offset, 30, accuracy: 0.001)
        guard case .visible(let x0) = packed.placements[0],
              case .visible(let x1) = packed.placements[1],
              case .visible(let x2) = packed.placements[2] else {
            return XCTFail("Expected all three packed windows to be visible")
        }
        XCTAssertEqual(x0 + widths[0], x1, accuracy: 0.001)
        XCTAssertEqual(x1 + widths[1], x2, accuracy: 0.001)
        XCTAssertEqual(x1 + widths[1] / 2, display.usableFrame.midX, accuracy: 0.001)
    }

    func testPackedActiveResizeMovesNeighborsOutwardWithoutShrinkingThem() {
        let base = StripLayoutEngine.makePackedLayout(
            display: display,
            widths: [720, 720, 720],
            activeIndex: 1
        )
        let resized = StripLayoutEngine.makePackedLayout(
            display: display,
            widths: [720, 900, 720],
            activeIndex: 1
        )
        guard case .visible(let bx0) = base.placements[0],
              case .visible(let bx1) = base.placements[1],
              case .visible(let bx2) = base.placements[2],
              case .visible(let rx0) = resized.placements[0],
              case .visible(let rx1) = resized.placements[1],
              case .visible(let rx2) = resized.placements[2] else {
            return XCTFail("Expected all packed windows to be visible")
        }
        // Active (900 wide) stays centered; left/right neighbours move 90 pt outward.
        XCTAssertEqual(rx1 + 450, display.usableFrame.midX, accuracy: 0.001)
        XCTAssertEqual(rx0, bx0 - 90, accuracy: 0.001)
        XCTAssertEqual(rx2, bx2 + 90, accuracy: 0.001)
        // Neighbours keep their widths and remain flush with the active window.
        XCTAssertEqual(rx0 + 720, rx1, accuracy: 0.001)
        XCTAssertEqual(rx1 + 900, rx2, accuracy: 0.001)
        XCTAssertEqual(rx1, bx1 - 90, accuracy: 0.001)
    }

    func testPackedEndpointClampsAtLeftEdge() {
        let packed = StripLayoutEngine.makePackedLayout(
            display: display,
            widths: [900, 720, 720],
            activeIndex: 0
        )
        XCTAssertEqual(packed.offset, 0)
        XCTAssertEqual(packed.placements[0], .visible(slotX: 0))
        XCTAssertEqual(packed.placements[1], .visible(slotX: 900))
        XCTAssertEqual(packed.placements[2], .parkedRight)
    }

    func testPackedTargetFrameUsesExactPackedOrigin() {
        let packed = StripLayoutEngine.makePackedLayout(
            display: display,
            widths: [500, 500, 500],
            activeIndex: 1
        )
        guard case .visible(let slotX) = packed.placements[1] else {
            return XCTFail("Active window should be visible")
        }
        let frame = StripLayoutEngine.targetFrame(
            for: packed.placements[1],
            actualSize: CGSize(width: 500, height: 800),
            display: display,
            slotWidth: 500
        )
        XCTAssertEqual(frame, CGRect(x: slotX, y: 25, width: 500, height: 800))
    }

    func testAnchoredPackedLayoutKeepsActiveOriginAndNeighboursFlush() {
        let packed = StripLayoutEngine.makePackedLayout(
            display: display,
            widths: [720, 760, 720],
            activeIndex: 1,
            anchoredActiveX: 100
        )
        // Active left edge stays where the mouse left it instead of centering.
        XCTAssertEqual(packed.placements[1], .visible(slotX: 100))
        // Left neighbour stays flush against the active window.
        guard case .visible(let leftX) = packed.placements[0] else {
            return XCTFail("Left neighbour should be partially visible")
        }
        XCTAssertEqual(leftX + 720, 100, accuracy: 0.001)
        // Right neighbour starts exactly where the active window ends.
        XCTAssertEqual(packed.placements[2], .visible(slotX: 860))
    }

    func testPackedGapSeparatesWindowsEqually() {
        let gap: CGFloat = 12
        let widths: [CGFloat] = [500, 500, 500]
        let packed = StripLayoutEngine.makePackedLayout(
            display: display,
            widths: widths,
            activeIndex: 1,
            gap: gap
        )
        guard case .visible(let x0) = packed.placements[0],
              case .visible(let x1) = packed.placements[1],
              case .visible(let x2) = packed.placements[2] else {
            return XCTFail("Expected all three gapped windows to be visible")
        }
        XCTAssertEqual(x1 - (x0 + widths[0]), gap, accuracy: 0.001)
        XCTAssertEqual(x2 - (x1 + widths[1]), gap, accuracy: 0.001)
        XCTAssertEqual(x1 + widths[1] / 2, display.usableFrame.midX, accuracy: 0.001)
    }

    func testPackedGapAnchoredLayoutKeepsGapAroundResizedWindow() {
        let gap: CGFloat = 12
        let widths: [CGFloat] = [500, 600, 500]
        let packed = StripLayoutEngine.makePackedLayout(
            display: display,
            widths: widths,
            activeIndex: 1,
            anchoredActiveX: 450,
            anchoredWindowIndex: 1,
            gap: gap
        )
        XCTAssertEqual(packed.placements[1], .visible(slotX: 450))
        guard case .visible(let x0) = packed.placements[0],
              case .visible(let x2) = packed.placements[2] else {
            return XCTFail("Expected visible neighbours around anchored window")
        }
        XCTAssertEqual(x0 + widths[0] + gap, 450, accuracy: 0.001)
        XCTAssertEqual(450 + widths[1] + gap, x2, accuracy: 0.001)
    }

    func testPackedRetinaFramesSnapFlushWithoutSeams() {
        let retina = DisplayGeometry(
            usableFrame: CGRect(x: 0, y: 25, width: 1512, height: 907),
            fullFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            sliver: 3,
            backingScale: 2
        )
        let widths: [CGFloat] = [503.3, 499.7, 511.1]
        let packed = StripLayoutEngine.makePackedLayout(
            display: retina,
            widths: widths,
            activeIndex: 1
        )
        let frames = (0..<3).map { index in
            StripLayoutEngine.targetFrame(
                for: packed.placements[index],
                actualSize: CGSize(width: widths[index], height: 907),
                display: retina,
                slotWidth: widths[index]
            )
        }
        XCTAssertEqual(frames[0].maxX, frames[1].minX, accuracy: 0.0001)
        XCTAssertEqual(frames[1].maxX, frames[2].minX, accuracy: 0.0001)
        for frame in frames {
            XCTAssertEqual(frame.minX * 2, (frame.minX * 2).rounded(), accuracy: 0.0001)
            XCTAssertEqual(frame.width * 2, (frame.width * 2).rounded(), accuracy: 0.0001)
        }
    }

    func testAnchoredPackedLayoutCanAnchorNonActiveEdgeWindow() {
        // Resizing the left-most window while the middle one stays active must
        // keep the left window's left edge under the cursor and stay flush.
        let packed = StripLayoutEngine.makePackedLayout(
            display: display,
            widths: [500, 500, 500],
            activeIndex: 1,
            anchoredActiveX: 80,
            anchoredWindowIndex: 0
        )
        XCTAssertEqual(packed.placements[0], .visible(slotX: 80))
        XCTAssertEqual(packed.placements[1], .visible(slotX: 580))
        XCTAssertEqual(packed.placements[2], .visible(slotX: 1080))
    }

    func testAnchoredPackedLayoutAtRightEdgeStaysOnScreen() {
        let packed = StripLayoutEngine.makePackedLayout(
            display: display,
            widths: [720, 720, 792],
            activeIndex: 2,
            anchoredActiveX: 648
        )
        guard case .visible(let activeX) = packed.placements[2] else {
            return XCTFail("Active window should be visible")
        }
        XCTAssertEqual(activeX, 648, accuracy: 0.001)
        XCTAssertEqual(activeX + 792, display.usableFrame.maxX, accuracy: 0.001)
        // The immediate left neighbour is still flush; the far-left one is parked.
        guard case .visible(let leftX) = packed.placements[1] else {
            return XCTFail("Middle window should be visible")
        }
        XCTAssertEqual(leftX + 720, 648, accuracy: 0.001)
        XCTAssertEqual(packed.placements[0], .parkedLeft)
    }
}
