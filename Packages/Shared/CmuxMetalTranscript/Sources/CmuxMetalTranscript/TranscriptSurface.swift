import CmuxMetalTranscriptCore
import CoreGraphics
import Foundation
import QuartzCore

/// What the Mac and phone views share: the document, the reader's viewport, the renderer, the selection, and the
/// redraw bookkeeping. The views only turn platform events into calls on this.
public final class TranscriptSurface {
    public let document: TranscriptDocument
    public let viewport: TranscriptViewport
    let renderer: TranscriptRenderer
    let finder: TranscriptFinder
    /// The comments on its replies' words (TranscriptSurface+Notes.swift).
    public let notes: NoteBoard
    /// What comes up as the pointer rests on something.
    public let tips: TipBoard
    /// The prompt the reader jumped to last, while its bubble is lit (TranscriptSurface+Landing.swift).
    var landing: Landing?
    /// The selection is not on its way to another: the button was let go, or a key made it.
    public internal(set) var selectionRests = false { didSet { if selectionRests != oldValue { needsDraw = true } } }
    /// The current match's way into view (TranscriptSurface+Find.swift).
    var seeking: FindSeek?
    public var selection: TranscriptSelection? { didSet { needsDraw = true } }
    /// The control under the pointer, and whether the press is on it (TranscriptControls.swift).
    public var hoveredControl: TranscriptControlRef? { didSet { if hoveredControl != oldValue { needsDraw = true } } }
    /// The link under the pointer.
    public var hoveredLink: TranscriptLinkRef? { didSet { if hoveredLink != oldValue { needsDraw = true } } }
    /// The words there that a card says more of.
    var hoveredWords: TranscriptLinkRef? { didSet { if hoveredWords != oldValue { needsDraw = true } } }
    /// The item under the pointer.
    public var hoveredItem: Int? { didSet { if hoveredItem != oldValue { needsDraw = true } } }
    /// The code card under the pointer (its lines' blocks).
    private(set) var hoveredCard: Range<Int>? { didSet { if hoveredCard != oldValue { needsDraw = true } } }

    /// What the pointer brings out, on its way in and out.
    var reveal = HoverReveal()

    /// The pointer is at `point` now (nil: off the transcript).
    func hover(at point: CGPoint?, now: Double = CACurrentMediaTime()) {
        hoveredItem = point.flatMap { viewport.item(at: $0) }
        hoveredLink = point.flatMap { viewport.linkRef(at: $0) }
        hoveredWords = point.flatMap { viewport.words(at: $0) }
        hoveredCard = point.flatMap { viewport.card(at: $0) }
        let on = point.flatMap { viewport.control(at: $0) }, button = on.flatMap { document.control($0) }
        let alone = button?.control.isAlone == true ? hoveredItem : nil
        var places = (hoveredItem.map { document.presenter.revealed(by: $0, in: document.items) } ?? []).filter { $0 != alone }
            .map { document.place(ofItem: $0) }
        if let hoveredCard { places.append(document.place(ofCard: hoveredCard)) }
        if let message = point.flatMap({ viewport.messageCard(at: $0) }) { places.append(document.place(ofCard: message)) }
        if let on, let button, button.control.swaps {
            if swapped != button.itemID { places.append(document.place(ofSwapIn: on.block)) }
        } else if on.map({ document.laidBlock($0.block).block.controls.contains(where: \.swaps) }) != true {
            // A button over that one (a card's Undo) is on it still.
            swapped = nil
        }
        reveal.point(on: places, elsewhere: hoveredItem != nil, now: now)
        if reveal.isMoving(now) { needsDraw = true }
    }
    /// The row whose button that swaps its words was pressed, with the pointer still on it.
    var swapped: String?
    public var controlPressed = false { didSet { if controlPressed != oldValue { needsDraw = true } } }
    public internal(set) var needsDraw = true
    /// Visible items as of the last frame (VoiceOver).
    public private(set) var lastVisible: [TranscriptViewport.VisibleBlock] = []
    /// When the reader last scrolled (the scroll indicator shows for a moment after).
    var lastScroll: CFTimeInterval = 0
    /// Set while a bench or a gesture moves the transcript, so frame statistics count presented frames.
    public var inMotion = false
    public var stats: FrameStats { renderer.stats }
    public var onFrame: (() -> Void)?
    /// Runs when the document changed under the last frame (``visibleChanged()``), before the next is drawn.
    public var onStale: (() -> Void)?
    /// How far past an edge the phone's scroll view is (its rubber band): the frame draws shifted by it.
    public var overscroll: Double = 0 { didSet { if overscroll != oldValue { needsDraw = true } } }

    public init?(metrics: TranscriptMetrics, scale: CGFloat,
                 presenter: TranscriptPresenter = DefaultTranscriptPresenter(), fonts: TranscriptFonts? = nil) {
        let fonts = fonts ?? TranscriptFonts(metrics: metrics)
        guard let renderer = TranscriptRenderer(fonts: fonts, scale: scale) else { return nil }
        self.renderer = renderer
        document = TranscriptDocument(metrics: metrics, fonts: fonts, presenter: presenter)
        renderer.palette = presenter.palette(dark: false)
        viewport = TranscriptViewport(document: document)
        finder = TranscriptFinder(document: document)
        notes = NoteBoard(viewport: viewport)
        tips = TipBoard(viewport: viewport)
        viewport.onBackgroundLayout = { [weak self] in self?.setNeedsDraw() }
        viewport.onPictures = { [weak self] in self?.askPictures($0) }
    }

    public func setNeedsDraw() { needsDraw = true }

    public var palette: TranscriptPalette {
        get { renderer.palette }
        set { renderer.palette = newValue; needsDraw = true }
    }

    /// The presenter's palette for an appearance.
    public func setDark(_ dark: Bool) { palette = document.presenter.palette(dark: dark) }

    // MARK: Content

    public func setItems(_ items: [TranscriptItem]) {
        document.setItems(items)
        hoveredControl = nil
        hover(at: nil)
        reveal = HoverReveal()
        controlPressed = false
        selection = nil
        caret = nil
        drag = nil
        renderer.pruneImages(keeping: Set(items.map(\.id)))
        visibleChanged()
        viewport.scrollToBottom()
        needsDraw = true
    }

    /// `setItems` for a rebuild of the same transcript: the reader stays on the text they were reading (by item id),
    /// and stays at the bottom only if they were following it. `passing`: the items that do not hold their place
    /// (``TranscriptViewport/ReadingAnchor/passing(_:)``).
    public func setItems(_ items: [TranscriptItem], keepingReader: Bool, passing moves: (String) -> Bool = { _ in false }) {
        guard keepingReader else { setItems(items); return }
        let anchor = viewport.readingAnchor.passing(moves)
        setItems(items)
        viewport.restore(anchor)
    }

    public func append(_ items: [TranscriptItem]) {
        document.append(items)
        finder.forget()
        notes.forget()
        viewport.contentChanged()
        needsDraw = true
    }

    public func appendText(_ text: [UInt8]) {
        document.appendText(text)
        // The tail rescan can end with fewer blocks than a selection reached into.
        if let current = selection, current.upper.block >= document.blockCount {
            selection = current.clamped(blockCount: document.blockCount)
        }
        if let current = drag, max(current.anchorLower.block, current.anchorUpper.block) >= document.blockCount {
            drag = current.clamped(blockCount: document.blockCount)
        }
        if let current = caret, current.upper.block >= document.blockCount { caret = current.clamped(blockCount: document.blockCount) }
        visibleChanged()
        viewport.contentChanged()
        needsDraw = true
    }

    public func replaceItem(at index: Int, with item: TranscriptItem) {
        let anchor = viewport.anchorBlock
        let before = document.totalHeight
        let firstBlock = document.firstBlock(ofItem: index)
        let oldBlocks = document.itemRange(ofItem: index), held = held(by: oldBlocks)
        document.replaceItem(at: index, with: item)
        hoveredControl = nil // block indices after the edit moved
        (hoveredLink, hoveredWords) = (nil, nil)
        controlPressed = false
        // Keep a selection on its text: blocks after the edit move by the change in the item's block count.
        if let current = selection {
            selection = current.replacingBlocks(oldBlocks, with: document.itemRange(ofItem: index).count)
        }
        drag = drag?.replacingBlocks(oldBlocks, with: document.itemRange(ofItem: index).count)
        caret = caret?.replacingBlocks(oldBlocks, with: document.itemRange(ofItem: index).count)
        visibleChanged()
        if let held {
            restore(held, near: index..<(index + 1))
        } else if firstBlock < anchor {
            viewport.applyHeightChange(block: firstBlock, delta: document.totalHeight - before, anchor: anchor)
        }
        viewport.contentChanged()
        needsDraw = true
    }

    /// The last frame's blocks no longer match the document (indices moved or went away): what was made from them goes,
    /// and is made again from the next frame. It is no frame: told as one, the page hid the editor it has over the
    /// transcript at every streamed chunk, for a frame that showed no row.
    func visibleChanged() {
        lastVisible = []
        finder.forget()
        notes.forget()
        onStale?()
    }

    /// Loads picture `src` of a reply, which nears the screen, and gives it to ``setPicture(_:size:for:)``.
    public var onPicture: ((String) -> Void)?
    private var askedPictures: Set<String> = []

    private func askPictures(_ near: [String]) {
        renderer.trimPictures(keeping: Set(near))
        guard let onPicture else { return }
        for src in near where !renderer.hasPicture(src) && askedPictures.insert(src).inserted { onPicture(src) }
    }

    /// Picture `src`, `size` large by itself, drawn as `picture`; nil: it did not load, and is not asked for again.
    public func setPicture(_ picture: TranscriptPixels?, size: CGSize, for src: String) {
        guard let picture else { return }
        renderer.setPicture(picture, for: src)
        askedPictures.remove(src)
        document.setPicture(src, size: size)
        needsDraw = true
    }

    /// Equations typeset, drawn from now on wherever their source stands (``TranscriptDocument/setEquations(_:)``).
    public func setEquations(_ layouts: [Equation: EquationLayout]) {
        if document.setEquations(layouts) { needsDraw = true }
    }

    public func setImage(_ image: TranscriptPixels?, forItemID id: String) {
        renderer.setImage(image, for: id)
        needsDraw = true
    }

    // MARK: Geometry

    public func resize(width: CGFloat, height: CGFloat) {
        viewport.setWidth(width)
        viewport.setHeight(Double(height))
        finder.forget() // a row's label is cut to its width
        needsDraw = true
    }

    public func scroll(by delta: Double) {
        guard delta != 0 else { return }
        viewport.scroll(by: delta)
        lastScroll = CACurrentMediaTime()
        needsDraw = true
    }

    /// Scrolls the box a gesture is on by `delta` (to the right: more of its end).
    public func scrollSideways(_ hit: TranscriptViewport.SidewaysHit, by delta: CGFloat) {
        if viewport.sideways.scroll(hit.key, hit.box, by: delta) { needsDraw = true }
    }

    /// Scrolls the output, diff or run of calls a gesture is on by `delta` (down: more of its end).
    public func scrollBox(_ key: String, by delta: Double) {
        if viewport.scrollBox(key, by: delta) { needsDraw = true }
    }

    public func setOffset(_ offset: Double, byReader: Bool) {
        viewport.setOffset(offset, byReader: byReader)
        if byReader { lastScroll = CACurrentMediaTime() }
        needsDraw = true
    }

    // MARK: Drawing

    /// Draws when something changed. `showsIndicator` draws the Mac's own scroll indicator (the phone uses its
    /// scroll view's).
    @discardableResult
    public func drawIfNeeded(layer: CAMetalLayer, showsIndicator: Bool) -> Bool {
        let now = CACurrentMediaTime()
        let indicatorVisible = showsIndicator && now - lastScroll < 1.2
        guard needsDraw || indicatorVisible || inMotion || tips.isDue(now) else { return false }
        needsDraw = false
        showMatch()
        var overlay = TranscriptRenderer.Overlay(selection: selection, control: hoveredControl,
                                                 controlPressed: controlPressed, scrollIndicator: nil,
                                                 shift: Float(-overscroll))
        (overlay.link, overlay.words) = (hoveredLink, hoveredWords)
        overlay.hoveredCard = hoveredCard
        overlay.rows = reveal.inks(now, cards: false, document.blocks(of:))
        overlay.cards = reveal.inks(now, cards: true, document.blocks(of:))
        overlay.swaps = reveal.inks(now, cards: true, swaps: true, document.blocks(of:))
        if viewport.isAnyDone { overlay.isDone = { [viewport] in viewport.done($0, of: $1) != nil } }
        overlay.finder = finder.find == nil ? nil : finder
        overlay.notes = notes
        overlay.tips = tips
        overlay.rests = selectionRests ? selection : nil
        overlay.lit = lit(now)
        if indicatorVisible { overlay.scrollIndicator = indicatorRect(width: layer.bounds.width / viewport.zoom) }
        renderer.draw(layer: layer, viewport: viewport, overlay: overlay, active: inMotion || indicatorVisible)
        lastVisible = viewport.lastFrameVisible
        onFrame?()
        // Fade window: keep drawing until it closes.
        if indicatorVisible || viewport.sideways.isMoving || viewport.isJumping || reveal.isMoving(now) || notes.isMoving || landing != nil { needsDraw = true }
        return true
    }

    func configure(_ layer: CAMetalLayer) { renderer.configure(layer) }

    private func indicatorRect(width: CGFloat) -> CGRect? {
        let total = document.totalHeight
        let height = viewport.height
        guard total > height, height > 0 else { return nil }
        let knob = max(28, height * height / total)
        let y = (height - knob) * viewport.offset / max(1, viewport.maxOffset)
        return CGRect(x: width - 7, y: y, width: 4, height: knob)
    }

    // MARK: Accessibility, links, copy

    public func accessibilityItems(width: CGFloat) -> [TranscriptAccessibilityItem] {
        TranscriptAccessibilityItem.visible(lastVisible, document: document, width: width)
    }

    public func link(at point: CGPoint) -> URL? {
        viewport.link(at: point).flatMap(URL.init(string:))
    }

    /// What Copy writes for the selection, by the web pane's rules (TranscriptCopy.swift). Nil when nothing in it can be selected: the
    /// clipboard keeps what it has.
    public var selectionClipboard: TranscriptClipboard? {
        guard let selection, !selection.isEmpty else { return nil }
        let copied = selection.clipboard(in: document)
        return copied.plain.isEmpty ? nil : copied
    }

    public var selectedText: String? {
        guard let selection, !selection.isEmpty else { return nil }
        return selection.text(in: document)
    }

    /// Selects the whole block under `point` (a long press on the phone).
    public func selectBlock(at point: CGPoint) {
        guard let hit = viewport.hit(point) else { return }
        let laid = document.laidBlock(hit.index).block
        selection = TranscriptSelection(anchor: TranscriptPosition(block: hit.index, index: 0),
                                        focus: TranscriptPosition(block: hit.index, index: (laid.text as NSString).length))
    }

    /// Selects the word under `point` (a double click, a right click outside the selection).
    public func selectWord(at point: CGPoint) {
        guard let position = viewport.position(at: point) else { return }
        let word = document.unit(at: position, .word)
        selection = TranscriptSelection(anchor: word.lower, focus: word.upper)
    }

    /// The word under `point`, for Look Up.
    public func word(at point: CGPoint) -> String? {
        guard let position = viewport.position(at: point) else { return nil }
        let word = document.unit(at: position, .word)
        let text = TranscriptSelection(anchor: word.lower, focus: word.upper).text(in: document)
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }

    public func selectAll() {
        let count = document.blockCount
        guard count > 0 else { return }
        selection = TranscriptSelection(anchor: TranscriptPosition(block: 0, index: 0),
                                        focus: TranscriptPosition(block: count - 1, index: .max))
    }

    // MARK: Press-and-drag selection

    var drag: TranscriptSelectionDrag?
    /// Where the last press that was not a shift-press landed: a plain click leaves no selection but this caret,
    /// which a shift-click extends from, as on a web page (verifier on 558bb23: a shift-click after a click
    /// selected nothing).
    var caret: TranscriptSelection?
    /// The selection as a key last left it, and the x its steps by line keep to (TranscriptSurface+Keys.swift).
    var stepped: (selection: TranscriptSelection, x: CGFloat?)?
    private var followedBeforeDrag = false
    private var autoscrolledDuringDrag = false

    public var isSelecting: Bool { drag != nil }

    /// A press at `point`: one click starts a caret (no highlight until the drag moves), two a word, three a
    /// paragraph. `extending` (shift) grows the current selection from its anchor instead (with none, from the last
    /// click's caret). While the press is held the transcript stops following a streaming reply, so the text under
    /// the pointer stays put.
    public func beginSelection(at point: CGPoint, granularity: TranscriptSelectionGranularity, extending: Bool) {
        guard let position = viewport.position(at: point) else { return }
        if extending, let current = selection ?? caret {
            drag = TranscriptSelectionDrag(extending: current, granularity)
        } else {
            drag = TranscriptSelectionDrag(at: position, granularity, in: document)
            if !extending { caret = TranscriptSelection(anchor: position, focus: position) }
        }
        followedBeforeDrag = viewport.followsBottom
        autoscrolledDuringDrag = false
        viewport.followsBottom = false
        if let drag {
            let next = drag.selection(to: position, in: document)
            selection = next.isEmpty ? nil : next
        }
    }

    /// The pointer moved to `point` while pressed (a point past an edge selects to that edge's row).
    public func extendSelection(to point: CGPoint) {
        guard let drag else { return }
        let clampedPoint = CGPoint(x: point.x, y: min(max(0, point.y), CGFloat(viewport.height) - 0.5))
        guard let position = viewport.position(at: clampedPoint) else { return }
        let next = drag.selection(to: position, in: document)
        selection = next.isEmpty ? nil : next
    }

    /// The press ended. A reader who was following the bottom follows it again, unless the drag scrolled them
    /// away from it.
    public func endSelection() {
        guard drag != nil else { return }
        drag = nil
        viewport.followsBottom = autoscrolledDuringDrag ? viewport.isAtEnd : followedBeforeDrag
        if viewport.followsBottom { viewport.contentChanged() }
        needsDraw = true
    }

    /// One frame of autoscroll while the pointer is held at `point` past the top or bottom edge: the further
    /// past, the faster (up to about a screen a second), as a browser does. Returns whether it scrolled.
    @discardableResult
    public func autoscroll(pointer point: CGPoint, frameSeconds: Double) -> Bool {
        guard drag != nil else { return false }
        let sideways = autoscrollSideways(pointer: point, frameSeconds: frameSeconds)
        if autoscrollBox(pointer: point, frameSeconds: frameSeconds) { return true }
        let height = viewport.height
        let past = point.y < 0 ? Double(point.y) : point.y > CGFloat(height) ? Double(point.y) - height : 0
        guard past != 0 else { return sideways }
        let pointsPerSecond = min(height * 1.5, 120 + abs(past) * 18)
        let before = viewport.offset
        viewport.setOffset(before + (past < 0 ? -1 : 1) * pointsPerSecond * frameSeconds, byReader: false)
        guard viewport.offset != before else { return sideways }
        autoscrolledDuringDrag = true
        lastScroll = CACurrentMediaTime()
        extendSelection(to: point)
        needsDraw = true
        return true
    }

    /// The same in the long output, diff or run of calls the drag began in, while it has more that way.
    private func autoscrollBox(pointer point: CGPoint, frameSeconds: Double) -> Bool {
        guard let drag, let box = viewport.boxEdges(ofBlock: drag.anchorLower.block) else { return false }
        let past = Double(point.y) < box.top ? Double(point.y) - box.top : max(0, Double(point.y) - box.bottom)
        guard past != 0 else { return false }
        let pointsPerSecond = min(1200, 120 + abs(past) * 18)
        guard viewport.scrollBox(box.key, by: (past < 0 ? -pointsPerSecond : pointsPerSecond) * frameSeconds) else { return false }
        extendSelection(to: point)
        needsDraw = true
        return true
    }

    /// The same sideways: a drag that began in a table or card wider than its box scrolls it while the pointer is
    /// past the box's left or right edge.
    private func autoscrollSideways(pointer point: CGPoint, frameSeconds: Double) -> Bool {
        guard let drag, let hit = viewport.sidewaysBox(ofBlock: drag.anchorLower.block) else { return false }
        let past = point.x < hit.box.rect.minX ? point.x - hit.box.rect.minX : max(0, point.x - hit.box.rect.maxX)
        guard past != 0 else { return false }
        let pointsPerSecond = min(1200, 120 + abs(past) * 18)
        guard viewport.sideways.scroll(hit.key, hit.box, by: (past < 0 ? -pointsPerSecond : pointsPerSecond) * CGFloat(frameSeconds)) else { return false }
        extendSelection(to: point)
        needsDraw = true
        return true
    }
}
