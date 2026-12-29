import CoreGraphics
import Foundation

/// Stable identity of a window for the duration of one management session.
///
/// Core Graphics assigns a `CGWindowID` while a window exists. Combining it
/// with the owning process id avoids confusing a recycled id from another
/// process. Accessibility elements are intentionally not part of the identity:
/// they are operation handles, not public stable identifiers.
public struct WindowID: Hashable, CustomStringConvertible, Sendable {
    public let pid: pid_t
    public let cgWindowID: CGWindowID

    public init(pid: pid_t, cgWindowID: CGWindowID) {
        self.pid = pid
        self.cgWindowID = cgWindowID
    }

    public var description: String {
        "\(pid):\(cgWindowID)"
    }
}
