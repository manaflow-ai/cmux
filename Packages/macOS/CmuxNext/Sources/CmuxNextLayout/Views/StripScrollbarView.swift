import AppKit
import CmuxNextDesign
import CmuxNextWakeups
import QuartzCore

/// The thin scrollbar under the column strip (dock-column.md, B1 to B5):
/// a neutral thumb showing the visible range, no track color. Dragging the
/// thumb scrolls, a click beside it pages. `system` (the default) follows
/// ``SystemScrollers/nativeStyle``: `auto`, as every scroller in cmux is thin and
/// shown only while scrolling (SCROLLBARS-THIN). `auto` fades it in while the
/// strip scrolls or the pointer is over it and out after a one-shot
/// deadline; `always` keeps it while columns overflow; `off` hides it.
/// It takes the mouse only while shown, so clicks pass to the panes below.
/// While shown, its thumb is an occluder of the window's overlay host, so a
/// Chromium page under it (a child window above every view) leaves the thumb
/// showing and its clicks to the bar (cx-6so.44).
final class StripScrollbarView: NSView {
    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        init?(_ color: NSColor) {
            guard let resolved = color.usingColorSpace(.extendedSRGB) else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct ThemeKey: Equatable {
        let color: ColorKey
        let scale: CGFloat
    }

    private struct ThumbLayoutKey: Equatable {
        let frame: CGRect
        let thickness: CGFloat
    }

    struct Input: Equatable {
        var mode: StripScrollbarMode
        /// The track in this view's superview, full hit band height.
        var band: CGRect
        var offset: CGFloat
        var contentWidth: CGFloat
        var viewportWidth: CGFloat
        var snaps: [CGFloat]
    }

    /// Thumb drag lifecycle and track clicks, in strip offsets.
    var onDragBegan: (() -> Void)?
    var onDrag: ((CGFloat) -> Void)?
    var onDragEnded: (() -> Void)?
    var onPage: ((CGFloat) -> Void)?

    private let thumb = CALayer()
    private(set) var thumbRect: CGRect?
    private var input: Input?
    /// Set only by the hover owner (`PointerHover`, cx-3wu5): the pointer
    /// over the shown band now.
    private(set) var isHovered = false
    private var pointerHover: PointerHover?
    private var drag: (grab: CGFloat, width: CGFloat)?
    private(set) var isShown = false
    private let hideTimer: DemandTimer
    /// The window whose overlay host holds this bar's occluder.
    private weak var occludedWindow: NSWindow?
    private weak var appliedOccluderHost: WindowOverlayHost?
    private var occluderID: String { "strip-scrollbar-\(ObjectIdentifier(self).hashValue)" }
    private var appliedThumbLayoutKey: ThumbLayoutKey?
    private var appliedThemeKey: ThemeKey?
    private var hasAppliedOccluder = false
    private var appliedOccluderRect: CGRect?
    var onLayoutThumb: (@MainActor () -> Void)?
    var onApplyColors: (@MainActor () -> Void)?
    var onSyncOccluder: (@MainActor () -> Void)?

    /// Idle time before `auto` fades out.
    static let idleDelay: Duration = .milliseconds(1200)

    /// `hideClock` runs the `auto` fade-out deadline.
    init(hideClock: any Clock<Duration>) {
        hideTimer = DemandTimer(owner: "Layout.stripScrollbar.hide", clock: hideClock)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.addSublayer(thumb)
        thumb.opacity = 0
        setAccessibilityElement(true)
        setAccessibilityRole(.scrollBar)
        setAccessibilityLabel(LayoutStrings.stripScrollbarAccessibility)
        let hover = PointerHover(self) { [weak self] hovering in self?.setHovered(hovering) }
        hover.isHoverable = { [weak self] in self?.thumbRect != nil && self?.input?.mode != .off }
        pointerHover = hover
        // `system` re-resolves on a change of the macOS "Show scroll bars" setting.
        SystemScrollers.observe(self) { [weak self] _ in
            guard let self, let input = self.input, input.mode == .system else { return }
            self.update(input, scrolled: false)
        }
    }

    /// The mode applied now: `system` resolved against the macOS scroller style.
    private static func applied(_ mode: StripScrollbarMode) -> StripScrollbarMode {
        mode.resolved(legacyScrollers: SystemScrollers.nativeStyle == .legacy)
    }
    /// The mode the last `update` applied (a style change compares against it).
    private var appliedMode: StripScrollbarMode?

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    nonisolated override var isFlipped: Bool { true }

    /// Thumb thickness and the track inset from the band's bottom.
    static var thickness: CGFloat { Metrics.space2 }
    static var hoverThickness: CGFloat { Metrics.space3 }
    /// The band that takes the mouse while shown.
    static var bandHeight: CGFloat { Metrics.space5 }
    static var minimumThumbWidth: CGFloat { Metrics.space6 * 2 }

    /// New geometry or offset. `scrolled` is true when the offset moved
    /// (any cause): `auto` flashes the thumb.
    func update(_ input: Input, scrolled: Bool) {
        let previousMode = appliedMode
        self.input = input
        let mode = Self.applied(input.mode)
        appliedMode = mode
        if frame != input.band { frame = input.band }
        let track = CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height)
        thumbRect = StripScrollbarGeometry.thumb(track: track, offset: input.offset, contentWidth: input.contentWidth,
                                                 viewportWidth: input.viewportWidth, minimumThumbWidth: Self.minimumThumbWidth)
        layoutThumb()
        // The band moved, resized or lost its thumb under a possibly still
        // pointer: hover follows before the fade decision reads it.
        pointerHover?.refresh()
        switch mode {
        case .off, .system: // `system` never survives `applied`
            setShown(false)
        case .always:
            setShown(thumbRect != nil)
        case .auto:
            if thumbRect == nil {
                setShown(false)
            } else if scrolled || isHovered || drag != nil || (previousMode != .auto && previousMode != nil) {
                flash()
            }
        }
        syncOccluder()
    }

    private func layoutThumb() {
        guard let rect = thumbRect else { return }
        let thickness = isHovered || drag != nil ? Self.hoverThickness : Self.thickness
        let frame = CGRect(x: rect.minX, y: bounds.height - thickness - Metrics.space1, width: rect.width, height: thickness)
        let key = ThumbLayoutKey(frame: frame, thickness: thickness)
        if appliedThumbLayoutKey == key { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if thumb.frame != frame { thumb.frame = frame }
        if thumb.cornerRadius != thickness / 2 { thumb.cornerRadius = thickness / 2 }
        CATransaction.commit()
        appliedThumbLayoutKey = key
        onLayoutThumb?()
    }

    /// Shows the thumb and schedules the `auto` fade-out.
    private func flash() {
        setShown(true)
        guard appliedMode == .auto, !isHovered, drag == nil else {
            hideTimer.cancel()
            return
        }
        hideTimer.schedule(after: Self.idleDelay) { @MainActor [weak self] in
            guard let self, self.appliedMode == .auto, !self.isHovered, self.drag == nil else { return }
            self.setShown(false)
        }
    }

    private func setShown(_ shown: Bool) {
        if !shown { hideTimer.cancel() }
        guard shown != isShown else { return }
        isShown = shown
        syncOccluder()
        applyColors()
        let value: Float = shown ? 1 : 0
        _ = Motion.panes.set(thumb, "opacity", to: value, fade: shown ? .fadeIn : .fadeOut)
    }

    private func applyColors() {
        let scale = window?.backingScaleFactor ?? 2
        let alpha: CGFloat = isHovered || drag != nil ? 0.7 : 0.5
        performWithTheme {
            let color = Palette.textTertiary.withAlphaComponent(alpha)
            let key = ColorKey(color).map { ThemeKey(color: $0, scale: scale) }
            if let key, appliedThemeKey == key { return }
            thumb.backgroundColor = color.cgColor
            appliedThemeKey = key
            onApplyColors?()
        }
    }

    // Called for the bar's own `isHidden` and for an ancestor's (a screen switch, an empty workspace).
    override func viewDidHide() {
        super.viewDidHide()
        syncOccluder()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        syncOccluder()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
        syncOccluder()
    }

    /// The shown thumb's band (full band height, so hover thickening stays inside it) in window
    /// coordinates as this bar's occluder, nothing otherwise. A window it left drops it. Also run
    /// when an ancestor showed or hid without an `update` (a screen switch).
    func syncOccluder() {
        let rect = isShown && !isHiddenOrHasHiddenAncestor ? thumbRect.map { convert($0, to: nil) } : nil
        // A window in deallocation counts as none: a weak reference to it aborts the runtime.
        let window = self.window.flatMap { $0.isBeingDeallocated ? nil : $0 }
        let host = window.flatMap(WindowOverlayHost.existingHost(for:))
        if occludedWindow === window, appliedOccluderHost === host, hasAppliedOccluder, appliedOccluderRect == rect {
            return
        }
        if let oldHost = appliedOccluderHost, oldHost !== host {
            oldHost.setOccluder(id: occluderID, rect: nil)
        } else if let old = occludedWindow, old !== window {
            WindowOverlayHost.existingHost(for: old)?.setOccluder(id: occluderID, rect: nil)
        }
        occludedWindow = window
        appliedOccluderHost = host
        guard let host else {
            hasAppliedOccluder = false
            appliedOccluderRect = nil
            return
        }
        hasAppliedOccluder = true
        appliedOccluderRect = rect
        host.setOccluder(id: occluderID, rect: rect)
        onSyncOccluder?()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    // MARK: Mouse

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isShown, thumbRect != nil, !isHidden else { return nil }
        return super.hitTest(point)
    }

    /// A click on a window that is not key still scrolls, like a divider.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Hover came or went (an enter or exit, or the band moved under a
    /// still pointer): the thumb thickens and holds, or it may fade again.
    private func setHovered(_ hovering: Bool) {
        isHovered = hovering
        layoutThumb()
        applyColors()
        if hovering { flash() } else if drag == nil, isShown { flash() }
    }

    override func mouseDown(with event: NSEvent) {
        guard let thumbRect, let input else { return }
        let x = convert(event.locationInWindow, from: nil).x
        if x >= thumbRect.minX, x <= thumbRect.maxX {
            drag = (x - thumbRect.minX, thumbRect.width)
            hideTimer.cancel()
            layoutThumb()
            applyColors()
            onDragBegan?()
        } else if let target = StripScrollbarGeometry.pageTarget(clickX: x, thumb: thumbRect, offset: input.offset,
                                                                viewportWidth: input.viewportWidth, snaps: input.snaps) {
            onPage?(target)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let drag, let input else { return }
        let x = convert(event.locationInWindow, from: nil).x
        let maxOffset = ColumnStripGeometry.maxOffset(contentWidth: input.contentWidth, viewportWidth: input.viewportWidth)
        let offset = StripScrollbarGeometry.offset(forThumbMinX: x - drag.grab, thumbWidth: drag.width, track: bounds, maxOffset: maxOffset)
        onDrag?(offset)
    }

    override func mouseUp(with event: NSEvent) {
        guard drag != nil else { return }
        drag = nil
        layoutThumb()
        applyColors()
        onDragEnded?()
        flash()
    }
}
