import AppKit
import Foundation
import TabSwitcherWindowKit

// Hidden crash-recovery watchdog mode: if the parent dies unexpectedly, this
// process restores the saved window frames and exits. Normal GUI launches fall
// through to NSApplication below.
if WatchdogRunner.runIfNeeded() {
    exit(0)
}

let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate
application.setActivationPolicy(.accessory)
application.run()
