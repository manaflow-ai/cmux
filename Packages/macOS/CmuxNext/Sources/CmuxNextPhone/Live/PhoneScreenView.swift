public import AppKit
import AVFoundation
import IOSurface

/// The phone's screen inside a phone tab. It shows either the simulator's
/// own IOSurface (live: each SimulatorKit frame only marks the layer's
/// contents changed, no copy) or a still image. Mouse down, drag and up are
/// touches; typed keys go to the phone while it has focus. It reports when it
/// can be seen, so the tab stops frames while hidden.
@MainActor
public final class PhoneScreenView: NSView, NSMenuItemValidation {
    private let content = CALayer()
    /// The device around the screen: a thin dark band with a hairline edge and a soft shadow. With no
    /// screen yet (shut down, booting) it is an empty phone outline, so the tab never shows a bare void.
    private let bezel = CALayer()
    private static let contentsChanged = privateSelector("setContentsChanged")
    /// Hardware-decoded H.264 frames (Android live screens), shown over `content` while streaming.
    private var video: AVSampleBufferDisplayLayer?
    private var contentSize: CGSize = .zero
    private var occlusion: Task<Void, Never>?
    private var lastVisible: Bool?

    /// A touch at a 0...1 screen point (top-left origin).
    var onTouch: (@MainActor (PhoneTouch.Phase, CGPoint) -> Void)?
    /// A key change (Mac key code, down) while the screen has focus; return false to pass it on.
    var onKey: (@MainActor (UInt16, Bool) -> Bool)?
    /// Called when the screen becomes visible or hidden (tab switch, window occlusion, minimize).
    var onVisibilityChange: (@MainActor (Bool) -> Void)?
    /// A mouse wheel notch as one swipe, from and to 0...1 screen points (trackpads send ``onTouch``).
    var onSwipe: (@MainActor (CGPoint, CGPoint) -> Void)?
    /// Command-V or Edit > Paste while the screen has focus: the Mac's clipboard text.
    var onPaste: (@MainActor (String) -> Void)?
    /// A click on the empty phone outline (nothing shown yet): the tab boots a shut down phone.
    var onIdleClick: (@MainActor () -> Void)?
    /// Whether the phone shown now takes a paste (ready, and its backend has a clipboard).
    var canPaste: @MainActor () -> Bool = { false }
    /// Where a trackpad scroll's touch is now (0...1), while one is down, and where it began.
    private var scrollTouch: CGPoint?
    private var scrollStart: CGPoint?
    /// Smooth phase-less scrolling (a mouse with precise deltas) not yet sent.
    private var wheelCarry = PhoneWheelCarry()
    /// The modifier keys held down on the phone (Mac key codes), released when focus leaves.
    private var heldModifiers: Set<UInt16> = []

    override public init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.addSublayer(bezel)
        layer?.addSublayer(content)
        content.contentsGravity = .resizeAspect
        content.cornerRadius = 18
        content.cornerCurve = .continuous
        content.masksToBounds = true
        content.backgroundColor = NSColor.black.cgColor
        bezel.cornerCurve = .continuous
        bezel.backgroundColor = NSColor(white: 0.06, alpha: 1).cgColor // colour-allow: the phone's hardware bezel, near black in every theme
        bezel.borderWidth = 1
        bezel.borderColor = NSColor(white: 1, alpha: 0.14).cgColor // colour-allow: the bezel's edge highlight, same in every theme
        bezel.shadowColor = NSColor.black.cgColor
        bezel.shadowOpacity = 0.35
        bezel.shadowRadius = 18
        bezel.shadowOffset = CGSize(width: 0, height: -6)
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
            made.videoGravity = .resizeAspect
            made.cornerRadius = 18
            made.masksToBounds = true
            self.layer?.addSublayer(made)
            video = made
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
        video?.flushAndRemoveImage()
        video?.removeFromSuperlayer()
        video = nil
    }

    /// Shows a still frame (the `simctl` / `screencap` fallback).
    func show(image: NSImage?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        content.contents = image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        CATransaction.commit()
        contentSize = image?.size ?? .zero
        needsLayout = true
    }

    /// Where an agent touched, at a 0...1 screen point (top-left origin): a ring over the screen that fades out
    /// with Core Animation's own implicit fade (iPhone Use, so the person sees what the agent does). Nothing while
    /// no screen shows. Faded rings are dropped on the next touch.
    func ripple(at point: CGPoint) {
        let rect = content.frame
        guard contentSize != .zero, rect.width > 0, (0...1).contains(point.x), (0...1).contains(point.y) else { return }
        for faded in touchMarks { faded.removeFromSuperlayer() }
        let center = CGPoint(x: rect.minX + point.x * rect.width, y: rect.maxY - point.y * rect.height)
        let ring = CAShapeLayer()
        let size: CGFloat = 36
        ring.frame = CGRect(x: center.x - size / 2, y: center.y - size / 2, width: size, height: size)
        ring.path = CGPath(ellipseIn: ring.bounds.insetBy(dx: 1, dy: 1), transform: nil)
        ring.fillColor = NSColor.controlAccentColor.withAlphaComponent(0.25).cgColor
        ring.strokeColor = NSColor.controlAccentColor.cgColor
        ring.lineWidth = 2
        // An explicit fade: the ring shows at full strength, then fades. (Setting `opacity = 0` right after adding
        // the layer in the same pass gave Core Animation no drawn ring to fade from, so no ring ever showed.)
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.duration = Self.rippleSeconds
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ring.opacity = 0 // the value after the fade
        layer?.addSublayer(ring)
        ring.add(fade, forKey: "fade")
        CATransaction.commit()
        touchMarks = [ring]
        lastRipple = point
    }

    /// How long an agent touch's ring takes to fade.
    static let rippleSeconds: CFTimeInterval = 0.6

    /// The rings drawn at agent touches, removed at the next one.
    private(set) var touchMarks: [CALayer] = []

    /// The last ripple's point (tests).
    private(set) var lastRipple: CGPoint?

    /// The screen as drawn now (aspect fit), for mapping clicks.
    var mapping: PhoneScreenMapping { PhoneScreenMapping(screen: contentSize, view: bounds.size) }

    override public func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let drawn = mapping.drawnRect
        let screenRect = drawn == .zero ? Self.placeholderRect(in: bounds) : drawn
        let radius = Self.cornerRadius(for: screenRect.size)
        content.frame = screenRect
        content.cornerRadius = radius
        video?.frame = content.frame
        video?.cornerRadius = radius
        let band = Self.bezelWidth(for: screenRect.size)
        bezel.frame = screenRect.insetBy(dx: -band, dy: -band)
        bezel.cornerRadius = radius + band
        bezel.shadowPath = CGPath(roundedRect: bezel.bounds, cornerWidth: radius + band, cornerHeight: radius + band, transform: nil)
        CATransaction.commit()
    }

    /// A phone's screen corners scale with it (about 13% of a tall phone's width, as on Face ID iPhones);
    /// a squarer screen (iPad, a phone on its side) has smaller ones.
    nonisolated static func cornerRadius(for size: CGSize) -> CGFloat {
        guard size.width > 0, size.height > 0 else { return 0 }
        let short = min(size.width, size.height), long = max(size.width, size.height)
        return (long / short > 1.8 ? 0.13 : 0.045) * short
    }

    /// The device band around the screen: a few points, thinner on a small screen.
    nonisolated static func bezelWidth(for size: CGSize) -> CGFloat {
        min(8, max(3, min(size.width, size.height) * 0.022))
    }

    /// An empty phone outline (19.5:9, as an iPhone) fit in `bounds`, for a tab with no screen yet.
    nonisolated static func placeholderRect(in bounds: CGRect) -> CGRect {
        let ratio: CGFloat = 9 / 19.5
        let height = min(bounds.height * 0.92, bounds.width * 0.9 / ratio)
        let size = CGSize(width: height * ratio, height: height)
        return CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
    }

    // MARK: Input

    override public var acceptsFirstResponder: Bool { onKey != nil }
    override public func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override public func mouseDown(with event: NSEvent) {
        // A click during a two-finger scroll: the scroll's finger lifts first, so the click is its own touch.
        endScroll()
        if contentSize == .zero {
            let local = convert(event.locationInWindow, from: nil)
            if Self.placeholderRect(in: bounds).contains(local) { onIdleClick?() }
            return
        }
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

    /// Shift, Control and Option go to the phone as their own key changes, so a typed capital or symbol
    /// arrives shifted. Command stays with cmux (its shortcuts), as in ``keyDown(with:)``.
    override public func flagsChanged(with event: NSEvent) {
        guard let flag = PhoneKeyboard.modifierFlag(forMacKeyCode: event.keyCode) else { return super.flagsChanged(with: event) }
        // One event per press and one per release of each key, so a held key's next event is its
        // release, even while the other side's key keeps the flag set (left and right Shift).
        let down = event.modifierFlags.contains(flag) && !heldModifiers.contains(event.keyCode)
        guard onKey?(event.keyCode, down) == true else { return super.flagsChanged(with: event) }
        if down { heldModifiers.insert(event.keyCode) } else { heldModifiers.remove(event.keyCode) }
    }

    override public func resignFirstResponder() -> Bool {
        // A modifier still down when focus leaves would stay stuck on the phone.
        releaseModifiers()
        return super.resignFirstResponder()
    }

    /// Lifts whatever the phone still holds from this screen: a scroll's finger and held modifier
    /// keys. The tab calls it before it stops streaming, changes phone or closes, so nothing stays
    /// down on the phone. A modifier let go in another app (Command-Tab away) is released by the
    /// `flagsChanged` AppKit sends when this window is key again.
    func endInput() {
        endScroll()
        releaseModifiers()
    }

    private func endScroll() {
        guard let at = scrollTouch else { return }
        scrollTouch = nil
        scrollStart = nil
        onTouch?(.ended, at)
    }

    private func releaseModifiers() {
        let held = heldModifiers
        heldModifiers = []
        for code in held { _ = onKey?(code, false) }
    }

    /// Command-V pastes the Mac's clipboard on the phone (Edit > Paste sends ``paste(_:)`` too).
    override public func performKeyEquivalent(with event: NSEvent) -> Bool {
        let bare = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let commandOnly = event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command
        guard commandOnly, bare == "v", window?.firstResponder === self, canPaste(),
              NSPasteboard.general.string(forType: .string)?.isEmpty == false else { return super.performKeyEquivalent(with: event) }
        paste(nil)
        return true
    }

    @objc public func paste(_ sender: Any?) {
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return }
        onPaste?(text)
    }

    /// A trackpad scroll is one touch that follows the fingers, so the phone scrolls (and flings on
    /// release) as under a finger; the Mac's momentum events are dropped because the phone adds its own.
    /// A mouse wheel notch, which has no phases, is one short swipe.
    override public func scrollWheel(with event: NSEvent) {
        let rect = mapping.drawnRect
        guard onTouch != nil, rect.width > 0, rect.height > 0 else { return super.scrollWheel(with: event) }
        let delta = CGPoint(x: event.scrollingDeltaX / rect.width, y: event.scrollingDeltaY / rect.height)
        if event.phase.isEmpty, event.momentumPhase.isEmpty {
            let local = convert(event.locationInWindow, from: nil)
            guard let start = mapping.normalized(viewPoint: local) else { return }
            // A notch is a line, not points: about one list row per notch. Smooth deltas add up until they
            // make a swipe the phone reads as one, never a tap (3 pt steps opened rows).
            let scale = event.hasPreciseScrollingDeltas ? 1.0 : 40.0
            guard let step = wheelCarry.add(CGPoint(x: delta.x * scale, y: delta.y * scale)) else { return }
            onSwipe?(start, Self.clamped(CGPoint(x: start.x + step.x, y: start.y + step.y)))
            return
        }
        guard event.momentumPhase.isEmpty else { return }
        if event.phase.contains(.began) {
            endScroll()
            guard let start = mapping.normalized(viewPoint: convert(event.locationInWindow, from: nil)) else { return }
            scrollTouch = start
            scrollStart = start
            onTouch?(.began, start)
        }
        if event.phase.contains(.changed), let at = scrollTouch {
            let wanted = CGPoint(x: at.x + delta.x, y: at.y + delta.y)
            let next = Self.clamped(wanted)
            scrollTouch = next
            onTouch?(.moved, next)
            // At the screen's edge the finger lifts and comes down again where the scroll began, so a
            // long scroll keeps moving the page instead of pinning at the edge.
            if next != wanted, let start = scrollStart {
                onTouch?(.ended, next)
                scrollTouch = start
                onTouch?(.began, start)
            }
        }
        if event.phase.contains(.ended) || event.phase.contains(.cancelled) { endScroll() }
    }

    private static func clamped(_ point: CGPoint) -> CGPoint {
        CGPoint(x: min(max(point.x, 0), 1), y: min(max(point.y, 0), 1))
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
        endInput()
        occlusion?.cancel()
        occlusion = nil
    }
}

extension PhoneScreenView {
    /// Paste is on while the phone takes it and the clipboard has text.
    public func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard item.action == #selector(paste(_:)) else { return true }
        return canPaste() && NSPasteboard.general.string(forType: .string)?.isEmpty == false
    }
}
