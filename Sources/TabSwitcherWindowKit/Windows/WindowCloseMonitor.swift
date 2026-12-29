import AppKit
import ApplicationServices
import Foundation
import TabSwitcherCore

/// Watches managed windows for `AXUIElementDestroyed` notifications so Cmd+W
/// closes are reflected immediately without waiting for the periodic scan.
public final class WindowCloseMonitor {
    public struct Target {
        public let id: WindowID
        public let pid: pid_t
        public let element: AXUIElement

        public init(id: WindowID, pid: pid_t, element: AXUIElement) {
            self.id = id
            self.pid = pid
            self.element = element
        }
    }

    public var onWindowDestroyed: ((WindowID) -> Void)?

    private var observers: [pid_t: AXObserver] = [:]
    private var registered: [pid_t: [WindowID: AXUIElement]] = [:]

    public init() {}

    deinit {
        for (_, observer) in observers {
            CFRunLoopRemoveSource(
                CFRunLoopGetMain(),
                AXObserverGetRunLoopSource(observer),
                CFRunLoopMode.commonModes
            )
        }
    }

    /// Reconciles AX observers/notifications with the current managed windows.
    /// Call on the main thread.
    public func sync(_ targets: [Target]) {
        var desired: [pid_t: [WindowID: AXUIElement]] = [:]
        for target in targets {
            desired[target.pid, default: [:]][target.id] = target.element
        }

        // Remove observers for applications that no longer have managed windows.
        for pid in Array(observers.keys) where desired[pid] == nil {
            if let observer = observers.removeValue(forKey: pid) {
                CFRunLoopRemoveSource(
                    CFRunLoopGetMain(),
                    AXObserverGetRunLoopSource(observer),
                    CFRunLoopMode.commonModes
                )
            }
            registered.removeValue(forKey: pid)
        }

        for (pid, wanted) in desired {
            let observer: AXObserver
            if let existing = observers[pid] {
                observer = existing
            } else {
                var created: AXObserver?
                let result = AXObserverCreate(pid, windowDestroyedCallback, &created)
                guard result == .success, let created else { continue }
                observers[pid] = created
                registered[pid] = [:]
                CFRunLoopAddSource(
                    CFRunLoopGetMain(),
                    AXObserverGetRunLoopSource(created),
                    CFRunLoopMode.commonModes
                )
                observer = created
            }

            var current = registered[pid] ?? [:]
            // Remove notifications for closed/replaced windows.
            for (id, oldElement) in current {
                let isSameElement = wanted[id].map { CFEqual($0, oldElement) } ?? false
                if !isSameElement {
                    AXObserverRemoveNotification(
                        observer,
                        oldElement,
                        kAXUIElementDestroyedNotification as CFString
                    )
                    current.removeValue(forKey: id)
                }
            }
            // Register new windows.
            for (id, element) in wanted where current[id] == nil {
                let result = AXObserverAddNotification(
                    observer,
                    element,
                    kAXUIElementDestroyedNotification as CFString,
                    Unmanaged.passUnretained(self).toOpaque()
                )
                if result == .success {
                    current[id] = element
                }
            }
            registered[pid] = current
        }
    }

    fileprivate func handleDestroyed(_ element: AXUIElement) {
        for (_, windows) in registered {
            for (id, registeredElement) in windows where CFEqual(registeredElement, element) {
                DispatchQueue.main.async { [weak self] in
                    self?.onWindowDestroyed?(id)
                }
                return
            }
        }
    }
}

private let windowDestroyedCallback: AXObserverCallback = { _, element, _, refcon in
    guard let refcon else { return }
    let monitor = Unmanaged<WindowCloseMonitor>
        .fromOpaque(refcon)
        .takeUnretainedValue()
    monitor.handleDestroyed(element)
}
