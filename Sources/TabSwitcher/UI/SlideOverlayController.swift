import AppKit
import CoreGraphics
import QuartzCore
import TabSwitcherCore
import TabSwitcherWindowKit

/// Borderless, non-activating compositor overlay used for sideways carousel
/// slides. Window thumbnails are animated with GPU-backed CALayers on a display
/// link; no external AX writes happen inside the frame callback. Real windows
/// are committed once when the slide settles.
final class SlideOverlayController: NSObject {
    private final class OverlayRootView: NSView {
        override func makeBackingLayer() -> CALayer {
            let layer = CALayer()
            // Keep the backing layer transparent. A valid opaque backdrop
            // covers the whole overlay; if a capture were ever invalid we must
            // never fall back to a dark sheet dimming the entire screen.
            layer.backgroundColor = NSColor.clear.cgColor
            layer.masksToBounds = true
            return layer
        }

        override var isOpaque: Bool { true }
    }

    private final class OverlayPanel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private let panel: OverlayPanel
    private let rootView: OverlayRootView
    private let backdropLayer = CALayer()
    private var windowLayers: [WindowID: CALayer] = [:]

    private var geometry: DisplayGeometry?
    private var startFrames: [WindowID: CGRect] = [:]
    private var targetFrames: [WindowID: CGRect] = [:]
    private var currentFrames: [WindowID: CGRect] = [:]
    private var startTime: CFTimeInterval = 0
    private var duration: TimeInterval = 0
    private var completion: (() -> Void)?
    private var displayLink: CADisplayLink?
    private var safetyWorkItem: DispatchWorkItem?
    private var fadeLink: CADisplayLink?
    private var fadeStart: CFTimeInterval = 0
    private var fadeDuration: TimeInterval = 0

    private(set) var isPresented = false
    var isAnimating: Bool { displayLink != nil }

    var presentedWindowIDs: [WindowID] { Array(windowLayers.keys) }
    var frames: [WindowID: CGRect] { currentFrames }

    override init() {
        panel = OverlayPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        rootView = OverlayRootView(frame: NSRect(x: 0, y: 0, width: 320, height: 200))
        super.init()

        panel.isFloatingPanel = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.animationBehavior = .none
        panel.level = .modalPanel
        panel.collectionBehavior = [.ignoresCycle]
        panel.isReleasedWhenClosed = false

        rootView.wantsLayer = true
        rootView.autoresizingMask = [.width, .height]
        rootView.layer?.masksToBounds = true
        backdropLayer.contentsGravity = .resize
        rootView.layer?.addSublayer(backdropLayer)
        panel.contentView = rootView
    }

    /// Prepares the panel and snapshot layers for a new slide. Call only when
    /// the overlay is not already presented; use `animate` to retarget an
    /// active slide from its current visual frames.
    func show(
        snapshots: [WindowID: CGImage],
        backdrop: CGImage?,
        screen: NSScreen,
        geometry: DisplayGeometry
    ) {
        guard !isPresented else { return }
        self.geometry = geometry
        let appKitFrame = DisplayProvider.appKitFrame(
            forQuartzFrame: geometry.usableFrame,
            primaryScreen: screen
        )
        stopFadeLink()
        panel.alphaValue = 1
        panel.setFrame(appKitFrame, display: false)
        panel.colorSpace = screen.colorSpace
        rootView.frame = NSRect(origin: .zero, size: appKitFrame.size)
        rootView.layer?.contentsScale = geometry.backingScale
        backdropLayer.frame = rootView.bounds
        backdropLayer.contentsScale = geometry.backingScale
        backdropLayer.contents = backdrop
        rootView.layer?.backgroundColor = NSColor.clear.cgColor

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (id, layer) in windowLayers {
            if snapshots[id] == nil {
                layer.removeFromSuperlayer()
                windowLayers.removeValue(forKey: id)
            }
        }
        for (id, image) in snapshots {
            let layer: CALayer
            if let existing = windowLayers[id] {
                layer = existing
            } else {
                layer = CALayer()
                layer.contentsGravity = .resize
                layer.masksToBounds = false
                layer.contentsScale = geometry.backingScale
                // Approximate the WindowServer shadow so toggling the overlay
                // does not make windows lose their shadows/contrast.
                layer.shadowColor = NSColor.black.cgColor
                layer.shadowOpacity = 0.32
                layer.shadowRadius = 16
                layer.shadowOffset = CGSize(width: 0, height: -6)
                // The backdrop is sublayer 0; snapshots always sit above it.
                rootView.layer?.addSublayer(layer)
                windowLayers[id] = layer
            }
            layer.contents = image
            layer.opacity = 1
            layer.transform = CATransform3DIdentity
        }
        CATransaction.commit()
        isPresented = true
    }

    /// Shows the snapshot overlay statically at `frames` without any slide.
    /// Used for crossfade-only focus transitions when sliding transitions are
    /// disabled: the real windows commit instantly behind it, then
    /// `fadeOutAndHide` reveals the new layout with a crossfade.
    func hold(frames: [WindowID: CGRect]) {
        guard isPresented else { return }
        stopFadeLink()
        panel.alphaValue = 1
        stopDisplayLink()
        completion = nil
        startFrames = frames
        targetFrames = frames
        currentFrames = frames

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (id, layer) in windowLayers {
            if frames[id] != nil {
                layer.opacity = 1
                layer.transform = CATransform3DIdentity
            } else {
                layer.opacity = 0
            }
        }
        CATransaction.commit()
        applyFrames(frames)
        CATransaction.flush()
        if !panel.isVisible {
            panel.orderFrontRegardless()
        }
    }

    func animate(
        from startFrames: [WindowID: CGRect],
        to targetFrames: [WindowID: CGRect],
        animation: AnimationCurve,
        completion: @escaping () -> Void
    ) {
        guard isPresented, animation.duration > 0,
              targetFrames.keys.allSatisfy({ windowLayers[$0] != nil }),
              startFrames.keys.allSatisfy({ windowLayers[$0] != nil }) else {
            completion()
            return
        }
        // Cancel any in-flight post-commit fade and show the overlay at full
        // opacity again for the new slide.
        stopFadeLink()
        panel.alphaValue = 1
        stopDisplayLink()
        self.startFrames = startFrames
        self.targetFrames = targetFrames
        self.currentFrames = startFrames
        self.duration = animation.duration
        self.completion = completion
        self.startTime = CACurrentMediaTime()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for id in startFrames.keys {
            windowLayers[id]?.opacity = 1
            windowLayers[id]?.transform = CATransform3DIdentity
        }
        CATransaction.commit()
        applyFrames(startFrames)
        // Order the panel in only after the backdrop and snapshot layers have
        // their final frames; showing an empty dark panel for a frame causes a
        // visible dim/brightness flicker at the start of every slide.
        CATransaction.flush()
        if !panel.isVisible {
            panel.orderFrontRegardless()
        }
        startDisplayLink()

        // Safety net: never strand the overlay and block scanning if the
        // display link stops firing (display sleep, app nap, etc.).
        safetyWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.isAnimating else { return }
            self.finishAnimation()
        }
        safetyWorkItem = item
        DispatchQueue.main.asyncAfter(
            deadline: .now() + animation.duration + 0.25,
            execute: item
        )
    }

    func cancelAnimation() {
        stopDisplayLink()
        completion = nil
    }

    func hide() {
        stopFadeLink()
        stopDisplayLink()
        completion = nil
        isPresented = false
        panel.alphaValue = 1
        startFrames.removeAll()
        targetFrames.removeAll()
        currentFrames.removeAll()
        for layer in windowLayers.values {
            layer.removeFromSuperlayer()
        }
        windowLayers.removeAll()
        backdropLayer.contents = nil
        panel.orderOut(nil)
    }

    /// Smoothly cross-fades from the snapshot overlay to the freshly committed
    /// real windows/focus. This hides the appearance change between inactive
    /// snapshot chrome and active real window contrast/shadows behind motion.
    func fadeOutAndHide(duration: TimeInterval = 0.12) {
        guard isPresented else { return }
        stopFadeLink()
        stopDisplayLink()
        completion = nil
        guard duration > 0 else {
            hide()
            return
        }
        fadeStart = CACurrentMediaTime()
        fadeDuration = duration
        let link = rootView.displayLink(
            target: self,
            selector: #selector(fadeLinkFired(_:))
        )
        link.add(to: .main, forMode: .common)
        fadeLink = link
    }

    private func stopFadeLink() {
        fadeLink?.invalidate()
        fadeLink = nil
    }

    @objc private func fadeLinkFired(_ link: CADisplayLink) {
        let elapsed = max(0, link.targetTimestamp - fadeStart)
        let t = min(max(elapsed / fadeDuration, 0), 1)
        // Ease-out alpha fade: starts moving immediately, settles smoothly.
        let remaining = 1 - t
        panel.alphaValue = CGFloat(remaining * remaining)
        if t >= 1 {
            hide()
        }
    }

    private func startDisplayLink() {
        let link = rootView.displayLink(
            target: self,
            selector: #selector(displayLinkFired(_:))
        )
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        safetyWorkItem?.cancel()
        safetyWorkItem = nil
    }

    @objc private func displayLinkFired(_ link: CADisplayLink) {
        let elapsed = max(0, link.targetTimestamp - startTime)
        let progress = CGFloat(
            AnimationSpring.criticallyDampedProgress(elapsed: elapsed, duration: duration)
        )

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        var frames: [WindowID: CGRect] = [:]
        for (id, start) in startFrames {
            guard let layer = windowLayers[id] else { continue }
            if let target = targetFrames[id] {
                let rect = CGRect(
                    x: start.minX + (target.minX - start.minX) * progress,
                    y: start.minY + (target.minY - start.minY) * progress,
                    width: start.width + (target.width - start.width) * progress,
                    height: start.height + (target.height - start.height) * progress
                )
                frames[id] = rect
                applyFrame(rect, to: layer)
                layer.opacity = 1
                layer.transform = CATransform3DIdentity
            } else {
                // Closing window: keep its last thumbnail at its old frame and
                // fade/shrink it out while surviving neighbours reflow.
                frames[id] = start
                applyFrame(start, to: layer)
                let scale = 1 - 0.06 * progress
                layer.transform = CATransform3DMakeScale(scale, scale, 1)
                layer.opacity = Float(max(0, 1 - progress))
            }
        }
        CATransaction.commit()
        currentFrames = frames

        if elapsed >= duration {
            finishAnimation()
        }
    }

    private func finishAnimation() {
        stopDisplayLink()
        currentFrames = targetFrames
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (id, layer) in windowLayers {
            if targetFrames[id] != nil {
                layer.opacity = 1
                layer.transform = CATransform3DIdentity
            } else {
                layer.opacity = 0
            }
        }
        applyFrames(targetFrames)
        CATransaction.commit()
        let callback = completion
        completion = nil
        callback?()
    }

    private func applyFrames(_ frames: [WindowID: CGRect]) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (id, frame) in frames {
            applyFrame(frame, to: windowLayers[id])
        }
        CATransaction.commit()
    }

    private func applyFrame(_ frame: CGRect, to layer: CALayer?) {
        guard let layer, let geometry else { return }
        let usable = geometry.usableFrame
        // CALayer coordinate space is bottom-left; input frames are Quartz
        // top-left global coordinates.
        let localFrame = CGRect(
            x: frame.minX - usable.minX,
            y: usable.maxY - frame.maxY,
            width: frame.width,
            height: frame.height
        )
        let previousSize = layer.bounds.size
        layer.frame = localFrame
        // Path-based shadows stay on the GPU and avoid per-frame alpha-mask
        // rendering. The size is constant during a slide, so this updates
        // only when the window size actually changes.
        if layer.shadowPath == nil || previousSize != localFrame.size {
            let radius = min(10, min(localFrame.width, localFrame.height) / 2)
            layer.shadowPath = CGPath(
                roundedRect: CGRect(origin: .zero, size: localFrame.size),
                cornerWidth: radius,
                cornerHeight: radius,
                transform: nil
            )
        }
    }
}
