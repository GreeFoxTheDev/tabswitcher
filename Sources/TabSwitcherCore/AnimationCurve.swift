import Foundation

/// Easing functions used to shape window slide animations.
public enum AnimationEasing: String, Sendable {
    case linear
    case easeOutCubic
    case easeInOutCubic
}

/// A duration plus easing curve for a window movement transition.
///
/// The window driver evaluates progress from wall-clock time rather than frame
/// count, so animations finish on time even if an Accessibility call takes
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
    /// Quick, responsive slide when focusing another window with H / L.
    /// An in-out curve keeps the peak speed moderate; a hard ease-out start
    /// makes small Accessibility latency differences between apps visible as
    /// temporary gaps, because the windows move fastest at the very beginning.
    public static let focus = AnimationCurve(duration: 0.24, easing: .easeInOutCubic)
    /// Slightly longer, symmetric slide when swapping window order with Shift+H / L.
    public static let reorder = AnimationCurve(duration: 0.32, easing: .easeInOutCubic)
    /// Slide used when windows are inserted into or removed from the strip.
    public static let update = AnimationCurve(duration: 0.26, easing: .easeInOutCubic)
    /// One-off settle when entering management mode from the previous layout.
    public static let entry = AnimationCurve(duration: 0.34, easing: .easeInOutCubic)
    /// Quick, synchronized size and neighbour shift for keyboard and mouse
    /// resizing.
    public static let resize = AnimationCurve(duration: 0.20, easing: .easeInOutCubic)

    public var isAnimated: Bool { duration > 0 }

    /// Returns a copy whose duration is divided by `speed` (2x speed = half
    /// the duration). Non-positive speeds leave the curve unchanged.
    public func scaled(speed: Double) -> AnimationCurve {
        guard speed > 0, duration > 0 else { return self }
        return AnimationCurve(duration: duration / speed, easing: easing)
    }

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

/// Closed-form critically damped spring used by the compositor overlay. It has
/// zero initial velocity, zero overshoot and settles to within ~0.3% at the end
/// of the transition duration.
public enum AnimationSpring {
    public static func criticallyDampedProgress(
        elapsed: TimeInterval,
        duration: TimeInterval
    ) -> Double {
        guard duration > 0 else { return 1 }
        let t = min(max(elapsed / duration, 0), 1)
        // At t == duration, omega * t = 8 gives 1 - 9e^-8 ~= 0.997.
        let x = 8.0 * t
        return 1 - (1 + x) * exp(-x)
    }
}
