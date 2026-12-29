import CoreGraphics
import XCTest
@testable import TabSwitcherCore

final class WindowMatcherTests: XCTestCase {
    private let frameA = CGRect(x: 100, y: 100, width: 800, height: 600)
    private let frameB = CGRect(x: 300, y: 150, width: 700, height: 500)
    private let frameC = CGRect(x: 50, y: 200, width: 400, height: 300)

    func testExactGeometryMatches() {
        let ax = [MatchableWindow(frame: frameA), MatchableWindow(frame: frameB)]
        let cg = [MatchableWindow(frame: frameB), MatchableWindow(frame: frameA)]
        let matches = WindowMatcher.match(ax: ax, cg: cg)
        XCTAssertEqual(matches, [
            WindowMatch(axIndex: 0, cgIndex: 1),
            WindowMatch(axIndex: 1, cgIndex: 0)
        ])
    }

    func testSmallCoordinateDifferenceMatchesWithinTolerance() {
        let shifted = frameA.offsetBy(dx: 1.5, dy: -1)
        let matches = WindowMatcher.match(ax: [MatchableWindow(frame: frameA)], cg: [MatchableWindow(frame: shifted)])
        XCTAssertEqual(matches, [WindowMatch(axIndex: 0, cgIndex: 0)])
    }

    func testFarApartWindowsDoNotMatch() {
        let far = frameA.offsetBy(dx: 400, dy: 0)
        let matches = WindowMatcher.match(ax: [MatchableWindow(frame: frameA)], cg: [MatchableWindow(frame: far)])
        XCTAssertTrue(matches.isEmpty)
    }

    func testPriorPairIsPreservedEvenWhenFramesDiffer() {
        let moved = frameA.offsetBy(dx: 5000, dy: 0)
        let matches = WindowMatcher.match(
            ax: [MatchableWindow(frame: moved), MatchableWindow(frame: frameB)],
            cg: [MatchableWindow(frame: frameB), MatchableWindow(frame: frameA)],
            prior: [0: 1]
        )
        XCTAssertTrue(matches.contains(WindowMatch(axIndex: 0, cgIndex: 1)))
        XCTAssertTrue(matches.contains(WindowMatch(axIndex: 1, cgIndex: 0)))
    }

    func testTitleAgreementBreaksGeometryTie() {
        // Two identical frames (for example two windows of the same size at the
        // same origin). Titles decide which AX window gets which CG window.
        let ax = [
            MatchableWindow(frame: frameA, title: "Second"),
            MatchableWindow(frame: frameA, title: "First")
        ]
        let cg = [
            MatchableWindow(frame: frameA, title: "First"),
            MatchableWindow(frame: frameA, title: "Second")
        ]
        let matches = WindowMatcher.match(ax: ax, cg: cg)
        XCTAssertEqual(matches, [
            WindowMatch(axIndex: 0, cgIndex: 1),
            WindowMatch(axIndex: 1, cgIndex: 0)
        ])
    }

    func testTitleMismatchLosesToMatchingTitleWithSlightlyWorseGeometry() {
        let ax = [
            MatchableWindow(frame: frameA, title: "Draft"),
            MatchableWindow(frame: frameA.offsetBy(dx: 4, dy: 0), title: "Final")
        ]
        let cg = [
            MatchableWindow(frame: frameA, title: "Final"),
            MatchableWindow(frame: frameA.offsetBy(dx: 3, dy: 0), title: "Draft")
        ]
        let matches = WindowMatcher.match(ax: ax, cg: cg)
        XCTAssertEqual(matches, [
            WindowMatch(axIndex: 0, cgIndex: 1),
            WindowMatch(axIndex: 1, cgIndex: 0)
        ])
    }

    func testMatchingIsOneToOne() {
        let ax = [MatchableWindow(frame: frameA), MatchableWindow(frame: frameA)]
        let cg = [MatchableWindow(frame: frameA)]
        let matches = WindowMatcher.match(ax: ax, cg: cg)
        XCTAssertEqual(matches.count, 1)
    }

    func testMissingTitlesDoNotPenalize() {
        let ax = [MatchableWindow(frame: frameA, title: nil), MatchableWindow(frame: frameB, title: "Note")]
        let cg = [MatchableWindow(frame: frameA, title: "Note"), MatchableWindow(frame: frameB, title: nil)]
        let matches = WindowMatcher.match(ax: ax, cg: cg)
        XCTAssertEqual(matches, [
            WindowMatch(axIndex: 0, cgIndex: 0),
            WindowMatch(axIndex: 1, cgIndex: 1)
        ])
    }

    func testGreedySmallestErrorAssignment() {
        // Pair costs: AX0-CG0 = 10, AX0-CG1 = 4, AX1-CG0 = 2, AX1-CG1 = 8.
        // Greedy takes AX1-CG0 first, then AX0-CG1.
        let ax0 = CGRect(x: 0, y: 0, width: 100, height: 100)
        let ax1 = CGRect(x: 12, y: 0, width: 100, height: 100)
        let cg0 = CGRect(x: 10, y: 0, width: 100, height: 100)
        let cg1 = CGRect(x: 4, y: 0, width: 100, height: 100)
        let matches = WindowMatcher.match(
            ax: [MatchableWindow(frame: ax0), MatchableWindow(frame: ax1)],
            cg: [MatchableWindow(frame: cg0), MatchableWindow(frame: cg1)]
        )
        XCTAssertEqual(matches, [
            WindowMatch(axIndex: 0, cgIndex: 1),
            WindowMatch(axIndex: 1, cgIndex: 0)
        ])
    }

    func testOutOfRangePriorIsIgnored() {
        let matches = WindowMatcher.match(
            ax: [MatchableWindow(frame: frameA)],
            cg: [MatchableWindow(frame: frameA)],
            prior: [0: 5]
        )
        XCTAssertEqual(matches, [WindowMatch(axIndex: 0, cgIndex: 0)])
    }

    func testDifferentSizedWindowsDoNotMatchEvenAtSameOrigin() {
        let other = CGRect(x: frameA.minX, y: frameA.minY, width: frameA.width + 100, height: frameA.height)
        let matches = WindowMatcher.match(ax: [MatchableWindow(frame: frameA)], cg: [MatchableWindow(frame: other)])
        XCTAssertTrue(matches.isEmpty)
    }
}
