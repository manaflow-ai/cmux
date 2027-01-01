public import AppKit
import AVFoundation
import IOSurface

/// The phone's screen inside a phone tab. It shows either the simulator's
/// own IOSurface (live: each SimulatorKit frame only marks the layer's
/// contents changed, no copy) or a still image. Mouse down, drag and up are
/// touches; typed keys go to the phone while it has focus. It reports when it
/// can be seen, so the tab stops frames while hidden.
@MainActor
public final class PhoneScreenView: NSView {
    private struct LayoutKey: Equatable {
        let bounds: CGRect
        let contentSize: CGSize
        let hasVideo: Bool
    }

    private static let screenLayerActions: [String: any CAAction] = [
        "bounds": NSNull(), "position": NSNull(), "frame": NSNull(),
        "contents": NSNull(), "cornerRadius": NSNull(), "backgroundColor": NSNull(),
        "hidden": NSNull(), "onOrderIn": NSNull(), "onOrderOut": NSNull(),
    ]
    private let content = CALayer()
    private static let contentsChanged = privateSelector("setContentsChanged")
    /// Hardware-decoded H.264 frames (Android live screens), shown over `content` while streaming.
    private var video: AVSampleBufferDisplayLayer?
    private var contentSize: CGSize = .zero
    private var appliedLayoutKey: LayoutKey?
    private var occlusion: Task<Void, Never>?
    private var lastVisible: Bool?
    var layoutApplyCount = 0

    /// A touch at a 0...1 screen point (top-left origin).
    var onTouch: (@MainActor (PhoneTouch.Phase, CGPoint) -> Void)?
    /// A key change (Mac key code, down) while the screen has focus; return false to pass it on.
    var onKey: (@MainActor (UInt16, Bool) -> Bool)?
    /// Called when the screen becomes visible or hidden (tab switch, window occlusion, minimize).
    var onVisibilityChange: (@MainActor (Bool) -> Void)?

    override public init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        content.actions = Self.screenLayerActions
        layer?.addSublayer(content)
        content.contentsGravity = .resizeAspect
        content.cornerRadius = 18
        content.masksToBounds = true
        content.backgroundColor = NSColor.black.cgColor
        setAccessibilityRole(.image)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// Shows a live surface. Call again with the same surface for every frame.
    func show(surface: IOSurface) {
        let size = CGSize(width: IOSurfaceGetWidth(surface), height: IOSurfaceGetHeight(surface))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if content.contents as AnyObject? !== surface {
            content.contents = surface
        } else if content.responds(to: Self.contentsChanged) {
            // Core Animation re-reads an IOSurface it already shows only when told its contents changed.
            _ = content.perform(Self.contentsChanged)
        } else {
            content.contents = nil
            content.contents = surface
        }
        CATransaction.commit()
        if size != contentSize {
            contentSize = size
            needsLayout = true
        }
    }

    /// Shows one compressed video frame (Android live screens); the layer decodes it.
    func show(sample: CMSampleBuffer) {
        let layer = video ?? {
            let made = AVSampleBufferDisplayLayer()
            made.actions = Self.screenLayerActions
            made.videoGravity = .resizeAspect
            made.cornerRadius = 18
            made.masksToBounds = true
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.layer?.addSublayer(made)
            CATransaction.commit()
            video = made
            appliedLayoutKey = nil
            needsLayout = true
            return made
        }()
        if layer.status == .failed { layer.flush() }
        layer.enqueue(sample)
        if let format = CMSampleBufferGetFormatDescription(sample) {
            let dims = CMVideoFormatDescriptionGetDimensions(format)
            let size = CGSize(width: Int(dims.width), height: Int(dims.height))
            if size != contentSize {
                contentSize = size
                needsLayout = true
            }
        }
    }

    /// Ends the video layer (the stream stopped); the still frame shows again.
    func endVideo() {
        guard let video else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        video.flushAndRemoveImage()
        video.removeFromSuperlayer()
        CATransaction.commit()
        self.video = nil
        appliedLayoutKey = nil
    }

    /// Shows a still frame (the `simctl` / `screencap` fallback).
    func show(image: NSImage?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        content.contents = image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        CATransaction.commit()
        let nextSize = image?.size ?? .zero
        if nextSize != contentSize {
            contentSize = nextSize
            needsLayout = true
        }
    }

    /// The screen as drawn now (aspect fit), for mapping clicks.
    var mapping: PhoneScreenMapping { PhoneScreenMapping(screen: contentSize, view: bounds.size) }

    override public func layout() {
        super.layout()
        let key = LayoutKey(bounds: bounds, contentSize: contentSize, hasVideo: video != nil)
        guard appliedLayoutKey != key else { return }
        appliedLayoutKey = key
        layoutApplyCount += 1

        let drawn = mapping.drawnRect
        let frame = drawn == .zero ? bounds : drawn
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if content.frame != frame { content.frame = frame }
        if let video, video.frame != frame { video.frame = frame }
        CATransaction.commit()
    }

    // MARK: Input

    override public var acceptsFirstResponder: Bool { onKey != nil }
    override public func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override public func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        touch(.began, event)
    }

    override public func mouseDragged(with event: NSEvent) { touch(.moved, event) }
    override public func mouseUp(with event: NSEvent) { touch(.ended, event) }

    private func touch(_ phase: PhoneTouch.Phase, _ event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        // Clamp drags that leave the screen so the touch still ends on it.
        let rect = mapping.drawnRect
        let clamped = CGPoint(x: min(max(local.x, rect.minX), rect.maxX), y: min(max(local.y, rect.minY), rect.maxY))
        guard let point = mapping.normalized(viewPoint: phase == .began ? local : clamped) else { return }
        onTouch?(phase, point)
    }

    override public func keyDown(with event: NSEvent) {
        // Command shortcuts stay with cmux; everything else types on the phone.
        if event.modifierFlags.contains(.command) || onKey?(event.keyCode, true) != true { super.keyDown(with: event) }
    }

    override public func keyUp(with event: NSEvent) {
        if event.modifierFlags.contains(.command) || onKey?(event.keyCode, false) != true { super.keyUp(with: event) }
    }

    // MARK: Visibility

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        occlusion?.cancel()
        occlusion = nil
        if let window {
            occlusion = Task { [weak self] in
                for await _ in NotificationCenter.default.notifications(named: NSWindow.didChangeOcclusionStateNotification, object: window) {
                    self?.reportVisibility()
                }
            }
        }
        reportVisibility()
    }

    override public func viewDidHide() {
        super.viewDidHide()
        reportVisibility()
    }

    override public func viewDidUnhide() {
        super.viewDidUnhide()
        reportVisibility()
    }

    /// True while some part of the screen can be seen.
    public var isOnScreen: Bool {
        guard let window, !isHiddenOrHasHiddenAncestor else { return false }
        return window.occlusionState.contains(.visible)
    }

    func reportVisibility() {
        let visible = isOnScreen
        guard visible != lastVisible else { return }
        lastVisible = visible
        onVisibilityChange?(visible)
    }

    /// Stops watching the window; the tab calls this when it closes.
    func close() {
        occlusion?.cancel()
        occlusion = nil
    }
}
