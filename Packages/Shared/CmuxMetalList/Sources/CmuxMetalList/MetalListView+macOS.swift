// Pattern source: CmuxMetalTranscript/Sources/CmuxMetalTranscript/MetalTranscriptView+macOS.swift
// (feat-cmux-next-metal-transcript): CAMetalLayer-backed NSView, display link that runs only while something changes.
#if os(macOS)
import AppKit
import CmuxMetalListCore
import QuartzCore

/// The Mac host: an NSView backed by a CAMetalLayer, redrawn on the display's own link (120 Hz on ProMotion) only
/// while something changes or moves (an idle list costs no CPU). Wheel and trackpad scrolling with the system's
/// momentum and a rubber band, hover, clicks, a context menu per row, double click to rename (the host overlays a
/// native NSTextField on the row's text frame), drag to reorder with autoscroll, and VoiceOver (an element per
/// visible row, custom rotors over every row). It never takes focus on its own.
public final class MetalListView: NSView {
    public let surface: ListSurface
    public var engine: ListLayoutEngine { surface.engine }

    // MARK: Host callbacks

    /// A click on a row (`modifiers`: shift and command extend a selection; the host decides and calls
    /// `setSelection`).
    public var onSelect: ((_ rowID: String, _ modifiers: NSEvent.ModifierFlags) -> Void)?
    /// A click on a named region of a row (`ListDisplayBuilder.region`): a close button, a disclosure chevron.
    public var onRegion: ((_ rowID: String, _ region: String) -> Void)?
    /// The pointer moved onto another row or region (nil: off every row).
    public var onHover: ((_ rowID: String?, _ region: String?) -> Void)?
    /// A double click on a row that `onRenameRequest` did not take.
    public var onDoubleClick: ((_ rowID: String) -> Void)?
    /// A double click asks to rename: return true to start (then `beginRename` runs with the row's `"title"` frame).
    public var onRenameRequest: ((_ rowID: String) -> Bool)?
    /// Rename started: overlay a native NSTextField at `textFrame` (this view's coordinates) and call `endRename()`
    /// when it ends. The row's named text is hidden meanwhile.
    public var onRename: ((_ rowID: String, _ textFrame: CGRect) -> Void)?
    /// The menu for a right click (or control click) on a row; nil shows none.
    public var contextMenu: ((_ rowID: String, _ region: String?) -> NSMenu?)?
    /// A VoiceOver action (`ListRowAccessibility.actions`) on a row.
    public var onAccessibilityAction: ((_ rowID: String, _ action: String) -> Void)?
    /// Runs on every display-link tick before drawing (a bench drives scrolling and updates from it).
    public var onTick: ((CADisplayLink) -> Void)? { didSet { if onTick != nil { startLink() } } }
    /// Whether the view becomes first responder when the person clicks it (default false: the host owns focus).
    public var acceptsKeyFocus = false
    /// Whether a click in an inactive window acts at once (a sidebar's convention).
    public var clickThrough = true
    /// Points the pointer must travel before a press on a draggable row lifts it.
    public var dragThreshold: CGFloat = 4

    private let metalLayer = CAMetalLayer()
    private var link: CADisplayLink?
    private var idleTicks = 0
    /// The owner draws each due frame at the end of the run loop turn, with the turn's commit (`drawDueFrame`): the
    /// display link's tick only notes the frame due and its time. Off: the tick draws.
    public var drawsAtTurnEnd = false
    /// The target time of the tick that ran in this turn with a frame due, for the turn's draw.
    private var dueTickTime: CFTimeInterval?
    /// A tick in this turn left a frame due (motion) for the turn's draw.
    public var hasDueTick: Bool { dueTickTime != nil }
    /// Draws in AppKit's display pass too (`onDisplay`): each frame made due marks `displayPass` for display, so the
    /// owner can draw it inside the update cycle, after its layout and before it flushes the transaction. The pass runs
    /// on a plain layer-backed subview: AppKit reaches `updateLayer` through the layer's `display`, which the Metal
    /// layer does not forward (r22 on cmux19, display pass only: 0 frames drawn in the cycle of 2,060 ticks, and still 0
    /// of 1,913 with this view's redraw policy asking for the pass).
    public var displayDraws = false {
        didSet {
            guard displayDraws != oldValue else { return }
            if displayDraws {
                displayPass.onDisplay = { [weak self] in self?.onDisplay?() }
                addSubview(displayPass)
            } else {
                displayPass.removeFromSuperview()
            }
        }
    }
    /// Carries AppKit's display pass for this view (`displayDraws`): empty, 1 pt, draws nothing.
    let displayPass = ListDisplayPassView(frame: NSRect(x: 0, y: 0, width: 1, height: 1))
    /// Whether a frame made due waits for this cycle's display pass.
    public var displayPassPending: Bool { displayDraws && displayPass.needsDisplay }
    /// From AppKit's display pass while `displayDraws` (the owner draws its due frame).
    public var onDisplay: (() -> Void)?
    /// Each time a frame is made due (a change, a scroll, a tick in motion): the owner may arrange to draw it in the
    /// update cycle (`FrameScheduler.afterNextFrame`).
    public var onFrameMadeDue: (() -> Void)?
    private var tracking: NSTrackingArea?
    private var press: (rowID: String, region: String?, point: CGPoint)?
    private var hoverRegion: String?
    public private(set) var refreshInterval: CFTimeInterval = 1.0 / 120
    private var lastTick: CFTimeInterval = 0
    var accessibilityCache: [ListRowElement]?
    /// What VoiceOver calls the list ("Sidebar", "Workspaces").
    public var accessibilityListLabel = "List"

    /// Nil when the Mac has no Metal device. `pipelines`: the host's shader cache (`ListPipelineCache`), made once
    /// at launch and shared by its lists.
    public init?(presenter: ListRowPresenter, motion: ListMotion = .default,
                 pipelines: ListPipelineCache = ListPipelineCache()) {
        guard let surface = ListSurface(presenter: presenter, motion: motion,
                                        scale: NSScreen.main?.backingScaleFactor ?? 2,
                                        pipelines: pipelines) else { return nil }
        self.surface = surface
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        surface.symbolSource = macSymbolImage
        surface.configure(metalLayer)
        surface.onFrame = { [weak self] _ in self?.frameDrawn() }
        surface.onFrameDue = { [weak self] in self?.startLink() }
        engine.onNeedsDisplay = { [weak self] in self?.startLink() }
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override public func makeBackingLayer() -> CALayer { metalLayer }
    override public var isFlipped: Bool { true }
    override public var acceptsFirstResponder: Bool { acceptsKeyFocus }
    override public func acceptsFirstMouse(for event: NSEvent?) -> Bool { clickThrough }
    override public var isOpaque: Bool { surface.backgroundColor.map { $0.a >= 1 } ?? false }

    // MARK: Content

    public func apply(_ snapshot: ListSnapshot, animated: Bool) {
        touch()
        engine.apply(snapshot, animated: animated)
        startLink()
    }

    public func setSelection(_ ids: Set<String>, animated: Bool = true) {
        touch()
        engine.setSelection(ids, animated: animated)
        startLink()
    }

    @discardableResult
    public func scrollToRow(_ id: String, position: ListLayoutEngine.ScrollPosition = .nearest, animated: Bool = true) -> Bool {
        touch()
        let found = engine.scrollToRow(id, position: position, animated: animated)
        startLink()
        return found
    }

    public func setImage(_ image: CGImage?, forKey key: String) {
        surface.setImage(image, forKey: key)
        startLink()
    }

    /// Host colours or fonts changed (an accent, a density): every row lays out again.
    public func invalidateRows(hostVariant: Int? = nil) {
        if let hostVariant {
            var appearance = engine.appearance
            appearance.hostVariant = hostVariant
            engine.setAppearance(appearance)
        } else {
            engine.invalidateAllRows()
        }
        startLink()
    }

    /// Moves the engine's clock to now before a change, so animations start from what is on screen.
    private func touch() { engine.advance(to: CACurrentMediaTime()) }

    // MARK: Rename

    /// Starts renaming `rowID`: the row lays out with `.renaming`, its `"title"` text hides, and `onRename` gets
    /// the title's frame to overlay a text field. Returns false when the row is not on screen or has no title.
    @discardableResult
    public func beginRename(_ rowID: String, textName: String = "title") -> Bool {
        guard let frame = engine.textFrame(textName, ofRow: rowID) else { return false }
        engine.setRenaming(rowID)
        engine.setHidden(tags: [], names: [textName], forRow: rowID)
        startLink()
        onRename?(rowID, frame)
        return true
    }

    public func endRename() {
        guard let id = engine.renamingID else { return }
        engine.setHidden(tags: [], names: [], forRow: id)
        engine.setRenaming(nil)
        startLink()
    }

    /// Where a row's named text is now, in this view's coordinates (to keep an overlay on it while rows move).
    public func textFrame(_ name: String = "title", ofRow id: String) -> CGRect? { engine.textFrame(name, ofRow: id) }

    // MARK: Frame loop

    public func setNeedsRedraw() {
        engine.setNeedsDisplay()
        startLink()
    }

    func startLink() {
        resumeLink()
        frameMadeDue()
    }

    /// Keeps the frame loop running without making a frame due: a frame just drawn (from the display pass, which must
    /// not mark the view for display again inside itself).
    private func resumeLink() {
        if link == nil, window != nil {
            let link = displayLink(target: self, selector: #selector(tick(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
            self.link = link
        }
        link?.isPaused = false
        idleTicks = 0
    }

    private func frameMadeDue() {
        if displayDraws { displayPass.needsDisplay = true }
        onFrameMadeDue?()
    }

    @objc private func tick(_ link: CADisplayLink) {
        refreshInterval = link.targetTimestamp - link.timestamp
        let dt = lastTick > 0 ? min(0.05, link.targetTimestamp - lastTick) : refreshInterval
        lastTick = link.targetTimestamp
        onTick?(link)
        if engine.isDragging { engine.autoscroll(frameSeconds: dt) }
        let drew: Bool
        if drawsAtTurnEnd, surface.presentsWithTransaction, !surface.rendersOffMain {
            // The turn's end draws it, after whatever else this turn moves (a scroll, the list's views).
            drew = surface.wantsFrame
            if drew {
                dueTickTime = link.targetTimestamp
                frameMadeDue()
            }
        } else {
            drew = surface.drawIfNeeded(layer: metalLayer, now: link.targetTimestamp)
        }
        if drew {
            idleTicks = 0
        } else {
            idleTicks += 1
            // Nothing changed for a few frames: stop waking up. A tick handler (the bench) needs every frame.
            if idleTicks > 4, onTick == nil {
                link.isPaused = true
                lastTick = 0
            }
        }
    }

    /// Draws the frame due now and presents it with this turn's commit (`drawsAtTurnEnd`): one frame per turn, at the
    /// turn's last scroll offset, so the rows reach the screen in the same update as the views the turn moved. Its time
    /// is the target time of the tick that ran in this turn, else now. `waitsForDrawable`: the turn moved views that
    /// show beside the rows, so a frame left for the next tick would show them apart (r20 n5000 over-list fling on
    /// cmux23: the views about 100 pt from the rows); it takes the next drawable whatever the gate says.
    @discardableResult
    public func drawDueFrame(waitsForDrawable: Bool) -> Bool {
        let now = dueTickTime ?? max(engine.now, CACurrentMediaTime())
        dueTickTime = nil
        resumeLink()
        // The next frame's hook stays armed whichever display link fires first in a cycle; the display pass is not
        // marked again from inside itself.
        onFrameMadeDue?()
        return surface.drawIfNeeded(layer: metalLayer, now: now, waitsForDrawable: waitsForDrawable)
    }

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(windowKeyChanged),
                                                   name: NSWindow.didBecomeKeyNotification, object: window)
            NotificationCenter.default.addObserver(self, selector: #selector(windowKeyChanged),
                                                   name: NSWindow.didResignKeyNotification, object: window)
            engine.isInactive = !window.isKeyWindow
            updateScale()
            setNeedsRedraw()
        } else {
            link?.invalidate()
            link = nil
        }
    }

    @objc private func windowKeyChanged() {
        engine.isInactive = !(window?.isKeyWindow ?? false)
        startLink()
    }

    override public func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateScale()
    }

    private func updateScale() {
        let scale = window?.backingScaleFactor ?? 2
        metalLayer.contentsScale = scale
        surface.setScale(scale)
        resizeDrawable(bounds.size)
    }

    override public func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        resizeDrawable(newSize)
        // A live resize draws in the same pass, so the list never shows a stretched frame.
        if inLiveResize { surface.drawIfNeeded(layer: metalLayer, now: max(engine.now, CACurrentMediaTime()), synchronously: true) }
    }

    private func resizeDrawable(_ size: CGSize) {
        let scale = metalLayer.contentsScale
        metalLayer.drawableSize = CGSize(width: max(1, size.width * scale), height: max(1, size.height * scale))
        engine.setViewport(width: size.width, height: Double(size.height), scale: scale)
        setNeedsRedraw()
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func updateAppearance() {
        var appearance = engine.appearance
        let match = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua,
                                                         .accessibilityHighContrastDarkAqua])
        appearance.isDark = match == .darkAqua || match == .accessibilityHighContrastDarkAqua
        appearance.increasedContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        engine.setAppearance(appearance)
        startLink()
    }

    private func frameDrawn() {
        accessibilityCache = nil
        if let id = engine.renamingID, let frame = engine.textFrame("title", ofRow: id) { renameFrameMoved?(id, frame) }
    }

    /// The renamed row's title moved (rows animating): the host moves its field with it.
    public var renameFrameMoved: ((_ rowID: String, _ textFrame: CGRect) -> Void)?

    // MARK: Pointer

    private func point(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }

    override public func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeInActiveApp,
                                                          .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override public func mouseMoved(with event: NSEvent) { updateHover(at: point(event)) }
    override public func mouseEntered(with event: NSEvent) { updateHover(at: point(event)) }
    override public func mouseExited(with event: NSEvent) { updateHover(at: nil) }

    private func updateHover(at point: CGPoint?) {
        guard !engine.isDragging else { return }
        let row = point.flatMap { engine.row(at: $0) }
        let region = point.flatMap { engine.region(at: $0)?.region.name }
        guard row?.id != engine.hoveredID || region != hoverRegion else { return }
        touch()
        hoverRegion = region
        engine.setHovered(row?.id)
        onHover?(row?.id, region)
        startLink()
    }

    /// Wheel and trackpad with the system's momentum. A line-based wheel moves 16 points a line.
    override public func scrollWheel(with event: NSEvent) {
        touch()
        let precise = event.hasPreciseScrollingDeltas
        let delta = -Double(precise ? event.scrollingDeltaY : event.scrollingDeltaY * 16)
        let phase: ListScrollPhase
        if !precise {
            phase = .wheel
        } else if event.momentumPhase.contains(.ended) || event.phase.contains(.ended)
                    || event.phase.contains(.cancelled) || event.momentumPhase.contains(.cancelled) {
            phase = .ended
        } else if event.momentumPhase != [] {
            phase = .momentum
        } else {
            phase = .gesture
        }
        if phase == .ended {
            if delta != 0 { engine.scroll(by: delta, phase: .gesture) }
            engine.scroll(by: 0, phase: .ended)
        } else {
            engine.scroll(by: delta, phase: phase)
        }
        if let pointer = engine.dragPointer { engine.moveDrag(to: pointer) }
        updateHover(at: window.map { convert($0.mouseLocationOutsideOfEventStream, from: nil) })
        startLink()
    }

    override public func mouseDown(with event: NSEvent) {
        if acceptsKeyFocus { window?.makeFirstResponder(self) }
        let point = point(event)
        guard let row = engine.row(at: point) else { press = nil; return }
        touch()
        let region = engine.region(at: point)?.region.name
        press = (row.id, region, point)
        if event.clickCount == 2, region == nil {
            press = nil
            if onRenameRequest?(row.id) == true { beginRename(row.id) } else { onDoubleClick?(row.id) }
            return
        }
        engine.setPressed(row.id)
        startLink()
    }

    override public func mouseDragged(with event: NSEvent) {
        let point = point(event)
        if engine.isDragging {
            engine.moveDrag(to: point)
            startLink()
            return
        }
        guard let press, press.region == nil, hypot(point.x - press.point.x, point.y - press.point.y) >= dragThreshold
        else { return }
        touch()
        engine.setPressed(nil)
        engine.setHovered(nil)
        if engine.beginDrag(rowID: press.rowID, at: press.point) { engine.moveDrag(to: point) }
        self.press = nil
        startLink()
    }

    override public func mouseUp(with event: NSEvent) {
        let point = point(event)
        touch()
        defer { press = nil; startLink() }
        if engine.isDragging {
            engine.endDrag(drop: true)
            updateHover(at: point)
            return
        }
        engine.setPressed(nil)
        guard let press, let row = engine.row(at: point), row.id == press.rowID else { return }
        let region = engine.region(at: point)?.region.name
        if let region, region == press.region {
            onRegion?(row.id, region)
        } else if press.region == nil {
            onSelect?(row.id, event.modifierFlags)
        }
    }

    /// Ends a drag without dropping (Escape, the host's own reason).
    public func cancelDrag() {
        touch()
        engine.endDrag(drop: false)
        startLink()
    }

    override public func menu(for event: NSEvent) -> NSMenu? {
        let point = point(event)
        guard let row = engine.row(at: point) else { return nil }
        return contextMenu?(row.id, engine.region(at: point)?.region.name)
    }
}

/// An SF Symbol (or asset) as a mask at its own size for a point size, weight and scale.
func macSymbolImage(_ symbol: ListSymbol, _ scale: CGFloat) -> CGImage? {
    let weight = NSFont.Weight(rawValue: symbol.weight)
    let imageScale: NSImage.SymbolScale = symbol.scale == 0 ? .small : symbol.scale == 2 ? .large : .medium
    let configuration = NSImage.SymbolConfiguration(pointSize: symbol.pointSize, weight: weight, scale: imageScale)
    guard let image = NSImage(systemSymbolName: symbol.name, accessibilityDescription: nil)?
        .withSymbolConfiguration(configuration) ?? NSImage(named: symbol.name) else { return nil }
    let size = image.size
    let width = Int(ceil(size.width * scale)), height = Int(ceil(size.height * scale))
    guard width > 0, height > 0,
          let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: ListGlyphAtlas.sRGB,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                      | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
    let graphics = NSGraphicsContext(cgContext: context, flipped: false)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = graphics
    context.scaleBy(x: scale, y: scale)
    image.draw(in: CGRect(origin: .zero, size: size), from: .zero, operation: .sourceOver, fraction: 1)
    NSGraphicsContext.restoreGraphicsState()
    return context.makeImage()
}

/// A view that only carries AppKit's display pass for a Metal list (`MetalListView.displayDraws`): its layer is a plain
/// one, whose `display` reaches `updateLayer`, and it draws nothing into it. It takes no clicks and is no accessibility
/// element.
final class ListDisplayPassView: NSView {
    var onDisplay: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { onDisplay?() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
#endif
