#if os(macOS)
import AppKit
import CmuxMetalTranscriptCore
import QuartzCore

/// The Mac host: an NSView backed by a CAMetalLayer, redrawn on the display's own link (120 Hz on ProMotion) and
/// only while something changes. Wheel and trackpad scrolling (with the system's momentum), selection as a web
/// page does it (MetalTranscriptView+macOSInput.swift), links, and a VoiceOver element per visible item.
public final class MetalTranscriptNSView: NSView {
    public let surface: TranscriptSurface
    public var onOpenLink: ((URL) -> Void)?
    /// A control in the transcript was pressed and released on (item id, action): the host runs the action the web
    /// pane runs for it.
    public var onControl: ((_ itemID: String, _ action: String) -> Void)?
    /// A right click at a point of the view, on what it says (nil: on no row): true when the host opens a menu of its own.
    public var onMenu: ((TranscriptPointed?, NSPoint) -> Bool)?
    /// When the last control-click whose menu the host took was made: no press of its own.
    var menuTaken: TimeInterval?
    /// What the reader did with a comment on a reply's words, for the host that keeps them (MetalTranscriptView+macOSNotes.swift).
    public var onNote: ((TranscriptNoteEvent) -> Void)?
    /// What of a comment the press began on.
    var pressedNote: NoteTarget?
    /// Where the control pressed last is, in the transcript's points, for a menu the host opens at it.
    public private(set) var controlFrame: CGRect?
    /// A key the transcript has no use for, while it has the keyboard: true when the host took it.
    public var onKey: ((NSEvent) -> Bool)?
    /// A paste (its action and sender) while the transcript has the keyboard: the host's composer takes it, as a page's does.
    public var onPaste: ((Selector, Any?) -> Void)?
    /// The pointer over the transcript, as it moves, presses and scrolls.
    public var onPointer: ((TranscriptPointer) -> Void)?
    private let metalLayer = CAMetalLayer()
    private var link: CADisplayLink?
    private var idleTicks = 0
    /// One wake at the next time a drawn block's words go stale (a message's age), and when (ms since 1970).
    private var wordsWake: (timer: Timer, at: Double)?
    // Pointer state (MetalTranscriptView+macOSInput.swift).
    var mouseDownPoint: CGPoint?
    /// Where the pointer is during a selection drag, in view coordinates (the display link autoscrolls from it).
    var dragPointer: CGPoint?
    /// A press that landed inside the selection: a drag carries the text out, a click clears the selection.
    var pressedInsideSelection = false
    /// The control a press began on: it fires only if the release is on it too, as a web button does.
    var pressedControl: TranscriptControlRef?
    var pointerTracking: NSTrackingArea?
    /// Where the pointer last was over the view (nil once it left): hover is read again there after an edit.
    var pointer: CGPoint?
    /// What the wheel gesture in progress scrolls, picked where it began (nil: not picked yet).
    var wheelTarget: WheelTarget?
    private var accessibilityCache: [NSAccessibilityElement] = []
    /// Where what lies under the view shows (MetalTranscriptView+macOSOpenings.swift).
    public var openings: [Opening] = [] {
        didSet { if openings != oldValue { cutOpenings() } }
    }

    /// `icons`: draws the host's own by name, at a size in points and a scale; nil for a name that is not one (an SF Symbol's).
    public init?(metrics: TranscriptMetrics = .mac, presenter: TranscriptPresenter = DefaultTranscriptPresenter(),
                 icons: @escaping (_ name: String, _ size: CGSize, _ scale: CGFloat) -> CGImage? = { _, _, _ in nil }) {
        guard let surface = TranscriptSurface(metrics: metrics, scale: NSScreen.main?.backingScaleFactor ?? 2,
                                              presenter: presenter) else {
            return nil
        }
        self.surface = surface
        surface.renderer.atlas.iconSource = { [icons] name, size, scale in icons(name, size, scale) ?? symbolImage(name, size, scale) }
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        surface.configure(metalLayer)
        surface.onFrame = { [weak self] in self?.accessibilityCache = [] }
        surface.onStale = surface.onFrame
        // Background layout can land after the link paused (idle) and move the viewport (following the bottom,
        // keeping the anchor): wake the link to draw it, as the phone view does.
        let landed = surface.viewport.onBackgroundLayout
        surface.viewport.onBackgroundLayout = { [weak self] in
            landed?()
            self?.startLink()
        }
        updatePalette()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override public func makeBackingLayer() -> CALayer { metalLayer }
    override public var isFlipped: Bool { true }
    override public var acceptsFirstResponder: Bool { true }
    override public var isOpaque: Bool { openings.isEmpty }

    // MARK: Zoom

    /// View points per point of the transcript (a page's zoom): text is laid out in the page's own pixels and drawn this much
    /// larger, its glyphs made at that size.
    public var zoom: CGFloat {
        get { surface.viewport.zoom }
        set {
            guard newValue != surface.viewport.zoom, newValue > 0 else { return }
            surface.viewport.zoom = newValue
            fit()
        }
    }

    /// `point` of the view, in the transcript's own points.
    public func inPage(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x / zoom, y: point.y / zoom) }
    func inView(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x * zoom, y: point.y * zoom) }
    /// A rect of the transcript, in the view's coordinates.
    public func inView(_ rect: CGRect) -> CGRect { rect.applying(CGAffineTransform(scaleX: zoom, y: zoom)) }
    /// A rect of the transcript in the view's coordinates turned upright, as VoiceOver's frames are.
    private func upright(_ rect: CGRect) -> NSRect {
        NSRect(x: rect.minX * zoom, y: bounds.height - rect.maxY * zoom, width: rect.width * zoom, height: rect.height * zoom)
    }

    /// Lays the transcript out for the view's size at its zoom.
    private func fit() {
        surface.resize(width: bounds.width / zoom, height: bounds.height / zoom)
        setNeedsRedraw()
    }

    // MARK: Frame loop

    /// Marks the transcript changed and wakes the display link.
    public func setNeedsRedraw() {
        surface.setNeedsDraw()
        startLink()
    }

    func startLink() {
        if link == nil, window != nil {
            let link = displayLink(target: self, selector: #selector(tick(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
            self.link = link
        }
        link?.isPaused = false
        idleTicks = 0
    }

    @objc private func tick(_ link: CADisplayLink) {
        refreshInterval = link.targetTimestamp - link.timestamp
        onTick?(link)
        if let pointer = dragPointer { surface.autoscroll(pointer: pointer, frameSeconds: link.targetTimestamp - link.timestamp) }
        if surface.drawIfNeeded(layer: metalLayer, showsIndicator: true) {
            idleTicks = 0
            if let pointer { hoverNote(at: pointer) }
            wakeForWords()
        } else {
            idleTicks += 1
            // Nothing changed for a few frames: stop waking up (an idle transcript costs no CPU).
            // A tick handler (the bench) still needs every frame, drawn or not.
            // So does a tooltip on its way.
            if idleTicks > 4, onTick == nil, !surface.tips.isWaiting { link.isPaused = true }
        }
    }

    /// Draws again when a drawn block's words go stale (``TranscriptViewport/nextChange``: a message's age), as the
    /// page's label clock wakes at the next minute a label's words change. One timer, moved when that time moves.
    private func wakeForWords() {
        let next = surface.viewport.nextChange.flatMap { $0.isFinite ? $0 : nil }
        guard next != wordsWake?.at else { return }
        wordsWake?.timer.invalidate()
        wordsWake = nil
        guard let next else { return }
        // It holds the view until it fires or the view leaves its window (``viewDidMoveToWindow()``).
        let timer = Timer(fireAt: Date(timeIntervalSince1970: next / 1000), interval: 0, target: self,
                          selector: #selector(wordsWent), userInfo: nil, repeats: false)
        RunLoop.main.add(timer, forMode: .common)
        wordsWake = (timer, next)
    }

    @objc private func wordsWent() {
        wordsWake = nil
        setNeedsRedraw()
    }

    /// The display's refresh interval as of the last tick (the bench reads it).
    public private(set) var refreshInterval: CFTimeInterval = 1.0 / 120
    /// Called on every display-link tick before drawing (the bench drives scrolling and streaming from it).
    public var onTick: ((CADisplayLink) -> Void)? {
        didSet { if onTick != nil { startLink() } }
    }

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            link?.invalidate()
            link = nil
            wordsWake?.timer.invalidate()
            wordsWake = nil
        } else {
            updateScale()
            setNeedsRedraw()
        }
    }

    override public func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateScale()
    }

    private func updateScale() {
        let scale = window?.backingScaleFactor ?? 2
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        setNeedsRedraw()
    }

    override public func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        let scale = metalLayer.contentsScale
        metalLayer.drawableSize = CGSize(width: max(1, newSize.width * scale), height: max(1, newSize.height * scale))
        surface.resize(width: newSize.width / zoom, height: newSize.height / zoom)
        if !openings.isEmpty { cutOpenings() }
        setNeedsRedraw()
        // A live resize draws in the same pass, so the transcript never shows a stretched frame.
        if inLiveResize { surface.drawIfNeeded(layer: metalLayer, showsIndicator: false) }
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updatePalette()
    }

    /// Runs before the palette is rebuilt for a new appearance: the host updates what the presenter's palette reads
    /// (its theme's selection colour).
    public var willUpdatePalette: (() -> Void)?

    /// Rebuilds the palette after the presenter's colours changed.
    public func refreshPalette() { updatePalette() }

    private func updatePalette() {
        willUpdatePalette?()
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        surface.setDark(dark)
        setNeedsRedraw()
    }

    // MARK: Content (pass-throughs that also wake the frame loop)

    public func setItems(_ items: [TranscriptItem]) { surface.setItems(items); setNeedsRedraw() }
    public func append(_ items: [TranscriptItem]) { surface.append(items); setNeedsRedraw() }
    public func appendText(_ text: [UInt8]) { surface.appendText(text); setNeedsRedraw() }
    public func replaceItem(at index: Int, with item: TranscriptItem) {
        surface.replaceItem(at: index, with: item)
        rehover()
    }

    /// Replaces items `range` with `items` (``TranscriptSurface/splice(_:with:)``), and adds text to any item's end.
    public func splice(_ range: Range<Int>, with items: [TranscriptItem]) {
        surface.splice(range, with: items)
        rehover()
    }
    public func appendText(_ text: [UInt8], toItem index: Int) { surface.appendText(text, toItem: index); setNeedsRedraw() }
    public func replaceLeaves(ofItem index: Int, _ range: Range<Int>, with new: RichText) {
        surface.replaceLeaves(ofItem: index, range, with: new)
        rehover()
    }

    /// Colours the code card at `place` of item `index`, or its patch (nil), as its host read it.
    public func setInk(_ ink: CodeInk, ofItem index: Int, card place: String?) {
        surface.document.setInk(ink, item: index, card: place)
        setNeedsRedraw()
    }

    /// Runs the control `ref` as a click on it does.
    public func press(_ ref: TranscriptControlRef) {
        guard let (itemID, control) = surface.document.control(ref), !control.isOff, !control.isStill else { return }
        surface.viewport.pressed = (itemID, control.action)
        if control.swaps {
            surface.swapped = itemID
            surface.hover(at: pointer)
        }
        controlFrame = surface.viewport.frame(of: ref)
        onControl?(itemID, control.action)
    }

    /// The button `action` of item `id` did what it says: a check and `word` for a moment.
    public func did(_ action: String, ofItem id: String, saying word: String = "Copied") {
        surface.viewport.did(action, ofItem: id, saying: word)
        setNeedsRedraw()
    }

    /// Runs `edit`, the reader's press on item `id`'s disclosure, keeping that row or the control where it is on screen
    /// (``TranscriptViewport/keeping(itemID:inRowOf:_:)``). `row`: the first item of the transcript row it is in.
    public func keepingItem(_ id: String?, inRowOf row: String? = nil, _ edit: () -> Void) {
        surface.viewport.keeping(itemID: id, inRowOf: row, edit)
        rehover()
    }

    /// An edit dropped the hovered control (its block indices moved) and may have moved the rows; the pointer is
    /// still on one, which keeps its hover look (a Details line it just opened stays lit, as the page's `:hover`).
    private func rehover() {
        if let pointer, pressedControl == nil {
            // The row under it is on screen, so laid out for the next frame anyway (at or below the anchor: no jump).
            if let hit = surface.viewport.hit(pointer) { _ = surface.document.laidBlock(hit.index) }
            surface.hoveredControl = surface.viewport.control(at: pointer)
            surface.hover(at: pointer)
        }
        setNeedsRedraw()
    }

    /// Marks what Find looks for and shows its current match (``TranscriptSurface/setFind(_:)``).
    public func setFind(_ find: TranscriptFind?) { surface.setFind(find); setNeedsRedraw() }

    /// Brings items `row` into view (``TranscriptViewport/show(row:)``).
    public func show(row: ClosedRange<Int>) { surface.viewport.show(row: row); surface.needsDraw = true; setNeedsRedraw() }

    /// Puts the top of item `item` `under` points below the view's (``TranscriptViewport/show(item:under:ride:now:)``), over a `ride` unless
    /// the reader wants less motion. `flash`: the prompt's bubble lights up for a moment.
    public func show(item: Int, under: Double, ride: RowRide?, flash: Bool, lights: Int? = nil) {
        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        surface.show(item: item, under: under, ride: still ? nil : ride, flash: flash && !still, lights: lights)
        setNeedsRedraw()
    }

    /// The reader's wheel or key over something the host draws beside the transcript. `notch`: of a mouse's wheel, which is eased.
    public func scroll(by delta: Double, notch: Bool) {
        if notch { surface.scroll(byNotch: delta, still: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) } else { surface.scroll(by: delta) }
        setNeedsRedraw()
    }

    public func scrollToBottom() { surface.viewport.scrollToBottom(); setNeedsRedraw() }

    /// Jump to latest: a glide to the chat's end, or at once under Reduce Motion.
    public func rideToEnd() {
        surface.viewport.rideToEnd(still: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        setNeedsRedraw()
    }

    /// Shows note `number` of item `id` (its number was clicked): a glide, or at once under Reduce Motion.
    public func scrollToNote(_ number: String, inItem id: String) {
        surface.viewport.reveal(note: number, inItem: id, still: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        setNeedsRedraw()
    }

    // Input (pointer, selection, menus, Look Up, Services): MetalTranscriptView+macOSInput.swift.

    // MARK: Accessibility

    override public func isAccessibilityElement() -> Bool { true }
    override public func accessibilityRole() -> NSAccessibility.Role? { .list }
    override public func accessibilityLabel() -> String? { "Transcript" }

    override public func accessibilityChildren() -> [Any]? {
        if accessibilityCache.isEmpty {
            accessibilityCache = surface.accessibilityItems(width: bounds.width / zoom).map { item in
                let element = NSAccessibilityElement()
                element.setAccessibilityRole(.staticText)
                element.setAccessibilityLabel(item.label)
                element.setAccessibilityParent(self)
                element.setAccessibilityValue(item.label)
                element.setAccessibilityFrameInParentSpace(upright(item.frame))
                return element
            }
            // Each visible control is a button VoiceOver can press: the same action as a click. One with no words is
            // part of its row's button (a group head's mark), not a button of its own.
            for visible in surface.lastVisible {
                for (index, control) in visible.block.controls.enumerated() where !control.label.isEmpty {
                    let ref = TranscriptControlRef(block: visible.index, index: index)
                    let element = TranscriptControlElement()
                    element.setAccessibilityRole(.button)
                    element.setAccessibilityLabel(surface.viewport.done(control, of: visible.index) ?? control.label)
                    if !control.help.isEmpty { element.setAccessibilityHelp(control.help) }
                    element.isOff = control.isOff
                    element.setAccessibilityParent(self)
                    let place = control.rect.offsetBy(dx: 0, dy: CGFloat(visible.y))
                    guard let frame = visible.shown(place) else { continue }
                    element.setAccessibilityFrameInParentSpace(upright(frame))
                    element.press = { [weak self] in self?.press(ref) }
                    accessibilityCache.append(element)
                }
                // Each visible link is a link VoiceOver can follow, as the web pane's anchors are.
                let laid = visible.block
                for (range, link) in laid.linkRanges where laid.links.indices.contains(link) {
                    guard let url = URL(string: laid.links[link]) else { continue }
                    let rects = laid.selectionRects(range.location, NSMaxRange(range), contentWidth: bounds.width / zoom)
                    guard let first = rects.first else { continue }
                    var place = rects.dropFirst().reduce(first) { $0.union($1) }
                    // One scrolled out of its table is still a link, at the edge it lies past.
                    if let box = laid.sideways?.rect, let look = visible.sideways {
                        let left = min(max(place.minX - look.offset, box.minX), box.maxX - 1)
                        let right = min(max(place.maxX - look.offset, left + 1), box.maxX)
                        place = CGRect(x: left, y: place.minY, width: right - left, height: place.height)
                    }
                    guard let frame = visible.shown(place.offsetBy(dx: 0, dy: CGFloat(visible.y))) else { continue }
                    let element = TranscriptControlElement()
                    element.setAccessibilityRole(.link)
                    element.setAccessibilityLabel(InlineRoom.words((laid.text as NSString).substring(with: range)))
                    element.setAccessibilityURL(url)
                    element.setAccessibilityParent(self)
                    element.setAccessibilityFrameInParentSpace(upright(frame))
                    element.press = { [weak self] in self?.open(url) }
                    accessibilityCache.append(element)
                }
            }
            for (target, label, frame) in surface.noteButtons {
                let element = TranscriptControlElement()
                element.setAccessibilityRole(.button)
                element.setAccessibilityLabel(label)
                element.setAccessibilityParent(self)
                element.setAccessibilityFrameInParentSpace(upright(frame))
                element.press = { [weak self] in self?.press(target) }
                accessibilityCache.append(element)
            }
        }
        return accessibilityCache
    }
}

/// A transcript control or link as VoiceOver sees it: pressing it runs the control's action or opens the link.
private final class TranscriptControlElement: NSAccessibilityElement {
    var press: (() -> Void)?
    var isOff = false
    /// Answers AXEnabled, or computer-use drivers do not index the element and cannot press it
    /// (AccessibilityEnabledRuntimeTests).
    override func isAccessibilityEnabled() -> Bool { !isOff }
    override func accessibilityPerformPress() -> Bool {
        guard let press, !isOff else { return false }
        press()
        return true
    }
}

/// An SF Symbol (or asset) as a mask image at a size in points, for the atlas.
private func symbolImage(_ name: String, _ size: CGSize, _ scale: CGFloat) -> CGImage? {
    let configuration = NSImage.SymbolConfiguration(pointSize: size.height * 0.9, weight: .regular)
    guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
        .withSymbolConfiguration(configuration) ?? NSImage(named: name) else { return nil }
    let pixels = CGSize(width: ceil(size.width * scale), height: ceil(size.height * scale))
    var rect = CGRect(origin: .zero, size: pixels)
    guard let context = CGContext(data: nil, width: Int(pixels.width), height: Int(pixels.height), bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                      | CGBitmapInfo.byteOrder32Little.rawValue),
          let image = symbol.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return nil }
    let aspect = CGFloat(image.width) / max(1, CGFloat(image.height))
    var drawn = CGSize(width: pixels.height * aspect, height: pixels.height)
    if drawn.width > pixels.width { drawn = CGSize(width: pixels.width, height: pixels.width / aspect) }
    context.draw(image, in: CGRect(x: (pixels.width - drawn.width) / 2, y: (pixels.height - drawn.height) / 2,
                                   width: drawn.width, height: drawn.height))
    return context.makeImage()
}
#endif
