import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit
import TabSwitcherCore

struct SnapshotWindow: Equatable {
    let id: WindowID
    let frame: CGRect
}

/// Asynchronously captures and caches window thumbnails and a managed-window-
/// free desktop backdrop for the compositor overlay.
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
            for (id, image) in windows where Self.isUsableWindowImage(image) {
                images[id] = image
            }
            if let backdrop, Self.isUsableBackdrop(backdrop) {
                backdropImage = backdrop
            }
        }
        lock.unlock()
        startNextCapture()
    }

    private struct ImageStats {
        let opaqueFraction: CGFloat
        let minLuminance: CGFloat
        let maxLuminance: CGFloat
    }

    private static func imageStats(_ image: CGImage) -> ImageStats? {
        let width = 16
        let height = 16
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .low
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var opaque = 0
        var minLum: CGFloat = 1
        var maxLum: CGFloat = 0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let alpha = CGFloat(pixels[i + 3]) / 255
            if alpha > 0.9 { opaque += 1 }
            let r = CGFloat(pixels[i]) / 255
            let g = CGFloat(pixels[i + 1]) / 255
            let b = CGFloat(pixels[i + 2]) / 255
            let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
            minLum = min(minLum, lum)
            maxLum = max(maxLum, lum)
        }
        let count = CGFloat(width * height)
        return ImageStats(
            opaqueFraction: CGFloat(opaque) / count,
            minLuminance: minLum,
            maxLuminance: maxLum
        )
    }

    private static func isUsableWindowImage(_ image: CGImage) -> Bool {
        guard image.width > 0, image.height > 0,
              let stats = imageStats(image) else { return false }
        // Reject completely transparent/blank captures; opaque dark windows
        // (terminals, etc.) still pass.
        return stats.opaqueFraction > 0.5
    }

    private static func isUsableBackdrop(_ image: CGImage) -> Bool {
        guard image.width > 8, image.height > 8,
              let stats = imageStats(image) else { return false }
        // Reject transparent or uniformly black/blank captures that would make
        // the overlay's dark root background cover the whole screen.
        guard stats.opaqueFraction > 0.9 else { return false }
        if stats.maxLuminance < 0.02 { return false }
        if stats.maxLuminance - stats.minLuminance < 0.005 && stats.maxLuminance < 0.05 {
            return false
        }
        return true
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
