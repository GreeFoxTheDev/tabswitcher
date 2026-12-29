import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import TabSwitcherCore
import TabSwitcherWindowKit

// AXProbe is a diagnostics / verification tool for the same window-control
// layer used by TabSwitcher. It only operates on windows explicitly selected
// with --pids or --ids, so it is safe to run while other apps are open.
//
// An accessory NSApplication is required for NSRunningApplication.activate to
// take effect while this command line tool is still running. Plain command
// line processes have their activation requests deferred until they exit.
private let probeApplication = NSApplication.shared
probeApplication.setActivationPolicy(.accessory)

private func printUsage() {
    print(
        """
        Usage:
          AXProbe trust
          AXProbe scan [--pids 101,202] [--ids 101:55,202:77]
          AXProbe exercise --pids 101,202   (or --ids 101:55,202:77)

        The calling process needs Accessibility permission. `exercise` saves the
        selected windows' frames and focus, arranges them into the carousel,
        focuses several positions, reorders once, and restores the original
        frames and focus. Only explicitly selected test windows are touched.
        """
    )
}

private func fail(_ message: String) -> Never {
    fputs("FAIL: \(message)\n", stderr)
    exit(1)
}

private func parseArguments() -> (command: String, pids: Set<pid_t>, ids: Set<WindowID>) {
    let args = Array(CommandLine.arguments.dropFirst())
    guard let command = args.first else {
        printUsage()
        exit(2)
    }

    var pids = Set<pid_t>()
    var ids = Set<WindowID>()
    var index = 1
    while index < args.count {
        let flag = args[index]
        guard index + 1 < args.count else { fail("Missing value for \(flag)") }
        let value = args[index + 1]
        switch flag {
        case "--pids":
            for part in value.split(separator: ",") {
                guard let pid = pid_t(part) else { fail("Bad pid: \(part)") }
                pids.insert(pid)
            }
        case "--ids":
            for part in value.split(separator: ",") {
                let pieces = part.split(separator: ":")
                guard pieces.count == 2,
                      let pid = pid_t(pieces[0]),
                      let cgID = UInt32(pieces[1]) else {
                    fail("Bad window id (expected pid:cgid): \(part)")
                }
                ids.insert(WindowID(pid: pid, cgWindowID: cgID))
            }
        default:
            fail("Unknown option: \(flag)")
        }
        index += 2
    }
    return (command, pids, ids)
}

private func frameString(_ frame: CGRect) -> String {
    String(
        format: "x=%.1f y=%.1f w=%.1f h=%.1f",
        frame.minX, frame.minY, frame.width, frame.height
    )
}

private func framesApproximatelyEqual(_ a: CGRect, _ b: CGRect, tolerance: CGFloat = 2.5) -> Bool {
    abs(a.minX - b.minX) <= tolerance &&
        abs(a.minY - b.minY) <= tolerance &&
        abs(a.width - b.width) <= tolerance &&
        abs(a.height - b.height) <= tolerance
}

private func pointsApproximatelyEqual(_ a: CGPoint, _ b: CGPoint, tolerance: CGFloat = 2.5) -> Bool {
    abs(a.x - b.x) <= tolerance && abs(a.y - b.y) <= tolerance
}

// MARK: Main

let arguments = parseArguments()

guard AXIsProcessTrusted() else {
    fail("This process does not have Accessibility permission.")
}

if arguments.command == "trust" {
    print("trusted=true")
    exit(0)
}

guard arguments.command == "scan" || arguments.command == "exercise" else {
    printUsage()
    exit(2)
}

if arguments.command == "exercise" && arguments.pids.isEmpty && arguments.ids.isEmpty {
    fail("exercise requires --pids or --ids so that only explicitly selected test windows are touched.")
}

guard let display = DisplayProvider.primaryDisplay() else {
    fail("No primary display found.")
}

let scanner = WindowScanner()
let allowedPIDs = arguments.pids
let allowedIDs = arguments.ids

func isAllowed(_ info: WindowInfo) -> Bool {
    if allowedPIDs.isEmpty && allowedIDs.isEmpty { return true }
    return allowedPIDs.contains(info.pid) || allowedIDs.contains(info.id)
}

func scanSelected() -> (all: ScanResult, selected: [WindowInfo]) {
    let result = scanner.scan(primaryFullFrame: display.geometry.fullFrame)
    var selected = result.windows.filter(isAllowed)
    selected.sort {
        if abs($0.frame.minX - $1.frame.minX) > 0.5 { return $0.frame.minX < $1.frame.minX }
        if abs($0.frame.minY - $1.frame.minY) > 0.5 { return $0.frame.minY < $1.frame.minY }
        if $0.pid != $1.pid { return $0.pid < $1.pid }
        return $0.id.cgWindowID < $1.id.cgWindowID
    }
    return (result, selected)
}

if arguments.command == "scan" {
    let result = scanSelected()
    print("trusted=true display.usable=\(frameString(display.geometry.usableFrame)) display.full=\(frameString(display.geometry.fullFrame))")
    print("frontmost pid=\(result.all.focus.frontmostPID.map(String.init) ?? "nil") bundle=\(result.all.focus.frontmostBundleIdentifier ?? "nil") focusedWindow=\(result.all.focus.focusedWindowID?.description ?? "nil")")
    for info in result.selected {
        print("window \(info.id.description) | app=\(info.appName) | title=\(info.title) | frame=\(frameString(info.frame)) | focused=\(info.isFocused ? 1 : 0)")
    }
    if result.selected.isEmpty {
        print("(no matching eligible windows)")
    }
    exit(0)
}

// MARK: Exercise

let initialScan = scanSelected()
let selected = initialScan.selected
guard !selected.isEmpty else {
    fail("No matching eligible windows. Pass --pids or --ids for the test windows.")
}

let sessionID = UUID()
let driver = WindowDriver()
var currentFrames: [WindowID: CGRect] = Dictionary(
    uniqueKeysWithValues: selected.map { ($0.id, $0.frame) }
)
var currentElements: [WindowID: AXUIElement] = Dictionary(
    uniqueKeysWithValues: selected.map { ($0.id, $0.axElement) }
)
var currentPIDs: [WindowID: pid_t] = Dictionary(
    uniqueKeysWithValues: selected.map { ($0.id, $0.pid) }
)

// Keep the newest AX element/frame for each id after every scan.
func refreshCurrent() -> [WindowInfo] {
    let scan = scanSelected()
    for info in scan.selected {
        currentFrames[info.id] = info.frame
        currentElements[info.id] = info.axElement
        currentPIDs[info.id] = info.pid
    }
    return scan.selected
}

var failures: [String] = []
var revision: UInt64 = 0

// The driver runs on its own queue; the main thread must keep servicing the
// run loop so AppKit can process activation requests while work is in flight.
final class LayoutWait {
    var done = false
    var failures: [DriverFailure] = []
}
final class RestoreWait {
    var done = false
    var summary: RestoreSummary?
}
var currentLayoutWait: LayoutWait?
var currentRestoreWait: RestoreWait?

driver.onLayoutFinished = { _, layoutFailures, _, _ in
    guard let wait = currentLayoutWait else { return }
    wait.failures = layoutFailures
    wait.done = true
}
driver.onRestoreFinished = { summary in
    guard let wait = currentRestoreWait else { return }
    wait.summary = summary
    wait.done = true
}

func pumpRunLoop(seconds: TimeInterval) {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        RunLoop.current.run(until: min(deadline, Date().addingTimeInterval(0.02)))
    }
}

func waitUntil(_ condition: () -> Bool, timeout: TimeInterval) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }
    return condition()
}

func layout(
    order: [WindowID],
    activeIndex: Int,
    focus: Bool,
    label: String
) -> [WindowInfo] {
    revision += 1
    let placement = StripLayoutEngine.makeLayout(
        display: display.geometry,
        count: order.count,
        activeIndex: activeIndex
    )
    let driverWindows = order.map { id in
        DriverWindow(
            id: id,
            pid: currentPIDs[id]!,
            axElement: currentElements[id]!,
            knownFrame: currentFrames[id]!
        )
    }
    let activeID = order[activeIndex]
    let focusWindow: DriverWindow? = focus
        ? DriverWindow(
            id: activeID,
            pid: currentPIDs[activeID]!,
            axElement: currentElements[activeID]!,
            knownFrame: currentFrames[activeID]!
        )
        : nil

    let request = DriverRequest(
        revision: revision,
        sessionID: sessionID,
        geometry: display.geometry,
        placements: placement.placements,
        windows: driverWindows,
        focus: focusWindow,
        animation: .reorder,
        displayRefreshRate: Double(NSScreen.main?.maximumFramesPerSecond ?? 60)
    )

    let wait = LayoutWait()
    currentLayoutWait = wait
    driver.submitLayout(request)
    let finished = waitUntil({ wait.done }, timeout: 5)
    currentLayoutWait = nil
    if !finished {
        failures.append("\(label): timed out waiting for the window driver")
    }
    for failure in wait.failures {
        failures.append("\(label): \(failure.windowID?.description ?? "?") \(failure.message)")
    }

    // Let the window server / apps settle a beat before reading frames back.
    pumpRunLoop(seconds: 0.12)
    let scanned = refreshCurrent()
    let byID = Dictionary(uniqueKeysWithValues: scanned.map { ($0.id, $0) })

    print("-- \(label) (activeIndex=\(activeIndex) offset=\(String(format: "%.1f", placement.offset)))")
    for (index, id) in order.enumerated() {
        guard let info = byID[id] else {
            failures.append("\(label): window \(id) missing after layout")
            continue
        }
        let expected = StripLayoutEngine.targetFrame(
            for: placement.placements[index],
            actualSize: info.frame.size,
            display: display.geometry
        )
        let positionOK = pointsApproximatelyEqual(info.frame.origin, expected.origin)
        let marker = positionOK ? "ok" : "MISMATCH"
        print("   [\(index)] \(id) \(info.appName) “\(info.title)” \(frameString(info.frame)) expected(\(frameString(expected))) \(marker)")
        if !positionOK {
            failures.append("\(label): window \(id) at \(frameString(info.frame)), expected \(frameString(expected))")
        }
    }

    let focusScan = scanSelected().all.focus
    let focusedID = focusScan.focusedWindowID
    if focus {
        if focusedID == activeID {
            print("   focus: \(activeID) ok")
        } else {
            print("   focus: expected \(activeID), got \(focusedID?.description ?? "nil") (frontmost pid=\(focusScan.frontmostPID.map(String.init) ?? "nil") bundle=\(focusScan.frontmostBundleIdentifier ?? "nil")) MISMATCH")
            failures.append("\(label): focused window \(focusedID?.description ?? "nil"), expected \(activeID)")
        }
    }
    return scanned
}

let originalOrder = selected.map(\.id)
let originalFocus = initialScan.all.focus

print("Selected \(originalOrder.count) window(s):")
for info in selected {
    print("   \(info.id) \(info.appName) “\(info.title)” \(frameString(info.frame))")
}
let dimension = String(
    format: "usable=(%.1f, %.1f, %.1f, %.1f) slot=%.1f×%.1f",
    display.geometry.usableFrame.minX,
    display.geometry.usableFrame.minY,
    display.geometry.usableFrame.width,
    display.geometry.usableFrame.height,
    display.geometry.usableFrame.width / 2,
    display.geometry.usableFrame.height
)
print("Display: \(dimension)")

// 1. Several active positions: first, one step right, last.
var positions: [Int] = [0]
if originalOrder.count > 1 {
    positions.append(1)
    if originalOrder.count > 2 { positions.append(originalOrder.count - 1) }
}
for position in positions {
    _ = layout(order: originalOrder, activeIndex: position, focus: true, label: "focus index \(position)")
}

// 2. Reorder: at index 0, move the focused window one place right.
if originalOrder.count >= 2 {
    var reordered = originalOrder
    reordered.swapAt(0, 1)
    _ = layout(order: reordered, activeIndex: 1, focus: true, label: "reorder 0→1")
}

// 3. Restore initial frames and focus.
revision += 1
let savedWindows = selected.map {
    SavedWindowState(id: $0.id, pid: $0.pid, axElement: $0.axElement, frame: $0.frame)
}
let restoreFocus = RestoreFocus(
    windowID: originalFocus.focusedWindowID,
    focusedAX: originalFocus.focusedAX,
    frontmostPID: originalFocus.frontmostPID,
    frontmostBundleIdentifier: originalFocus.frontmostBundleIdentifier
)
let restoreWait = RestoreWait()
currentRestoreWait = restoreWait
driver.submitRestore(RestoreRequest(revision: revision, savedWindows: savedWindows, focus: restoreFocus))
let restoreFinished = waitUntil({ restoreWait.done }, timeout: 5)
currentRestoreWait = nil
if !restoreFinished {
    failures.append("restore: timed out waiting for the window driver")
}
let summary = restoreWait.summary ?? RestoreSummary(
    revision: revision,
    restored: 0,
    skipped: 0,
    failed: 0,
    focusRestored: false,
    failures: []
)
pumpRunLoop(seconds: 0.18)
let restored = refreshCurrent()
let restoredByID = Dictionary(uniqueKeysWithValues: restored.map { ($0.id, $0) })

print("-- restore")
for saved in savedWindows {
    guard let info = restoredByID[saved.id] else {
        failures.append("restore: window \(saved.id) missing")
        continue
    }
    let ok = framesApproximatelyEqual(info.frame, saved.frame)
    print("   \(saved.id) \(frameString(info.frame)) expected(\(frameString(saved.frame))) \(ok ? "ok" : "MISMATCH")")
    if !ok {
        failures.append("restore: window \(saved.id) at \(frameString(info.frame)), expected \(frameString(saved.frame))")
    }
}
for failure in summary.failures {
    failures.append("restore driver: \(failure.windowID?.description ?? "?") \(failure.message)")
}
let afterRestore = scanSelected().all
let focusRestored: Bool
if let originalFocusedID = originalFocus.focusedWindowID {
    focusRestored = afterRestore.focus.focusedWindowID == originalFocusedID
} else if let originalPID = originalFocus.frontmostPID {
    focusRestored = afterRestore.focus.frontmostPID == originalPID
} else {
    focusRestored = summary.focusRestored
}
print("   focus: \(focusRestored ? "ok" : "MISMATCH") (summary.focusRestored=\(summary.focusRestored))")
if !focusRestored {
    failures.append("restore: focus was not restored")
}

if failures.isEmpty {
    print("PASS: all probe checks succeeded for \(originalOrder.count) window(s).")
    exit(0)
} else {
    print("FAILURES (\(failures.count)):")
    for failure in failures { print("   - \(failure)") }
    exit(1)
}
