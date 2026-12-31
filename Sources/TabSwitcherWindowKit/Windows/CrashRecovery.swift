import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import TabSwitcherCore

// MARK: - Serializable recovery snapshot

public struct RecoveryRect: Codable, Equatable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(_ rect: CGRect) {
        x = Double(rect.minX)
        y = Double(rect.minY)
        width = Double(rect.width)
        height = Double(rect.height)
    }

    public var cgRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }
}

public struct RecoveryWindow: Codable, Equatable, Sendable {
    public let pid: Int32
    public let cgWindowID: UInt32
    public let frame: RecoveryRect
    public let bundleIdentifier: String?
    public let title: String

    public init(
        pid: Int32,
        cgWindowID: UInt32,
        frame: RecoveryRect,
        bundleIdentifier: String?,
        title: String
    ) {
        self.pid = pid
        self.cgWindowID = cgWindowID
        self.frame = frame
        self.bundleIdentifier = bundleIdentifier
        self.title = title
    }
}

public struct RecoveryFocus: Codable, Equatable, Sendable {
    public let windowPID: Int32?
    public let windowCGID: UInt32?
    public let frontmostPID: Int32?
    public let frontmostBundleIdentifier: String?

    public init(
        windowPID: Int32?,
        windowCGID: UInt32?,
        frontmostPID: Int32?,
        frontmostBundleIdentifier: String?
    ) {
        self.windowPID = windowPID
        self.windowCGID = windowCGID
        self.frontmostPID = frontmostPID
        self.frontmostBundleIdentifier = frontmostBundleIdentifier
    }
}

public struct RecoverySnapshot: Codable, Equatable, Sendable {
    public let version: Int
    public let savedAt: Date
    public let windows: [RecoveryWindow]
    public let focus: RecoveryFocus

    public init(
        version: Int = 1,
        savedAt: Date = Date(),
        windows: [RecoveryWindow],
        focus: RecoveryFocus
    ) {
        self.version = version
        self.savedAt = savedAt
        self.windows = windows
        self.focus = focus
    }
}

// MARK: - Persistence

public enum RecoveryStore {
    public static func defaultFileURL() -> URL? {
        guard let base = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else { return nil }
        return base
            .appendingPathComponent("TabSwitcher", isDirectory: true)
            .appendingPathComponent("recovery.json")
    }

    public static func hasPendingRecovery() -> Bool {
        guard let url = defaultFileURL() else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    public static func load(from url: URL? = nil) -> RecoverySnapshot? {
        guard let url = url ?? defaultFileURL() else { return nil }
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(RecoverySnapshot.self, from: data)
        } catch {
            // A corrupt marker cannot guide a restore; remove it so it does
            // not trigger recovery notices forever.
            try? FileManager.default.removeItem(at: url)
            return nil
        }
    }

    @discardableResult
    public static func save(_ snapshot: RecoverySnapshot, to url: URL? = nil) -> Bool {
        guard let url = url ?? defaultFileURL() else { return false }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(snapshot)
            try data.write(to: url, options: [.atomic])
            return true
        } catch {
            return false
        }
    }

    public static func clear(at url: URL? = nil) {
        guard let url = url ?? defaultFileURL() else { return }
        try? FileManager.default.removeItem(at: url)
    }
}

// MARK: - Restore

public struct RecoveryRestoreSummary: Equatable, Sendable {
    public let restored: Int
    public let skipped: Int
    public let failed: Int
    public let focusRestored: Bool

    public init(restored: Int, skipped: Int, failed: Int, focusRestored: Bool) {
        self.restored = restored
        self.skipped = skipped
        self.failed = failed
        self.focusRestored = focusRestored
    }
}

public enum RecoveryRestorer {
    private struct AXCandidate {
        let element: AXUIElement
        let title: String
        let frame: CGRect
    }

    private struct CGCandidate {
        let id: WindowID
        let title: String
        let frame: CGRect
    }

    /// Restores saved frames and the previously focused app/window using fresh
    /// Accessibility handles matched by CGWindowID/geometry/title. Windows that
    /// closed or are minimized are skipped.
    public static func restore(_ snapshot: RecoverySnapshot) -> RecoveryRestoreSummary {
        guard AXIsProcessTrusted() else {
            return RecoveryRestoreSummary(
                restored: 0,
                skipped: 0,
                failed: snapshot.windows.count,
                focusRestored: false
            )
        }

        var restored = 0
        var skipped = 0
        var failed = 0
        var elementByID: [WindowID: AXUIElement] = [:]

        let savedByPID = Dictionary(grouping: snapshot.windows, by: \.pid)
        for (pid, savedWindows) in savedByPID {
            guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else {
                skipped += savedWindows.count
                continue
            }

            let axCandidates = accessibilityCandidates(pid: pid)
            let savedIDs = Set(savedWindows.map {
                WindowID(pid: pid, cgWindowID: CGWindowID($0.cgWindowID))
            })
            let cgCandidates = coreGraphicsCandidates(pid: pid, allowed: savedIDs)

            let matches = WindowMatcher.match(
                ax: axCandidates.map { MatchableWindow(frame: $0.frame, title: $0.title) },
                cg: cgCandidates.map { MatchableWindow(frame: $0.frame, title: $0.title) },
                prior: [:],
                tolerance: 32
            )
            for match in matches where axCandidates.indices.contains(match.axIndex)
                && cgCandidates.indices.contains(match.cgIndex) {
                elementByID[cgCandidates[match.cgIndex].id] = axCandidates[match.axIndex].element
            }

            // Fallback for windows whose CG metadata was unavailable (for
            // example another Space): unique title match, then single-window app.
            for saved in savedWindows {
                let id = WindowID(pid: pid, cgWindowID: CGWindowID(saved.cgWindowID))
                if elementByID[id] != nil { continue }
                let titleMatches = axCandidates.filter {
                    !saved.title.isEmpty && $0.title == saved.title
                }
                if titleMatches.count == 1 {
                    elementByID[id] = titleMatches[0].element
                } else if axCandidates.count == 1 && savedWindows.count == 1 {
                    elementByID[id] = axCandidates[0].element
                }
            }
        }

        for saved in snapshot.windows {
            let id = WindowID(pid: saved.pid, cgWindowID: CGWindowID(saved.cgWindowID))
            guard let element = elementByID[id] else {
                skipped += 1
                continue
            }
            guard AXBridge.string(element, kAXRoleAttribute as CFString) == (kAXWindowRole as String) else {
                skipped += 1
                continue
            }
            if AXBridge.bool(element, kAXMinimizedAttribute as CFString) == true {
                skipped += 1
                continue
            }

            let requested = saved.frame.cgRect
            let outcome = AXBridge.applyFrame(element, requested, order: .sizeFirst)
            let actual = outcome.actualFrame ?? requested
            LayoutTrace.log(
                operation: "crash-recovery",
                window: DriverWindow(
                    id: id,
                    pid: saved.pid,
                    axElement: element,
                    knownFrame: requested,
                    bundleIdentifier: saved.bundleIdentifier,
                    title: saved.title
                ),
                requested: requested,
                actual: actual
            )
            if outcome.error == .success {
                restored += 1
            } else {
                failed += 1
            }
        }

        let focusRestored = restoreFocus(snapshot.focus, elements: elementByID)
        return RecoveryRestoreSummary(
            restored: restored,
            skipped: skipped,
            failed: failed,
            focusRestored: focusRestored
        )
    }

    private static func accessibilityCandidates(pid: pid_t) -> [AXCandidate] {
        let app = AXBridge.application(pid)
        guard let windows = AXBridge.children(app, kAXWindowsAttribute as CFString) else {
            return []
        }
        return windows.compactMap { element in
            guard AXBridge.string(element, kAXRoleAttribute as CFString) == (kAXWindowRole as String),
                  let frame = AXBridge.frame(element) else { return nil }
            let title = AXBridge.string(element, kAXTitleAttribute as CFString) ?? ""
            return AXCandidate(element: element, title: title, frame: frame)
        }
    }

    private static func coreGraphicsCandidates(
        pid: pid_t,
        allowed: Set<WindowID>
    ) -> [CGCandidate] {
        guard let rawList = CGWindowListCopyWindowInfo(
            [.optionAll, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else { return [] }
        var result: [CGCandidate] = []
        for entry in rawList {
            guard let ownerPID = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  ownerPID == pid,
                  let layer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue,
                  layer == 0,
                  let number = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value else {
                continue
            }
            let id = WindowID(pid: pid, cgWindowID: CGWindowID(number))
            guard allowed.contains(id) else { continue }
            guard let bounds = entry[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds) else { continue }
            let title = entry[kCGWindowName as String] as? String ?? ""
            result.append(CGCandidate(id: id, title: title, frame: frame))
        }
        return result
    }

    private static func restoreFocus(
        _ focus: RecoveryFocus,
        elements: [WindowID: AXUIElement]
    ) -> Bool {
        if let pid = focus.windowPID,
           let cgID = focus.windowCGID,
           let element = elements[WindowID(pid: pid, cgWindowID: CGWindowID(cgID))],
           AXBridge.bool(element, kAXMinimizedAttribute as CFString) != true,
           AXBridge.focusWindow(element, pid: pid) {
            return true
        }
        if let pid = focus.frontmostPID,
           let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated {
            app.activate(options: [.activateAllWindows])
            return true
        }
        if let bundleID = focus.frontmostBundleIdentifier,
           let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
            app.activate(options: [.activateAllWindows])
            return true
        }
        return false
    }
}

// MARK: - Watchdog helper

/// Parent-side handle for the hidden watchdog process that restores windows if
/// the app dies unexpectedly (crash, Force Quit, SIGKILL).
public final class CrashRecoveryWatchdog {
    private var process: Process?
    private var writeHandle: FileHandle?

    public init() {}

    deinit {
        // If the owner is released without disarming, disarm so releasing the
        // pipe write end does not look like a parent crash to the watchdog.
        disarm()
    }

    public func arm(recoveryURL: URL) {
        guard process == nil else { return }
        guard let executable = Bundle.main.executableURL else { return }
        let pipe = Pipe()
        // Ensure the child does not inherit the write end, otherwise it would
        // never observe EOF when the parent dies.
        let writeFD = pipe.fileHandleForWriting.fileDescriptor
        _ = fcntl(writeFD, F_SETFD, FD_CLOEXEC)

        let process = Process()
        process.executableURL = executable
        process.arguments = [
            "--crash-watchdog",
            String(getpid()),
            recoveryURL.path
        ]
        process.standardInput = pipe
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            // Close both ends so no descriptors leak when launching fails.
            try? pipe.fileHandleForWriting.close()
            try? pipe.fileHandleForReading.close()
            return
        }
        try? pipe.fileHandleForReading.close()
        self.process = process
        writeHandle = pipe.fileHandleForWriting
    }

    /// Tells the watchdog the parent exited intentionally; it exits without
    /// restoring anything.
    public func disarm() {
        guard let process else {
            writeHandle = nil
            return
        }
        if let handle = writeHandle {
            try? handle.write(contentsOf: Data([1]))
            try? handle.close()
        }
        writeHandle = nil
        self.process = nil
        // The watchdog exits promptly after observing the byte or EOF; wait
        // briefly so it does not linger as a zombie.
        if process.isRunning {
            let deadline = Date().addingTimeInterval(0.2)
            while process.isRunning && Date() < deadline {
                usleep(2_000)
            }
        }
    }
}

public enum WatchdogRunner {
    /// Returns true when the process was launched as a recovery watchdog and
    /// should exit immediately after this call.
    public static func runIfNeeded() -> Bool {
        let arguments = CommandLine.arguments
        guard let flagIndex = arguments.firstIndex(of: "--crash-watchdog"),
              arguments.indices.contains(flagIndex + 2) else {
            return false
        }
        let recoveryPath = arguments[flagIndex + 2]

        // Blocks until the parent disarms (writes a byte) or dies (EOF).
        let signal = FileHandle.standardInput.readDataToEndOfFile()
        if !signal.isEmpty {
            return true
        }

        let url = URL(fileURLWithPath: recoveryPath)
        guard let snapshot = RecoveryStore.load(from: url) else {
            return true
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let result = RecoveryRestorer.restore(snapshot)
        if result.failed == 0 {
            RecoveryStore.clear(at: url)
        }
        // Let AppKit finish activation/focus requests before exiting.
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        return true
    }
}
