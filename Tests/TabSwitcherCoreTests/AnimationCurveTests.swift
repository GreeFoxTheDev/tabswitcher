import XCTest
@testable import TabSwitcherCore

final class AnimationCurveTests: XCTestCase {
    func testCriticallyDampedSpringIsMonotonicAndSettles() {
        var previous = 0.0
        for step in 0...20 {
            let p = AnimationSpring.criticallyDampedProgress(
                elapsed: Double(step) / 20.0 * 0.24,
                duration: 0.24
            )
            XCTAssertGreaterThanOrEqual(p, previous)
            XCTAssertLessThanOrEqual(p, 1.0)
            XCTAssertGreaterThanOrEqual(p, 0.0)
            previous = p
        }
        XCTAssertGreaterThan(previous, 0.99)
        XCTAssertEqual(AnimationSpring.criticallyDampedProgress(elapsed: 1, duration: 0), 1)
    }

    func testInstantIsNeverAnimatedAndReportsComplete() {
        XCTAssertFalse(AnimationCurve.instant.isAnimated)
        XCTAssertEqual(AnimationCurve.instant.progress(at: 0), 1)
    }

    func testZeroDurationCurveIsInstantEvenWithEasing() {
        let curve = AnimationCurve(duration: 0, easing: .easeInOutCubic)
        XCTAssertFalse(curve.isAnimated)
        XCTAssertEqual(curve.progress(at: 0.5), 1)
    }

    func testNegativeDurationIsClampedToZero() {
        let curve = AnimationCurve(duration: -1)
        XCTAssertEqual(curve.duration, 0)
        XCTAssertFalse(curve.isAnimated)
    }

    func testEaseOutCubicHitsEndpointsAndFrontLoadsMotion() {
        let curve = AnimationCurve(duration: 0.2, easing: .easeOutCubic)
        XCTAssertEqual(curve.progress(at: 0), 0, accuracy: 1e-9)
        XCTAssertEqual(curve.progress(at: 0.2), 1, accuracy: 1e-9)
        // Halfway through time, an ease-out curve has covered most of the distance.
        XCTAssertGreaterThan(curve.progress(at: 0.1), 0.5)
        XCTAssertEqual(curve.progress(at: 0.1), 0.875, accuracy: 1e-9)
    }

    func testEaseInOutCubicIsSymmetric() {
        let curve = AnimationCurve(duration: 0.24, easing: .easeInOutCubic)
        let quarter = curve.progress(at: 0.06)
        let threeQuarters = curve.progress(at: 0.18)
        XCTAssertEqual(quarter, 0.0625, accuracy: 1e-9)
        XCTAssertEqual(quarter + threeQuarters, 1, accuracy: 1e-9)
        XCTAssertEqual(curve.progress(at: 0.12), 0.5, accuracy: 1e-9)
    }

    func testProgressClampsElapsedTimeAndIsMonotonic() {
        for curve in [
            AnimationCurve(duration: 0.18, easing: .linear),
            AnimationCurve(duration: 0.18, easing: .easeOutCubic),
            AnimationCurve(duration: 0.24, easing: .easeInOutCubic)
        ] {
            XCTAssertEqual(curve.progress(at: -1), 0)
            XCTAssertEqual(curve.progress(at: 10), 1)
            var previous = -1.0
            for step in 0...40 {
                let progress = curve.progress(at: curve.duration * Double(step) / 40)
                XCTAssertGreaterThanOrEqual(progress, previous)
                XCTAssertLessThanOrEqual(progress, 1)
                previous = progress
            }
        }
    }

    func testLinearProgress() {
        let curve = AnimationCurve(duration: 1, easing: .linear)
        XCTAssertEqual(curve.progress(at: 0), 0, accuracy: 1e-9)
        XCTAssertEqual(curve.progress(at: 0.25), 0.25, accuracy: 1e-9)
        XCTAssertEqual(curve.progress(at: 1), 1, accuracy: 1e-9)
    }

    func testScaledSpeedChangesDuration() {
        let curve = AnimationCurve(duration: 0.24, easing: .easeInOutCubic)
        XCTAssertEqual(curve.scaled(speed: 2).duration, 0.12, accuracy: 1e-9)
        XCTAssertEqual(curve.scaled(speed: 0.5).duration, 0.48, accuracy: 1e-9)
        XCTAssertEqual(curve.scaled(speed: 0).duration, 0.24, accuracy: 1e-9)
        XCTAssertFalse(AnimationCurve.instant.scaled(speed: 2).isAnimated)
    }

    func testPresetDurationsAreOrderedForPerceivedSpeed() {
        XCTAssertTrue(AnimationCurve.focus.isAnimated)
        XCTAssertTrue(AnimationCurve.reorder.isAnimated)
        XCTAssertTrue(AnimationCurve.update.isAnimated)
        XCTAssertTrue(AnimationCurve.entry.isAnimated)
        XCTAssertLessThan(AnimationCurve.focus.duration, AnimationCurve.reorder.duration)
    }
}
