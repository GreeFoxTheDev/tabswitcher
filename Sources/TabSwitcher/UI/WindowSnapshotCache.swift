import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit
import TabSwitcherCore

struct SnapshotWindow {
    let id: WindowID
    let frame: CGRect
}

/// Asynchronously captures and caches window thumbnails and a managed-window-
/// free desktop backdrop for the compositor overlay. Requires Screen Recording
/// permission; when unavailable, callers fall back to live AX window moves.
final class WindowSnapshotCache {
    private struct CaptureRequest {
        let windows: [SnapshotWindow]
        let geometry: DisplayGeometry
        let displayID: CGDirectDisplayID
        let scale: CGFloat
        let generation: Int
    }

    private let lock = NSLock()
    private var images: [WindowID: CGImage] = [:]
    private var backdropImage: CGImage?
    private var queuedRequest: CaptureRequest?
    private var isCapturing = false
    private var generation = 0

    var isAuthorized: Bool { CGPreflightScreenCaptureAccess() }

    func snapshot(for id: WindowID) -> CGImage? {
        lock.lock()
        defer { lock.unlock() }
        return images[id]
    }

    func hasSnapshots(for ids: [WindowID]) -> Bool {
        guard isAuthorized else { return false }
        lock.lock()
        defer { lock.unlock() }
        return ids.allSatisfy { images[$0] != nil }
    }

    var backdrop: CGImage? {
        lock.lock()
        defer { lock.unlock() }
        return backdropImage
    }

    func clear() {
        lock.lock()
        generation &+= 1
        images.removeAll()
        backdropImage = nil
        queuedRequest = nil
        lock.unlock()
    }

    func remove(_ id: WindowID) {
        lock.lock()
        images.removeValue(forKey: id)
        lock.unlock()
    }

    func prefetch(windows: [SnapshotWindow], geometry: DisplayGeometry, screen: NSScreen) {
        guard isAuthorized, !windows.isEmpty else { return }
        let displayID = (screen.deviceDescription[
            NSDeviceDescriptionKey("NSScreenNumber")
        ] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
        lock.lock()
        let currentGeneration = generation
        let request = CaptureRequest(
            windows: windows,
            geometry: geometry,
            displayID: displayID,
            scale: geometry.backingScale,
            generation: currentGeneration
        )
        queuedRequest = request
        if isCapturing {
            lock.unlock()
            return
        }
        isCapturing = true
        lock.unlock()
        startNextCapture()
    }

    private func startNextCapture() {
        lock.lock()
        guard let request = queuedRequest else {
            isCapturing = false
            lock.unlock()
            return
        }
        queuedRequest = nil
        lock.unlock()

        Task.detached(priority: .userInitiated) { [weak self] in
            let result = await Self.capture(request)
            guard let self else { return }
            self.storeCapture(
                windows: result.windows,
                backdrop: result.backdrop,
                generation: request.generation
            )
        }
    }

    private func storeCapture(
        windows: [WindowID: CGImage],
        backdrop: CGImage?,
        generation: Int
    ) {
        lock.lock()
        if generation == self.generation {
            for (id, image) in windows {
                images[id] = image
            }
            if let backdrop {
                backdropImage = backdrop
            }
        }
        lock.unlock()
        startNextCapture()
    }

    private static func capture(
        _ request: CaptureRequest
    ) async -> (windows: [WindowID: CGImage], backdrop: CGImage?) {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: true
            )
            let scWindowsByID = Dictionary(
                uniqueKeysWithValues: content.windows.map { ($0.windowID, $0) }
            )

            var captured: [WindowID: CGImage] = [:]
            for item in request.windows {
                guard let scWindow = scWindowsByID[CGWindowID(item.id.cgWindowID)] else {
                    continue
                }
                let configuration = SCStreamConfiguration()
                configuration.width = max(
                    1,
                    Int((item.frame.width * request.scale).rounded())
                )
                configuration.height = max(
                    1,
                    Int((item.frame.height * request.scale).rounded())
                )
                configuration.showsCursor = false
                // Shadows add asymmetric framing padding and shrink/squish the
                // window content when resized to the AX frame. Capture crisp
                // window content only; the overlay supplies matching GPU
                // shadows itself.
                configuration.ignoreShadowsSingleWindow = true
                let filter = SCContentFilter(desktopIndependentWindow: scWindow)
                if let image = try? await SCScreenshotManager.captureImage(
                    contentFilter: filter,
                    configuration: configuration
                ) {
                    captured[item.id] = image
                }
            }

            var backdrop: CGImage?
            if let display = content.displays.first(where: { $0.displayID == request.displayID }) {
                let managed = request.windows.compactMap {
                    scWindowsByID[CGWindowID($0.id.cgWindowID)]
                }
                // Exclude our own HUD and slide overlay too. If a capture
                // overlaps an active overlay, including it would bake the dark
                // overlay/dimmed image into the next transition's backdrop.
                let ownPID = ProcessInfo.processInfo.processIdentifier
                let ownWindows = content.windows.filter {
                    $0.owningApplication?.processID == ownPID
                }
                var seen = Set<CGWindowID>()
                let excluded = (managed + ownWindows).filter {
                    seen.insert($0.windowID).inserted
                }
                let filter = SCContentFilter(display: display, excludingWindows: excluded)
                let configuration = SCStreamConfiguration()
                configuration.width = max(
                    1,
                    Int((request.geometry.fullFrame.width * request.scale).rounded())
                )
                configuration.height = max(
                    1,
                    Int((request.geometry.fullFrame.height * request.scale).rounded())
                )
                configuration.showsCursor = false
                if let fullImage = try? await SCScreenshotManager.captureImage(
                    contentFilter: filter,
                    configuration: configuration
                ) {
                    let fullFrame = request.geometry.fullFrame
                    let usable = request.geometry.usableFrame
                    let scaleX = CGFloat(fullImage.width) / max(1, fullFrame.width)
                    let scaleY = CGFloat(fullImage.height) / max(1, fullFrame.height)
                    let crop = CGRect(
                        x: (usable.minX - fullFrame.minX) * scaleX,
                        y: (usable.minY - fullFrame.minY) * scaleY,
                        width: usable.width * scaleX,
                        height: usable.height * scaleY
                    ).integral
                    backdrop = fullImage.cropping(to: crop) ?? fullImage
                }
            }
            return (captured, backdrop)
        } catch {
            return ([:], nil)
        }
    }
}
