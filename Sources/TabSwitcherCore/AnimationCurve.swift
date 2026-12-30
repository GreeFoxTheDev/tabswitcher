import Foundation

/// Easing functions used to shape window resize animations.
public enum AnimationEasing: String, Sendable {
    case linear
    case easeOutCubic
    case easeInOutCubic
}

/// A duration plus easing curve for a window resize transition.
///
/// The window driver evaluates progress from wall-clock time rather than frame
/// count, so an animation finishes on time even if an Accessibility call takes
/// longer than one display frame.
public struct AnimationCurve: Equatable, Sendable {
    public let duration: TimeInterval
    public let easing: AnimationEasing

    public init(duration: TimeInterval, easing: AnimationEasing = .easeOutCubic) {
        self.duration = max(0, duration)
        self.easing = easing
    }

    /// Move immediately with no intermediate frames.
    public static let instant = AnimationCurve(duration: 0, easing: .linear)
    /// Quick, synchronized size and neighbour shift for keyboard and mouse
    /// resizing.
    public static let resize = AnimationCurve(duration: 0.20, easing: .easeInOutCubic)

    public var isAnimated: Bool { duration > 0 }

    /// Eased progress in `0...1` for the given elapsed time since the animation
    /// started. Instant curves always report 1.
    public func progress(at elapsed: TimeInterval) -> Double {
        guard duration > 0 else { return 1 }
        let t = min(max(elapsed / duration, 0), 1)
        switch easing {
        case .linear:
            return t
        case .easeOutCubic:
            let inverse = 1 - t
            return 1 - inverse * inverse * inverse
        case .easeInOutCubic:
            if t < 0.5 {
                return 4 * t * t * t
            }
            let shifted = -2 * t + 2
            return 1 - (shifted * shifted * shifted) / 2
        }
    }
}
