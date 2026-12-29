import AppKit
import CmuxNextDesign
import CmuxNextCompat

/// Strip on the sidebar's edge facing the content that resizes it. Invisible until
/// the pointer is over it; then a hairline fades in (and stays while
/// dragging), so the edge never shows as a seam at rest.
///
/// The strip is wider than the line and lies across the edge (`SidebarResizeBand`), so the
/// container mounts it in its superview: inside the container AppKit would clip the outer part
/// out of hit testing, cursor rects and hover (u2255).
final class SidebarResizeHandle: NSView, KeyNeutralPressTarget {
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
        let accent: ColorKey
        let scale: CGFloat
    }

    private struct LineFrameKey: Equatable {
        let frame: CGRect
        let boundsHeight: CGFloat
        let suppressLine: Bool
    }

    enum Phase {
        case began
        case changed(CGFloat)
        case ended
    }

    var onDrag: ((Phase) -> Void)?
    private let onboardingLocked: () -> Bool
    private var blockedByOverlay = false
    private var isLocked: Bool { blockedByOverlay || onboardingLocked() }
    private(set) var isDragging = false { didSet { if isDragging != oldValue { updateLine() } } }
    /// Set by the hover owner (`PointerHover`, cx-3wu5).
    private(set) var isHovered = false { didSet { if isHovered != oldValue { updateLine() } } }
    private var pointerHover: PointerHover?
    private var startX: CGFloat = 0
    private let line = CALayer()
    /// The wallpaper's rim light along the edge (`appearance.wallpaperLighting`, ``WallpaperRimLayer``).
    private lazy var wallpaperRim = WallpaperRimLayer(host: self)
    /// The accent band on the edge while hovered or dragged (`DividerGlowBand`).
    let glow = DividerGlowBand()
    private var appliedThemeKey: ThemeKey?
    private var appliedLineFrameKey: LineFrameKey?
    var onApplyTheme: (@MainActor () -> Void)?
    var onUpdateLineFrame: (@MainActor () -> Void)?

    /// Width of the line at rest (`sidebar.border`); 0 shows it only on
    /// hover or while dragging.
    /// Where the sidebar's edge is, from the strip's minX: the line is drawn centered on it.
    var edgeOffset: CGFloat = 0 {
        didSet { if edgeOffset != oldValue { needsLayout = true } }
    }

    var restingLineWidth: CGFloat = 0 {
        didSet {
            guard restingLineWidth != oldValue else { return }
            needsLayout = true
            updateLine()
        }
    }

    /// In a curved-card window, the top of the card: the root supplies this y coordinate after layout;
    /// flat styles leave it at zero. A resting border line (`sidebar.border`) runs the whole edge
    /// whatever it says (``updateLineFrame()``).
    var lineMinY: CGFloat = 0 {
        didSet {
            guard lineMinY != oldValue else { return }
            needsLayout = true
            updateLineFrame()
        }
    }

    /// The line's frame after layout, exposed for geometry tests without exposing its layer.
    var drawnLineFrame: CGRect { line.frame }

    /// The line frame for the current bounds and metrics, valid before `layout()` updates the layer.
    var resolvedLineFrame: CGRect { resolvedLineFrame(restingWidth: restingLineWidth) }

    func resolvedLineFrame(restingWidth: CGFloat) -> CGRect {
        let width = restingWidth > 0 ? restingWidth : Metrics.lineWidth(Metrics.dividerThickness)
        let minY = restingWidth > 0 ? 0 : min(max(0, lineMinY), bounds.height)
        return CGRect(x: edgeOffset - width / 2, y: minY, width: width, height: bounds.height - minY)
    }

    /// The hairline shows at rest when the sidebar border is on, else only
    /// on hover or while dragging, and never as hover feedback beside the
    /// curved main pane: the card's edge is the seam there, and the glow
    /// (``glow``) marks the hover. The hit area and the resize cursor stay.
    /// In the rounded shell (`CornerFlush.isShellActive`) no line or glow is drawn.
    var isLineVisible: Bool {
        guard !CornerFlush.isShellActive else { return false }
        return restingLineWidth > 0 || (!isLocked && (isHovered || isDragging) && !Metrics.cardEdgeIsSidebarSeam)
    }

    /// The drawn width: the border's, else the divider hairline.
    var lineWidth: CGFloat { restingLineWidth > 0 ? restingLineWidth : Metrics.lineWidth(Metrics.dividerThickness) }

    init(frame: NSRect = .zero, isLocked: @escaping () -> Bool = { false }) {
        self.onboardingLocked = isLocked
        super.init(frame: frame)
        wantsLayer = true
        line.opacity = 0
        layer?.addSublayer(line)
        layer?.addSublayer(wallpaperRim)
        layer?.addSublayer(glow.layer)
        setAccessibilityElement(true)
        setAccessibilityRole(.splitter)
        setAccessibilityLabel(Strings.resize)
        setAccessibilityIdentifier("cmux.sidebar.resize")
        pointerHover = PointerHover(self) { [weak self] hovering in self?.setHovered(hovering) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private static var resizeCursor: NSCursor {
        if #available(macOS 15, *) { return .columnResize }
        return .resizeLeftRight
    }

    override func resetCursorRects() {
        guard !isLocked else { return }
        addCursorRect(bounds, cursor: Self.resizeCursor)
    }

    override func layout() {
        super.layout()
        updateLine()
        updateLineFrame()
    }

    private func updateLineFrame() {
        let frame = resolvedLineFrame
        let suppressLine = CornerFlush.isShellActive
        let key = LineFrameKey(frame: frame, boundsHeight: bounds.height, suppressLine: suppressLine)
        if appliedLineFrameKey == key { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let width = frame.width
        if line.frame != frame { line.frame = frame }
        if wallpaperRim.isHidden != suppressLine { wallpaperRim.isHidden = suppressLine }
        CATransaction.commit()
        // The glow runs the whole edge, also where the line keeps to the titlebar band beside the card.
        glow.place(along: CGRect(x: line.frame.minX, y: 0, width: width, height: bounds.height), vertical: true)
        if !suppressLine {
            wallpaperRim.place(CGRect(x: line.frame.minX, y: 0, width: max(1, width), height: bounds.height), cornerRadius: 0, lineWidth: max(1, width))
        }
        appliedLineFrameKey = key
        onUpdateLineFrame?()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyLineTheme()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyLineTheme()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        ResizeBands.register(self) // the band has priority over any scroller's knob under it
        refreshOverlayLock()
        applyLineTheme()
    }

    /// The hairline's color and width both go through the border metric
    /// (`Palette.separator`, `Metrics.lineWidth`): a borders change repaints
    /// here, and the relayout picks up the width.
    private func applyLineTheme() {
        let scale = window?.backingScaleFactor ?? 2
        var changed = false
        performWithTheme {
            let resolved = Palette.surfaceOverride(.splitDivider) ?? Palette.chromeDivider
            let accent = Palette.accent
            let key: ThemeKey?
            if let colorKey = ColorKey(resolved), let accentKey = ColorKey(accent) {
                key = ThemeKey(color: colorKey, accent: accentKey, scale: scale)
            } else {
                key = nil
            }
            if let key, appliedThemeKey == key { return }
            line.backgroundColor = resolved.cgColor
            appliedThemeKey = key
            changed = true
        }
        guard changed else { return }
        glow.applyTheme(self)
        onApplyTheme?()
        needsLayout = true
    }

    func setHovered(_ hovered: Bool) { isHovered = hovered }

    /// Windows above this one that pass hover through: the catcher panels over pages
    /// (`DividerMouseCatchers`). They cover the band, so without them the hover reads as occluded.
    var hoverPassThroughWindows: () -> Set<Int> = { [] } {
        didSet { pointerHover?.passThroughWindows = hoverPassThroughWindows }
    }

    /// Recomputes the hover now (the catcher panels moved under a still pointer).
    func refreshHover() {
        refreshOverlayLock()
        pointerHover?.refresh()
    }

    // WindowOverlayLayer refreshes the handle when the modal opens or closes.
    // AppKit keeps the previous cursor rect even after the catcher panel goes away.
    private func refreshOverlayLock() {
        let blocked = window.flatMap { WindowOverlayHost.existingHost(for: $0) }?.blocksWholeWindow == true
        guard blocked != blockedByOverlay else { return }
        blockedByOverlay = blocked
        window?.invalidateCursorRects(for: self)
        updateLine()
    }

    /// Hidden with the sidebar under a still pointer: no exit comes.
    override func viewDidHide() {
        super.viewDidHide()
        pointerHover?.refresh()
    }

    /// Removed mid-drag: the release never arrives here, so the drag (and its band) ends now.
    override func viewWillMove(toSuperview newSuperview: NSView?) {
        super.viewWillMove(toSuperview: newSuperview)
        if newSuperview == nil { isDragging = false }
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        pointerHover?.refresh()
    }

    func refreshStyle() {
        updateLine()
        updateLineFrame()
    }

    private func updateLine() {
        // Hover and drag light it in every style, except in the rounded shell or while onboarding-locked.
        let locked = isLocked
        glow.set((CornerFlush.isShellActive || locked) ? .rest : (isDragging ? .dragging : isHovered ? .hovered : .rest))
        let target: Float = isLineVisible ? 1 : 0
        guard line.opacity != target else { return }
        Motion.sidebar.set(line, "opacity", to: target, fade: .hover)
    }

    /// A press here resizes the sidebar, also in the titlebar band: it never moves the window
    /// (`TitlebarDragPolicy`).
    override var mouseDownCanMoveWindow: Bool { false }

    /// The press that takes key back from a focused Chromium page (a child window) starts the
    /// drag, as on a pane divider; otherwise it only brought this window forward.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard !isLocked else { return }
        isDragging = true
        startX = event.locationInWindow.x
        onDrag?(.began)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging else { return }
        onDrag?(.changed(event.locationInWindow.x - startX))
    }

    /// Ends the drag early (it hid the sidebar); later drag events for
    /// this press are ignored.
    func endDrag() {
        isDragging = false
    }

    override func mouseUp(with event: NSEvent) {
        guard isDragging else { return }
        isDragging = false
        onDrag?(.ended)
    }
}
