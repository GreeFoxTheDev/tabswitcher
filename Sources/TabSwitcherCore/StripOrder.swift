import Foundation

/// Pure ordering and active-selection rules for the carousel.
public struct StripOrder: Equatable, Sendable {
    public private(set) var ids: [WindowID]
    public private(set) var activeIndex: Int?

    public init(ids: [WindowID] = [], activeID: WindowID? = nil) {
        self.ids = ids
        if ids.isEmpty {
            self.activeIndex = nil
        } else if let activeID, let index = ids.firstIndex(of: activeID) {
            self.activeIndex = index
        } else {
            self.activeIndex = 0
        }
    }

    public var count: Int { ids.count }

    public var activeID: WindowID? {
        guard let activeIndex, ids.indices.contains(activeIndex) else { return nil }
        return ids[activeIndex]
    }

    /// H: focus the window to the left, wrapping at the first window.
    public mutating func focusLeft() {
        guard let activeIndex, !ids.isEmpty else { return }
        self.activeIndex = (activeIndex - 1 + ids.count) % ids.count
    }

    /// L: focus the window to the right, wrapping at the last window.
    public mutating func focusRight() {
        guard let activeIndex, !ids.isEmpty else { return }
        self.activeIndex = (activeIndex + 1) % ids.count
    }

    /// Shift+H: swap with the left neighbor. Stops at the left end.
    @discardableResult
    public mutating func moveActiveLeft() -> Bool {
        guard let activeIndex, activeIndex > 0 else { return false }
        ids.swapAt(activeIndex, activeIndex - 1)
        self.activeIndex = activeIndex - 1
        return true
    }

    /// Shift+L: swap with the right neighbor. Stops at the right end.
    @discardableResult
    public mutating func moveActiveRight() -> Bool {
        guard let activeIndex, activeIndex < ids.count - 1 else { return false }
        ids.swapAt(activeIndex, activeIndex + 1)
        self.activeIndex = activeIndex + 1
        return true
    }

    /// Selects an existing window. Returns true when the selection changed.
    @discardableResult
    public mutating func select(_ id: WindowID) -> Bool {
        guard let index = ids.firstIndex(of: id), index != activeIndex else { return false }
        activeIndex = index
        return true
    }

    /// Inserts a newly opened window immediately to the right of `anchor`.
    /// If `selectNew` is false, the previously active window stays selected
    /// even when the insertion shifts its numeric index.
    public mutating func insert(_ id: WindowID, rightOf anchor: WindowID?, selectNew: Bool) {
        guard !ids.contains(id) else { return }
        let previousActiveID = activeID

        let insertionIndex: Int
        if let anchor, let anchorIndex = ids.firstIndex(of: anchor) {
            insertionIndex = anchorIndex + 1
        } else if let activeIndex {
            insertionIndex = activeIndex + 1
        } else {
            insertionIndex = ids.endIndex
        }

        ids.insert(id, at: insertionIndex)

        if selectNew {
            activeIndex = insertionIndex
        } else if let previousActiveID, let preserved = ids.firstIndex(of: previousActiveID) {
            activeIndex = preserved
        } else {
            activeIndex = min(insertionIndex, ids.count - 1)
        }
    }

    /// Swaps the positions of two existing windows while preserving the
    /// active window identity. Used to move past hidden/dormant neighbors.
    @discardableResult
    public mutating func swap(_ first: WindowID, _ second: WindowID) -> Bool {
        guard let firstIndex = ids.firstIndex(of: first),
              let secondIndex = ids.firstIndex(of: second),
              firstIndex != secondIndex else { return false }
        let previousActiveID = activeID
        ids.swapAt(firstIndex, secondIndex)
        if let previousActiveID, let newActiveIndex = ids.firstIndex(of: previousActiveID) {
            activeIndex = newActiveIndex
        }
        return true
    }

    /// Removes a window. If it was active, the right neighbor becomes active,
    /// or the left neighbor when there is no right neighbor.
    /// - Returns: true when the removed window was the active one.
    @discardableResult
    public mutating func remove(_ id: WindowID) -> Bool {
        guard let index = ids.firstIndex(of: id) else { return false }
        let wasActive = index == activeIndex
        ids.remove(at: index)

        guard !ids.isEmpty else {
            activeIndex = nil
            return wasActive
        }

        if let current = activeIndex {
            if wasActive {
                activeIndex = min(index, ids.count - 1)
            } else if index < current {
                activeIndex = current - 1
            }
        }
        return wasActive
    }
}
