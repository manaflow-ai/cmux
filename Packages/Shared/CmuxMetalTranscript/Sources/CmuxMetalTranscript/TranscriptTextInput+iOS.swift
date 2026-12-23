#if os(iOS)
import CmuxMetalTranscriptCore
import CoreText
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// A place in the transcript as UIKit's text system holds it.
final class TranscriptTextPosition: UITextPosition {
    let value: TranscriptPosition
    init(_ value: TranscriptPosition) { self.value = value }
}

/// A range of the transcript as UIKit's text system holds it (always ordered).
final class TranscriptTextRange: UITextRange {
    let lower: TranscriptPosition
    let upper: TranscriptPosition
    init(_ a: TranscriptPosition, _ b: TranscriptPosition) { lower = min(a, b); upper = max(a, b) }
    override var start: UITextPosition { TranscriptTextPosition(lower) }
    override var end: UITextPosition { TranscriptTextPosition(upper) }
    override var isEmpty: Bool { lower == upper }
}

final class TranscriptSelectionRect: UITextSelectionRect {
    private let frame: CGRect
    private let start: Bool
    private let end: Bool
    init(_ frame: CGRect, start: Bool, end: Bool) { self.frame = frame; self.start = start; self.end = end }
    override var rect: CGRect { frame }
    override var writingDirection: NSWritingDirection { .natural }
    override var containsStart: Bool { start }
    override var containsEnd: Bool { end }
    override var isVertical: Bool { false }
}

/// Follows the touch a text gesture runs on (a handle's drag, the loupe after a hold) without taking part: it never
/// recognizes, never prevents another recognizer, and is never prevented.
final class TranscriptTouchTracker: UIGestureRecognizer {
    var onChange: (() -> Void)?
    private(set) var touch: UITouch?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if touch == nil { touch = touches.first }
        onChange?()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) { onChange?() }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { finish(touches) }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { finish(touches) }

    private func finish(_ touches: Set<UITouch>) {
        guard let touch, touches.contains(touch) else { return }
        self.touch = nil
        state = .failed
        onChange?()
    }

    override func reset() {
        super.reset()
        touch = nil
        onChange?()
    }

    override func canPrevent(_ other: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }
}

/// The transcript's text as UIKit's text system sees it: a non-editable `UITextInput` over the document's
/// positions (a block and a UTF-16 index into its display text), with `UITextInteraction(for: .nonEditable)` on
/// it. That gives the system's selection as in Safari and Notes: a hold selects the word with the loupe, grab
/// handles extend it, and the edit menu offers Copy, Select All, Look Up, Translate and Share.
///
/// The selection is the surface's (`TranscriptSurface.selection`, which keeps it on its text while items change and
/// a reply streams in), and Metal draws its highlight under the glyphs in the frame that draws them; the system's own
/// highlight view is emptied. The handles, loupe and menu are the system's.
///
/// It is the scroll view's content view, as tall as the document, so the handles scroll with the text (as a
/// `UITextView`'s do). Geometry is in document coordinates (a block's top is `document.top(of:)`). Only blocks near
/// the viewport (and laid out) report rectangles, so a selection of a whole 100 MB transcript costs what the screen
/// shows.
///
/// The text between blocks counts as one newline (offsets, the tokenizer); Copy writes `TranscriptSelection.text(in:)`
/// (a blank line between items), the same as the Mac.
final class TranscriptTextView: UIView, UITextInput, UITextInteractionDelegate, UIGestureRecognizerDelegate {
    /// The view this text is the content of (it owns this view).
    private weak var host: MetalTranscriptUIView?
    private let surface: TranscriptSurface
    private var document: TranscriptDocument { surface.document }
    let interaction = UITextInteraction(for: .nonEditable)
    private let tracker = TranscriptTouchTracker()
    /// When a tap last ended a selection (the host's tap must not then open a link under it).
    private(set) var clearedAt: CFTimeInterval = 0
    /// Whether the system selected during the latest touch (a hold): its lift is not a tap that ends the selection.
    private(set) var selectedThisTouch = false
    weak var inputDelegate: UITextInputDelegate?
    lazy var tokenizer: UITextInputTokenizer = UITextInputStringTokenizer(textInput: self)
    var markedTextStyle: [NSAttributedString.Key: Any]?

    init(host: MetalTranscriptUIView) {
        self.host = host
        surface = host.surface
        super.init(frame: .zero)
        backgroundColor = .clear
        isOpaque = false
        accessibilityElementsHidden = true
        interaction.textInput = self
        interaction.delegate = self
        addInteraction(interaction)
        tracker.cancelsTouchesInView = false
        tracker.delaysTouchesEnded = false
        tracker.delegate = self
        tracker.onChange = { [weak self] in self?.touchChanged() }
        addGestureRecognizer(tracker)
        hideSystemHighlight()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Metal draws the highlight under the text, in step with scrolling; the system's (a view over the text) would
    /// tint the glyphs and trail the frame by one.
    private func hideSystemHighlight() {
        for case let display as UITextSelectionDisplayInteraction in interactions where !(display.highlightView is ClearHighlight) {
            let highlight = ClearHighlight()
            highlight.owner = self
            display.highlightView = highlight
        }
    }

    // MARK: Host hooks

    /// The selection, ordered.
    var selection: TranscriptSelection? {
        surface.selection.flatMap { $0.isEmpty ? nil : TranscriptSelection(anchor: clamp($0.lower), focus: clamp($0.upper)) }
    }

    var hasSelection: Bool { selection != nil }

    /// Ends the selection (a tap elsewhere).
    func clearSelection() {
        guard surface.selection != nil else { return }
        setSelection(nil)
        clearedAt = CACurrentMediaTime()
        if isFirstResponder { _ = resignFirstResponder() }
    }

    private var lastGeometry: (lower: Double, upper: Double) = (-1, -1)

    /// After a frame or a change: the view stays as tall as the document, and when the selection's text moved in the
    /// document (an estimate above it replaced by its layout, the item it is in edited), the handles move with it.
    func documentChanged() {
        guard let host else { return }
        let height = max(CGFloat(document.totalHeight), host.bounds.height)
        let frame = CGRect(x: 0, y: 0, width: host.bounds.width, height: height)
        if self.frame != frame { self.frame = frame }
        guard let selection else {
            selectionOnScreen = false
            return
        }
        let geometry = (document.top(of: selection.lower.block), document.top(of: selection.upper.block))
        if geometry != lastGeometry {
            lastGeometry = geometry
            notifyChange()
        }
        menuFollowsSelection(selection)
    }

    private var selectionOnScreen = false

    /// The edit menu goes when its selection leaves the screen (a streaming reply following the bottom, the reader
    /// scrolling away), as UITextView's does, instead of staying pinned to the top or bottom edge.
    private func menuFollowsSelection(_ selection: TranscriptSelection) {
        guard let host else { return }
        let visible = convert(host.bounds, from: host)
        let onScreen = rects(selection.lower, selection.upper).contains { $0.rect.intersects(visible) }
        defer { selectionOnScreen = onScreen }
        guard selectionOnScreen, !onScreen else { return }
        for case let menu as UIEditMenuInteraction in interactions { menu.dismissMenu() }
    }

    /// `setItems` clears the surface's selection; the host keeps it across one by item id and the place in the item
    /// (block numbers move, item ids do not).
    struct Saved {
        var ends: [(id: String, block: Int, index: Int)]
    }

    func save() -> Saved? {
        guard let selection else { return nil }
        let ends = [selection.lower, selection.upper].map { position -> (id: String, block: Int, index: Int) in
            let item = Int(document.blocks[position.block].item)
            return (document.items[item].id, position.block - document.firstBlock(ofItem: item), position.index)
        }
        return Saved(ends: ends)
    }

    func restore(_ saved: Saved?) {
        guard let saved else { return }
        let items = document.items
        let positions = saved.ends.compactMap { end -> TranscriptPosition? in
            guard let item = items.firstIndex(where: { $0.id == end.id }) else { return nil }
            let blocks = document.itemRange(ofItem: item)
            guard !blocks.isEmpty else { return nil }
            return TranscriptPosition(block: min(blocks.upperBound - 1, blocks.lowerBound + end.block), index: end.index)
        }
        setSelection(positions.count == 2 ? TranscriptSelection(anchor: positions[0], focus: positions[1]) : nil)
    }

    /// A selection this view changed itself (not the system's gestures): the system is told, so the handles move.
    private func setSelection(_ new: TranscriptSelection?) {
        surface.selection = new
        host?.setNeedsRedraw()
        notifyChange()
    }

    /// Whether UIKit was told of the change under way.
    private var toldOfChange = false

    /// Before the document changes from `block` on: UIKit drops the positions and ranges it holds into the old text.
    /// A change wholly after the selection (a reply streaming in below it) moves none of them, and is not told: the
    /// system takes a text change as an edit and puts its edit menu away, which a streamed reply must not do (the
    /// UIKit chat's menu stays up through one).
    func textWillChange(from block: Int) {
        toldOfChange = selection.map { block <= $0.upper.block } ?? true
        if toldOfChange { inputDelegate?.textWillChange(self) }
    }

    /// After it changed, from `block` on (block lengths before it still hold).
    func textDidChange(from block: Int) {
        lengths = lengths.filter { $0.key < block }
        if toldOfChange { inputDelegate?.textDidChange(self) }
        toldOfChange = false
    }

    private func notifyChange() {
        inputDelegate?.selectionWillChange(self)
        inputDelegate?.selectionDidChange(self)
        for case let display as UITextSelectionDisplayInteraction in interactions { display.setNeedsSelectionUpdate() }
    }

    /// A hold or a double tap on a control is the control's: it selects no text (a disclosure, a card's button).
    /// With a selection up, the system's gestures (its handles) stay free.
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer !== tracker, surface.selection == nil,
           surface.viewport.control(at: gestureRecognizer.location(in: host)) != nil {
            return false
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    // MARK: Responder, menu, copy

    override var canBecomeFirstResponder: Bool { true }

    /// No keyboard: the text is read only (as the UIKit chat's read-only text views).
    override var inputView: UIView? { emptyInput }
    private let emptyInput = UIView(frame: .zero)

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned, surface.selection != nil {
            setSelection(nil)
            clearedAt = CACurrentMediaTime()
        }
        return resigned
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        switch action {
        case #selector(copy(_:)): return hasSelection
        case #selector(selectAll(_:)): return document.blockCount > 0
        case #selector(cut(_:)), #selector(paste(_:)), #selector(delete(_:)): return false
        default: return super.canPerformAction(action, withSender: sender)
        }
    }

    override func copy(_ sender: Any?) {
        guard let text = surface.selectedText else { return }
        UIPasteboard.general.string = text
    }

    override func selectAll(_ sender: Any?) {
        surface.selectAll()
        host?.setNeedsRedraw()
        notifyChange()
    }

    // MARK: UITextInteractionDelegate

    func interactionShouldBegin(_ interaction: UITextInteraction, at point: CGPoint) -> Bool {
        document.blockCount > 0
    }

    func interactionWillBegin(_ interaction: UITextInteraction) {
        hideSystemHighlight()
        if !isFirstResponder { _ = becomeFirstResponder() }
    }

    // MARK: A handle (or the loupe) held: the reader stays still, and past an edge the transcript scrolls

    private var autoscroll: CADisplayLink?
    private var touchSeen = false
    /// Which end follows the finger (the system moves one end per drag).
    private var fingerMovesUpper = true

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    private func touchChanged() {
        if tracker.touch != nil, tracker.state == .possible, !touchSeen {
            touchSeen = true
            selectedThisTouch = false
        }
        guard let touch = tracker.touch else {
            touchSeen = false
            stopAutoscroll()
            if surface.isSelecting {
                surface.endSelection()
                host?.contentMoved()
            }
            return
        }
        guard let host else { return }
        let y = touch.location(in: host).y
        if surface.isSelecting, y < 0 || y > host.bounds.height {
            if autoscroll == nil {
                let link = CADisplayLink(target: self, selector: #selector(autoscrollTick(_:)))
                link.add(to: .main, forMode: .common)
                autoscroll = link
            }
        } else {
            stopAutoscroll()
        }
    }

    private func stopAutoscroll() {
        autoscroll?.invalidate()
        autoscroll = nil
    }

    @objc private func autoscrollTick(_ link: CADisplayLink) {
        guard let touch = tracker.touch, surface.isSelecting else {
            stopAutoscroll()
            return
        }
        let seconds = max(1.0 / 120, link.targetTimestamp - link.timestamp)
        guard surface.autoscroll(pointer: touch.location(in: host), frameSeconds: seconds) else { return }
        host?.contentMoved()
        notifyChange()
    }

    /// The system moved the selection while a finger is down (the loupe after a hold, a handle's drag): from then
    /// until the finger lifts the surface holds the reader still (a streaming reply does not move the text), and
    /// knows which end is fixed for autoscroll.
    private func systemMoved(to range: TranscriptTextRange, from old: TranscriptSelection?) {
        guard let touch = tracker.touch else { return }
        selectedThisTouch = true
        if let old {
            if range.lower != old.lower, range.upper == old.upper { fingerMovesUpper = false }
            if range.upper != old.upper, range.lower == old.lower { fingerMovesUpper = true }
        }
        let fixed = fingerMovesUpper ? range.lower : range.upper
        let moving = fingerMovesUpper ? range.upper : range.lower
        if !surface.isSelecting {
            surface.selection = TranscriptSelection(anchor: fixed, focus: moving)
            surface.beginSelection(at: touch.location(in: host), granularity: .character, extending: true)
        }
        surface.selection = TranscriptSelection(anchor: fixed, focus: moving)
    }

    /// The system shows a range: while a handle is dragged it shows the live range through its highlight view
    /// and sets `selectedTextRange` only on lift. The rectangles come back as the system's own copies, so the range
    /// is read from their geometry (the start rectangle's left edge, the end rectangle's right edge); Metal draws the
    /// highlight from it, and the drag holds the reader still (and autoscrolls past an edge).
    fileprivate func systemShows(_ rects: [UITextSelectionRect]) {
        guard tracker.touch != nil, !rects.isEmpty, let current = selection else { return }
        var lower = current.lower, upper = current.upper
        if let first = rects.first(where: { $0.containsStart }),
           let position = closestPosition(to: CGPoint(x: first.rect.minX + 0.5, y: first.rect.midY)) as? TranscriptTextPosition {
            lower = position.value
        }
        if let last = rects.last(where: { $0.containsEnd }),
           let position = closestPosition(to: CGPoint(x: last.rect.maxX - 0.5, y: last.rect.midY)) as? TranscriptTextPosition {
            upper = position.value
        }
        guard lower < upper, lower != current.lower || upper != current.upper else { return }
        surface.selection = TranscriptSelection(anchor: lower, focus: upper)
        systemMoved(to: TranscriptTextRange(lower, upper), from: current)
        host?.setNeedsRedraw()
        touchChanged()
    }

    // MARK: Geometry helpers

    /// Each block's display text length in UTF-16 units (the one unit every offset here counts in), kept until the
    /// block changes (`textDidChange`) or the width does: a block laid out off screen is laid out once, not once per
    /// call (the tokenizer walks positions a character at a time).
    private var lengths: [Int: Int] = [:]
    private var lengthsWidth: CGFloat = 0

    private func length(_ block: Int) -> Int {
        guard block >= 0, block < document.blockCount else { return 0 }
        if document.context.width != lengthsWidth {
            lengths.removeAll(keepingCapacity: true)
            lengthsWidth = document.context.width
        }
        if let known = lengths[block] { return known }
        let text = document.cachedBlock(block)?.text ?? document.displayText(block)
        let length = (text as NSString).length
        lengths[block] = length
        return length
    }

    /// A position inside the document: UIKit can hand back one it held from before a change, and `selectAll` and a
    /// clamped stream tail hold `Int.max` as the index.
    private func clamp(_ position: TranscriptPosition) -> TranscriptPosition {
        let count = document.blockCount
        guard count > 0 else { return TranscriptPosition(block: 0, index: 0) }
        let block = min(max(0, position.block), count - 1)
        let length = length(block)
        let index = block != position.block ? (position.block < 0 ? 0 : length) : min(max(0, position.index), length)
        return TranscriptPosition(block: block, index: index)
    }

    /// A position UIKit passes in, clamped to the document.
    private func value(_ position: UITextPosition) -> TranscriptPosition? {
        (position as? TranscriptTextPosition).map { clamp($0.value) }
    }

    /// A range UIKit passes in, clamped to the document.
    private func bounds(_ range: UITextRange) -> (lower: TranscriptPosition, upper: TranscriptPosition)? {
        guard let range = range as? TranscriptTextRange, document.blockCount > 0 else { return nil }
        return (clamp(range.lower), clamp(range.upper))
    }

    /// A block's layout; laying it out now keeps the reading position (the viewport's anchoring).
    private func laid(_ block: Int) -> LaidBlock {
        if let cached = document.cachedBlock(block) { return cached }
        let anchor = surface.viewport.standingBlock
        let (laid, delta) = document.laidBlock(block)
        if delta != 0 {
            surface.viewport.applyHeightChange(block: block, delta: delta, anchor: anchor)
            host?.contentMoved()
        }
        return laid
    }

    /// The line holding `index` (at a break, the line it starts).
    private func line(in laid: LaidBlock, at index: Int) -> LaidLine? {
        var ending: LaidLine?
        for line in laid.lines {
            let end = line.range.location + line.range.length
            if index >= line.range.location && index < end { return line }
            if index == end { ending = line }
            if index < line.range.location { break }
        }
        return ending ?? laid.lines.last
    }

    private func caret(_ position: TranscriptPosition) -> CGRect {
        guard position.block < document.blockCount else { return .zero }
        let laid = laid(position.block)
        let top = CGFloat(document.top(of: position.block))
        guard let line = line(in: laid, at: position.index) else {
            return CGRect(x: document.context.contentLeft, y: top, width: 2, height: max(2, laid.height))
        }
        let x = line.origin.x + CTLineGetOffsetForStringIndex(line.line, position.index, nil)
        return CGRect(x: x, y: top + line.top, width: 2, height: line.bottom - line.top)
    }

    /// The highlight's rectangles for `lower..<upper`, document coordinates: the ends' blocks and the blocks within
    /// a screen of the viewport, each line's part (a line the selection runs past ends at the block's widest line).
    private func rects(_ lower: TranscriptPosition, _ upper: TranscriptPosition) -> [UITextSelectionRect] {
        guard lower < upper, upper.block < document.blockCount else { return [] }
        let viewport = surface.viewport
        let near = document.blockRange(in: max(0, viewport.offset - viewport.height), height: viewport.height * 3)
        var blocks = [lower.block]
        let first = max(lower.block + 1, near.lowerBound), last = min(upper.block, near.upperBound)
        if first < last { blocks.append(contentsOf: first..<last) }
        if upper.block != lower.block { blocks.append(upper.block) }
        var out: [UITextSelectionRect] = []
        for block in blocks {
            let isEnd = block == lower.block || block == upper.block
            guard near.contains(block) || (isEnd && document.cachedBlock(block) != nil) else { continue }
            let laid = laid(block)
            let length = (laid.text as NSString).length
            let from = block == lower.block ? lower.index : 0
            // Past the block's end (the selection goes on): its last line's highlight runs to the right edge.
            let to = block == upper.block ? upper.index : length + 1
            guard to > from, !laid.lines.isEmpty else { continue }
            let right = laid.lines.reduce(CGFloat(0)) {
                max($0, $1.origin.x + CGFloat(CTLineGetTypographicBounds($1.line, nil, nil, nil)))
            }
            let top = CGFloat(document.top(of: block))
            let lineRects = laid.selectionRects(from, to, contentWidth: right)
            for (offset, rect) in lineRects.enumerated() {
                out.append(TranscriptSelectionRect(rect.offsetBy(dx: 0, dy: top),
                                                   start: block == lower.block && offset == 0,
                                                   end: block == upper.block && offset == lineRects.count - 1))
            }
        }
        return out
    }

    // MARK: UITextInput: text

    func text(in range: UITextRange) -> String? {
        guard let range = bounds(range) else { return nil }
        var out = ""
        for block in range.lower.block...range.upper.block {
            let text = (document.cachedBlock(block)?.text ?? document.displayText(block)) as NSString
            let from = block == range.lower.block ? min(range.lower.index, text.length) : 0
            let to = block == range.upper.block ? min(range.upper.index, text.length) : text.length
            if block != range.lower.block { out += "\n" }
            if to > from { out += text.substring(with: NSRange(location: from, length: to - from)) }
        }
        return out
    }

    func replace(_ range: UITextRange, withText text: String) {}

    var selectedTextRange: UITextRange? {
        get { selection.map { TranscriptTextRange($0.lower, $0.upper) } }
        set {
            let old = selection
            guard let ends = newValue.flatMap(bounds), ends.lower < ends.upper else {
                surface.selection = nil
                host?.setNeedsRedraw()
                return
            }
            let range = TranscriptTextRange(ends.lower, ends.upper)
            surface.selection = TranscriptSelection(anchor: range.lower, focus: range.upper)
            systemMoved(to: range, from: old)
            lastGeometry = (document.top(of: range.lower.block), document.top(of: range.upper.block))
            host?.setNeedsRedraw()
        }
    }

    var markedTextRange: UITextRange? { nil }
    func setMarkedText(_ markedText: String?, selectedRange: NSRange) {}
    func unmarkText() {}

    var hasText: Bool { document.blockCount > 0 }
    func insertText(_ text: String) {}
    func deleteBackward() {}

    // MARK: UITextInput: positions

    var beginningOfDocument: UITextPosition { TranscriptTextPosition(TranscriptPosition(block: 0, index: 0)) }

    var endOfDocument: UITextPosition {
        let last = document.blockCount - 1
        guard last >= 0 else { return beginningOfDocument }
        return TranscriptTextPosition(TranscriptPosition(block: last, index: length(last)))
    }

    func textRange(from fromPosition: UITextPosition, to toPosition: UITextPosition) -> UITextRange? {
        guard let a = value(fromPosition), let b = value(toPosition) else { return nil }
        return TranscriptTextRange(a, b)
    }

    /// How many blocks a walk by offset crosses at most (each may need a layout to know its length).
    private static let walkLimit = 512

    /// `offset` UTF-16 units on, a block boundary counting one; nil past either end of the document, or more than
    /// `walkLimit` blocks away.
    func position(from position: UITextPosition, offset: Int) -> UITextPosition? {
        guard let start = value(position) else { return nil }
        var block = start.block, index = start.index, remaining = offset
        let count = document.blockCount
        for _ in 0..<Self.walkLimit {
            if remaining >= 0 {
                let length = length(block)
                if index + remaining <= length { return TranscriptTextPosition(TranscriptPosition(block: block, index: index + remaining)) }
                guard block < count - 1 else { return nil }
                remaining -= length - index + 1
                block += 1
                index = 0
            } else {
                if index + remaining >= 0 { return TranscriptTextPosition(TranscriptPosition(block: block, index: index + remaining)) }
                guard block > 0 else { return nil }
                remaining += index + 1
                block -= 1
                index = length(block)
            }
        }
        return nil
    }

    func position(from position: UITextPosition, in direction: UITextLayoutDirection, offset: Int) -> UITextPosition? {
        switch direction {
        case .right: return self.position(from: position, offset: offset)
        case .left: return self.position(from: position, offset: -offset)
        case .up, .down:
            let caret = caretRect(for: position)
            let step = max(caret.height, 1) * CGFloat(offset) * (direction == .up ? -1 : 1)
            return closestPosition(to: CGPoint(x: caret.midX, y: caret.midY + step))
        @unknown default: return nil
        }
    }

    func compare(_ position: UITextPosition, to other: UITextPosition) -> ComparisonResult {
        guard let a = value(position), let b = value(other) else { return .orderedSame }
        return a < b ? .orderedAscending : (a == b ? .orderedSame : .orderedDescending)
    }

    /// In the unit `position(from:offset:)` walks: UTF-16 units of display text, a block boundary counting one.
    /// Exact at any distance (the lengths are kept, so a long range lays its blocks out once).
    func offset(from: UITextPosition, to toPosition: UITextPosition) -> Int {
        guard let a = value(from), let b = value(toPosition) else { return 0 }
        if a.block == b.block { return b.index - a.index }
        let (lower, upper, sign) = a < b ? (a, b, 1) : (b, a, -1)
        var total = length(lower.block) - lower.index + 1
        for block in (lower.block + 1)..<upper.block { total += length(block) + 1 }
        return sign * (total + upper.index)
    }

    func position(within range: UITextRange, farthestIn direction: UITextLayoutDirection) -> UITextPosition? {
        direction == .left || direction == .up ? range.start : range.end
    }

    func characterRange(byExtending position: UITextPosition, in direction: UITextLayoutDirection) -> UITextRange? {
        let other = direction == .left || direction == .up
            ? self.position(from: position, offset: -1) : self.position(from: position, offset: 1)
        return other.flatMap { textRange(from: position, to: $0) }
    }

    func baseWritingDirection(for position: UITextPosition, in direction: UITextStorageDirection) -> NSWritingDirection {
        .natural
    }

    func setBaseWritingDirection(_ writingDirection: NSWritingDirection, for range: UITextRange) {}

    // MARK: UITextInput: geometry (document coordinates)

    func firstRect(for range: UITextRange) -> CGRect {
        guard let range = bounds(range) else { return .null }
        return rects(range.lower, range.upper).first?.rect ?? caret(range.lower)
    }

    func caretRect(for position: UITextPosition) -> CGRect {
        guard let position = value(position) else { return .null }
        return caret(position)
    }

    func selectionRects(for range: UITextRange) -> [UITextSelectionRect] {
        guard let range = bounds(range) else { return [] }
        return rects(range.lower, range.upper)
    }

    func closestPosition(to point: CGPoint) -> UITextPosition? {
        guard document.blockCount > 0 else { return nil }
        let y = min(max(0, Double(point.y)), max(0, document.totalHeight - 0.5))
        let block = document.heights.block(at: y).index
        let laid = laid(block)
        let top = document.top(of: block)
        let local = CGPoint(x: point.x, y: CGFloat(Double(point.y) - top))
        return TranscriptTextPosition(TranscriptPosition(block: block, index: laid.index(at: local)))
    }

    func closestPosition(to point: CGPoint, within range: UITextRange) -> UITextPosition? {
        guard let range = bounds(range),
              let position = (closestPosition(to: point) as? TranscriptTextPosition)?.value else { return nil }
        return TranscriptTextPosition(min(max(position, range.lower), range.upper))
    }

    func characterRange(at point: CGPoint) -> UITextRange? {
        guard let position = closestPosition(to: point) else { return nil }
        return characterRange(byExtending: position, in: .right)
    }
}
#endif

#if os(iOS)
/// The system's selection highlight, emptied: Metal draws the highlight (see `TranscriptTextView`).
final class ClearHighlight: UIView, UITextSelectionHighlightView {
    weak var owner: TranscriptTextView?
    var selectionRects: [UITextSelectionRect] = [] {
        didSet { owner?.systemShows(selectionRects) }
    }
}
#endif
