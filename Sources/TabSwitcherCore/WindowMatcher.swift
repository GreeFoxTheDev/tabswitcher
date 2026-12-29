import CoreGraphics
import Foundation

/// Minimal, testable view of a window used for AX-to-CG matching.
public struct MatchableWindow: Equatable, Sendable {
    public let frame: CGRect
    public let title: String?

    public init(frame: CGRect, title: String? = nil) {
        self.frame = frame
        self.title = title
    }
}

/// One-to-one mapping from an AX candidate index to a CG candidate index.
public struct WindowMatch: Equatable, Sendable {
    public let axIndex: Int
    public let cgIndex: Int

    public init(axIndex: Int, cgIndex: Int) {
        self.axIndex = axIndex
        self.cgIndex = cgIndex
    }
}

/// Matches Accessibility windows to Core Graphics windows of the same process.
///
/// Accessibility has no public API that returns a `CGWindowID`. Geometry is
/// therefore the primary signal. Existing pairs are kept first, then remaining
/// candidates are paired greedily by smallest geometry error, preferring title
/// agreement when both titles are present.
public enum WindowMatcher {
    public static func match(
        ax: [MatchableWindow],
        cg: [MatchableWindow],
        prior: [Int: Int] = [:],
        tolerance: CGFloat = 24
    ) -> [WindowMatch] {
        var matches: [WindowMatch] = []
        var usedAX = Set<Int>()
        var usedCG = Set<Int>()

        // 1. Keep already-bound pairs. They are the strongest identity signal
        //    while windows are in motion and a CG frame may briefly lag.
        for axIndex in prior.keys.sorted() {
            guard let cgIndex = prior[axIndex],
                  ax.indices.contains(axIndex),
                  cg.indices.contains(cgIndex),
                  !usedAX.contains(axIndex),
                  !usedCG.contains(cgIndex) else { continue }
            matches.append(WindowMatch(axIndex: axIndex, cgIndex: cgIndex))
            usedAX.insert(axIndex)
            usedCG.insert(cgIndex)
        }

        struct Candidate {
            let axIndex: Int
            let cgIndex: Int
            let titleMismatch: Bool
            let cost: CGFloat
        }

        var candidates: [Candidate] = []
        for axIndex in ax.indices where !usedAX.contains(axIndex) {
            for cgIndex in cg.indices where !usedCG.contains(cgIndex) {
                let cost = geometryCost(ax[axIndex].frame, cg[cgIndex].frame)
                guard cost <= tolerance else { continue }

                let axTitle = normalizedTitle(ax[axIndex].title)
                let cgTitle = normalizedTitle(cg[cgIndex].title)
                let mismatch: Bool
                if let axTitle, let cgTitle {
                    mismatch = axTitle != cgTitle
                } else {
                    mismatch = false
                }

                candidates.append(
                    Candidate(
                        axIndex: axIndex,
                        cgIndex: cgIndex,
                        titleMismatch: mismatch,
                        cost: cost
                    )
                )
            }
        }

        candidates.sort {
            if $0.titleMismatch != $1.titleMismatch { return !$0.titleMismatch && $1.titleMismatch }
            if $0.cost != $1.cost { return $0.cost < $1.cost }
            if $0.cgIndex != $1.cgIndex { return $0.cgIndex < $1.cgIndex }
            return $0.axIndex < $1.axIndex
        }

        for candidate in candidates {
            guard !usedAX.contains(candidate.axIndex), !usedCG.contains(candidate.cgIndex) else {
                continue
            }
            matches.append(
                WindowMatch(axIndex: candidate.axIndex, cgIndex: candidate.cgIndex)
            )
            usedAX.insert(candidate.axIndex)
            usedCG.insert(candidate.cgIndex)
        }

        return matches.sorted { $0.axIndex < $1.axIndex }
    }

    /// Largest per-edge difference between two window frames.
    static func geometryCost(_ a: CGRect, _ b: CGRect) -> CGFloat {
        max(
            abs(a.minX - b.minX),
            abs(a.minY - b.minY),
            abs(a.width - b.width),
            abs(a.height - b.height)
        )
    }

    private static func normalizedTitle(_ title: String?) -> String? {
        guard let title = title?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty else { return nil }
        return title
    }
}
