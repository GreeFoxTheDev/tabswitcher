import XCTest
@testable import TabSwitcherCore

final class StripOrderTests: XCTestCase {
    private func id(_ n: Int, pid: Int32 = 1) -> WindowID {
        WindowID(pid: pid, cgWindowID: CGWindowID(n))
    }

    func testFocusWrapsInBothDirections() {
        var order = StripOrder(ids: [id(1), id(2), id(3)], activeID: id(1))
        order.focusLeft()
        XCTAssertEqual(order.activeID, id(3))
        order.focusRight()
        XCTAssertEqual(order.activeID, id(1))
        order.focusRight()
        XCTAssertEqual(order.activeID, id(2))
        order.focusLeft()
        XCTAssertEqual(order.activeID, id(1))
    }

    func testReorderStopsAtEnds() {
        var order = StripOrder(ids: [id(1), id(2), id(3)], activeID: id(1))
        XCTAssertFalse(order.moveActiveLeft())
        XCTAssertEqual(order.ids, [id(1), id(2), id(3)])

        XCTAssertTrue(order.moveActiveRight())
        XCTAssertEqual(order.ids, [id(2), id(1), id(3)])
        XCTAssertEqual(order.activeID, id(1))
        XCTAssertEqual(order.activeIndex, 1)

        XCTAssertTrue(order.moveActiveRight())
        XCTAssertEqual(order.ids, [id(2), id(3), id(1)])
        XCTAssertFalse(order.moveActiveRight())
        XCTAssertEqual(order.ids, [id(2), id(3), id(1)])
        XCTAssertEqual(order.activeID, id(1))
    }

    func testSwapPreservesActiveIdentityAcrossDormantSlot() {
        var order = StripOrder(ids: [id(1), id(2), id(3)], activeID: id(3))
        XCTAssertTrue(order.swap(id(3), id(2)))
        XCTAssertEqual(order.ids, [id(1), id(3), id(2)])
        XCTAssertEqual(order.activeID, id(3))
        XCTAssertEqual(order.activeIndex, 1)
        XCTAssertFalse(order.swap(id(3), id(99)))
    }

    func testRemovingInactiveWindowClosesGapWithoutChangingSelection() {
        var order = StripOrder(ids: [id(1), id(2), id(3), id(4)], activeID: id(3))
        XCTAssertFalse(order.remove(id(2)))
        XCTAssertEqual(order.ids, [id(1), id(3), id(4)])
        XCTAssertEqual(order.activeID, id(3))
        XCTAssertEqual(order.activeIndex, 1)
    }

    func testRemovingActiveSelectsRightNeighbor() {
        var order = StripOrder(ids: [id(1), id(2), id(3), id(4)], activeID: id(2))
        XCTAssertTrue(order.remove(id(2)))
        XCTAssertEqual(order.ids, [id(1), id(3), id(4)])
        XCTAssertEqual(order.activeID, id(3))
    }

    func testRemovingLastActiveSelectsLeftNeighbor() {
        var order = StripOrder(ids: [id(1), id(2), id(3)], activeID: id(3))
        XCTAssertTrue(order.remove(id(3)))
        XCTAssertEqual(order.ids, [id(1), id(2)])
        XCTAssertEqual(order.activeID, id(2))
    }

    func testRemovingOnlyWindowLeavesEmptySelection() {
        var order = StripOrder(ids: [id(1)], activeID: id(1))
        XCTAssertTrue(order.remove(id(1)))
        XCTAssertTrue(order.ids.isEmpty)
        XCTAssertNil(order.activeID)
        XCTAssertNil(order.activeIndex)
    }

    func testInsertRightOfFocusedKeepsFocus() {
        var order = StripOrder(ids: [id(1), id(2), id(3)], activeID: id(2))
        order.insert(id(9), rightOf: id(2), selectNew: false)
        XCTAssertEqual(order.ids, [id(1), id(2), id(9), id(3)])
        XCTAssertEqual(order.activeID, id(2))
        XCTAssertEqual(order.activeIndex, 1)
    }

    func testInsertRightOfFocusedCanSelectNewWindow() {
        var order = StripOrder(ids: [id(1), id(2)], activeID: id(2))
        order.insert(id(9), rightOf: id(2), selectNew: true)
        XCTAssertEqual(order.ids, [id(1), id(2), id(9)])
        XCTAssertEqual(order.activeID, id(9))
        XCTAssertEqual(order.activeIndex, 2)
    }

    func testInsertBeforeActivePreservesActiveIdentity() {
        var order = StripOrder(ids: [id(1), id(2), id(3)], activeID: id(2))
        // Explicitly anchoring before the active window is not the normal path,
        // but the active identity must still be preserved.
        order.insert(id(9), rightOf: id(1), selectNew: false)
        XCTAssertEqual(order.ids, [id(1), id(9), id(2), id(3)])
        XCTAssertEqual(order.activeID, id(2))
        XCTAssertEqual(order.activeIndex, 2)
    }

    func testInsertIntoEmptyOrder() {
        var order = StripOrder()
        order.insert(id(7), rightOf: nil, selectNew: false)
        XCTAssertEqual(order.ids, [id(7)])
        XCTAssertEqual(order.activeID, id(7))
    }

    func testSelectExistingWindow() {
        var order = StripOrder(ids: [id(1), id(2)], activeID: id(1))
        XCTAssertTrue(order.select(id(2)))
        XCTAssertFalse(order.select(id(2)))
        XCTAssertFalse(order.select(id(99)))
        XCTAssertEqual(order.activeID, id(2))
    }
}
