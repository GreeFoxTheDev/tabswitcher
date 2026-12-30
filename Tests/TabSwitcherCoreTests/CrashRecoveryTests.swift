import CoreGraphics
import Foundation
import XCTest
@testable import TabSwitcherCore
@testable import TabSwitcherWindowKit

final class CrashRecoveryTests: XCTestCase {
    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("TabSwitcherRecoveryTests-\(UUID().uuidString)")
            .appendingPathComponent("recovery.json")
    }

    func testRecoverySnapshotRoundTripsThroughStore() throws {
        let url = tempURL()
        defer { RecoveryStore.clear(at: url) }
        let snapshot = RecoverySnapshot(
            savedAt: Date(timeIntervalSince1970: 1_700_000_000),
            windows: [
                RecoveryWindow(
                    pid: 123,
                    cgWindowID: 456,
                    frame: RecoveryRect(CGRect(x: 10.5, y: 22.25, width: 800, height: 600)),
                    bundleIdentifier: "com.example.App",
                    title: "Document"
                )
            ],
            focus: RecoveryFocus(
                windowPID: 123,
                windowCGID: 456,
                frontmostPID: 123,
                frontmostBundleIdentifier: "com.example.App"
            )
        )
        XCTAssertTrue(RecoveryStore.save(snapshot, to: url))
        let loaded = RecoveryStore.load(from: url)
        XCTAssertEqual(loaded, snapshot)
        XCTAssertEqual(loaded?.windows.first?.frame.cgRect, CGRect(x: 10.5, y: 22.25, width: 800, height: 600))
    }

    func testCorruptRecoveryMarkerIsRemoved() throws {
        let url = tempURL()
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("not json".utf8).write(to: url)
        XCTAssertNil(RecoveryStore.load(from: url))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testRecoveryWindowKeepsMultipleWindowsPerApp() {
        let windows = [
            RecoveryWindow(
                pid: 42,
                cgWindowID: 1,
                frame: RecoveryRect(CGRect(x: 0, y: 0, width: 400, height: 300)),
                bundleIdentifier: "com.example.App",
                title: "One"
            ),
            RecoveryWindow(
                pid: 42,
                cgWindowID: 2,
                frame: RecoveryRect(CGRect(x: 500, y: 0, width: 400, height: 300)),
                bundleIdentifier: "com.example.App",
                title: "Two"
            )
        ]
        XCTAssertEqual(Set(windows.map(\.cgWindowID)), [1, 2])
    }
}
