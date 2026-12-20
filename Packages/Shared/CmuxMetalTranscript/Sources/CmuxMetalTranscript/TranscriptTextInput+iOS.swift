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
/// handles, and the edit menu (Copy, Select All, Look Up, Translate, Share); the system draws the highlight and the
/// handles in the app's tint, as the UIKit chat's text views do.
///
/// It is the scroll view's content view, as tall as the document, so the highlight and the handles scroll with the
/// text in the same transaction (as a `UITextView`'s do). Geometry is in document coordinates (a block's top is
/// `document.top(of:)`). Only blocks near the viewport (and laid out) report rectangles, so a selection of a whole
/// 100 MB transcript costs what the screen shows.
///
/// The text between blocks counts as one newline (offsets, the tokenizer); Copy writes `TranscriptSelection.text(in:)`
/// (a blank line between items), the same as the Mac.
final class TranscriptTextView: UIView, UITextInput, UITextInteractionDelegate, UIGestureRecognizerDelegate {
    private unowned let host: MetalTranscriptUIView
    private var surface: TranscriptSurface { host.surface }
    private var document: TranscriptDocument { surface.document }
    let interaction = UITextInteraction(for: .nonEditable)
    private let tracker = TranscriptTouchTracker()
    /// The selection, ordered (anchor is the lower end).
    private(set) var selection: TranscriptSelection?
    /// When a tap last ended a selection (the host's tap must not then open a link under it).
    private(set) var clearedAt: CFTimeInterval = 0
    weak var inputDelegate: UITextInputDelegate?
    lazy var tokenizer: UITextInputTokenizer = UITextInputStringTokenizer(textInput: self)
    var markedTextStyle: [NSAttributedString.Key: Any]?

    init(host: MetalTranscriptUIView) {
        self.host = host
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
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    // MARK: Host hooks

    var hasSelection: Bool { selection.map { !$0.isEmpty } ?? false }

    /// Ends the selection (a tap elsewhere, new content without the selected text).
    func clearSelection() {
        guard selection != nil else { return }
        setSelection(nil)
        clearedAt = CACurrentMediaTime()
        if isFirstResponder { _ = resignFirstResponder() }
    }

    private var lastGeometry: (lower: Double, upper: Double) = (-1, -1)

    /// After a frame: the view stays as tall as the document, and a selection whose text moved in the document (an
    /// estimate above it replaced by its layout, the viewport anchoring) is drawn again where the text now is.
    func documentChanged() {
        let height = max(CGFloat(document.totalHeight), host.bounds.height)
        let frame = CGRect(x: 0, y: 0, width: host.bounds.width, height: height)
        if self.frame != frame { self.frame = frame }
        guard let selection, selection.upper.block < document.blockCount else { return }
        let geometry = (document.top(of: selection.lower.block), document.top(of: selection.upper.block))
        if geometry != lastGeometry {
            lastGeometry = geometry
            refreshDisplay(notify: true)
        }
    }

    /// Where the selection's ends are, by item, so it survives the host replacing items (`setItems` after a row
    /// came or went, `replaceItem`): block numbers move, item ids and the place in the item do not.
    struct Saved {
        var ends: [(id: String, item: Int, block: Int, index: Int)]
    }

    func save() -> Saved? {
        guard let selection, document.blockCount > 0 else { return nil }
        let ends = [selection.lower, selection.upper].compactMap { position -> (id: String, item: Int, block: Int, index: Int)? in
            guard position.block < document.blockCount else { return nil }
            let item = Int(document.blocks[position.block].item)
            return (document.items[item].id, item, position.block - document.firstBlock(ofItem: item), position.index)
        }
        return ends.count == 2 ? Saved(ends: ends) : nil
    }

    func restore(_ saved: Saved?) {
        guard let saved else { return }
        let items = document.items
        let positions = saved.ends.compactMap { end -> TranscriptPosition? in
            let item: Int
            if end.item < items.count, items[end.item].id == end.id {
                item = end.item
            } else if let found = items.firstIndex(where: { $0.id == end.id }) {
                item = found
            } else {
                return nil
            }
            let blocks = document.itemRange(ofBlock: document.firstBlock(ofItem: item))
            let block = min(blocks.upperBound - 1, blocks.lowerBound + end.block)
            let length = (document.displayText(block) as NSString).length
            return TranscriptPosition(block: block, index: min(end.index, length))
        }
        guard positions.count == 2 else {
            clearSelection()
            return
        }
        let restored = TranscriptSelection(anchor: positions[0], focus: positions[1])
        if restored.lower != selection?.lower || restored.upper != selection?.upper {
            setSelection(restored)
        } else {
            refreshDisplay()
        }
    }

    /// A selection this view changed itself (not the system's gestures): the system is told, and redraws it.
    private func setSelection(_ new: TranscriptSelection?) {
        inputDelegate?.selectionWillChange(self)
        selection = new
        inputDelegate?.selectionDidChange(self)
        refreshDisplay()
    }

    /// The system's highlight and handles are placed again (the text under them moved). `notify`: no display
    /// interaction to ask, so the input delegate hears of a change (which also places them again).
    private func refreshDisplay(notify: Bool = false) {
        var asked = false
        for case let display as UITextSelectionDisplayInteraction in interactions {
            display.setNeedsSelectionUpdate()
            asked = true
        }
        if !asked, notify {
            inputDelegate?.selectionWillChange(self)
            inputDelegate?.selectionDidChange(self)
        }
    }

    // MARK: Responder, menu, copy

    override var canBecomeFirstResponder: Bool { true }

    /// No keyboard: the text is read only (as the UIKit chat's read-only text views).
    override var inputView: UIView? { emptyInput }
    private let emptyInput = UIView(frame: .zero)

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned, selection != nil {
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
        guard let selection, !selection.isEmpty else { return }
        UIPasteboard.general.string = selection.text(in: document)
    }

    override func selectAll(_ sender: Any?) {
        guard document.blockCount > 0 else { return }
        let last = document.blockCount - 1
        setSelection(TranscriptSelection(anchor: TranscriptPosition(block: 0, index: 0),
                                         focus: TranscriptPosition(block: last, index: length(last))))
    }

    // MARK: UITextInteractionDelegate

    func interactionShouldBegin(_ interaction: UITextInteraction, at point: CGPoint) -> Bool {
        document.blockCount > 0
    }

    func interactionWillBegin(_ interaction: UITextInteraction) {
        if !isFirstResponder { _ = becomeFirstResponder() }
    }

    // MARK: Autoscroll (a handle or the loupe dragged past the top or bottom edge)

    private var autoscroll: CADisplayLink?
    private var selectionMovedThisTouch = false
    /// Which end follows the finger (the system moves one end per drag).
    private var fingerMovesUpper = true

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    private func touchChanged() {
        guard tracker.touch != nil else {
            selectionMovedThisTouch = false
            stopAutoscroll()
            return
        }
        if autoscrollSpeed() != 0, selectionMovedThisTouch, hasSelection {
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

    /// Points per second, negative up: faster the closer the finger is to (or the further past) the edge.
    private func autoscrollSpeed() -> CGFloat {
        guard let touch = tracker.touch else { return 0 }
        let y = touch.location(in: host).y
        let band: CGFloat = 44
        let bounds = host.bounds
        if y < bounds.minY + band { return -min(1, (bounds.minY + band - y) / band) * 1400 }
        if y > bounds.maxY - band { return min(1, (y - (bounds.maxY - band)) / band) * 1400 }
        return 0
    }

    @objc private func autoscrollTick(_ link: CADisplayLink) {
        let speed = autoscrollSpeed()
        guard speed != 0, let touch = tracker.touch, let selection else {
            stopAutoscroll()
            return
        }
        host.autoscroll(by: speed * CGFloat(link.targetTimestamp - link.timestamp))
        guard let position = closestPosition(to: touch.location(in: self)) as? TranscriptTextPosition else { return }
        let fixed = fingerMovesUpper ? selection.lower : selection.upper
        let moved = TranscriptSelection(anchor: min(fixed, position.value), focus: max(fixed, position.value))
        guard moved.lower != selection.lower || moved.upper != selection.upper else { return }
        setSelection(moved)
    }

    // MARK: Geometry helpers

    private func length(_ block: Int) -> Int { (document.displayText(block) as NSString).length }

    /// A block's layout; laying it out now keeps the reading position (the viewport's anchoring).
    private func laid(_ block: Int) -> LaidBlock {
        if let cached = document.cachedBlock(block) { return cached }
        let anchor = surface.viewport.anchorBlock
        let (laid, delta) = document.laidBlock(block)
        if delta != 0 {
            surface.viewport.applyHeightChange(block: block, delta: delta, anchor: anchor)
            host.contentMoved()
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
        guard let range = range as? TranscriptTextRange, document.blockCount > 0 else { return nil }
        var out = ""
        let upperBlock = min(range.upper.block, document.blockCount - 1)
        guard range.lower.block <= upperBlock else { return "" }
        for block in range.lower.block...upperBlock {
            let text = document.displayText(block) as NSString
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
            guard let range = newValue as? TranscriptTextRange else {
                selection = nil
                return
            }
            if let old = selection, tracker.touch != nil {
                if range.lower != old.lower, range.upper == old.upper { fingerMovesUpper = false }
                if range.upper != old.upper, range.lower == old.lower { fingerMovesUpper = true }
                selectionMovedThisTouch = true
            }
            selection = TranscriptSelection(anchor: range.lower, focus: range.upper)
            if range.upper.block < document.blockCount {
                lastGeometry = (document.top(of: range.lower.block), document.top(of: range.upper.block))
            }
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
        guard let a = fromPosition as? TranscriptTextPosition, let b = toPosition as? TranscriptTextPosition else { return nil }
        return TranscriptTextRange(a.value, b.value)
    }

    /// `offset` UTF-16 units on, a block boundary counting one; nil past either end of the document.
    func position(from position: UITextPosition, offset: Int) -> UITextPosition? {
        guard let start = position as? TranscriptTextPosition, document.blockCount > 0 else { return nil }
        var block = start.value.block, index = start.value.index, remaining = offset
        let count = document.blockCount
        for _ in 0..<4096 {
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
        guard let a = (position as? TranscriptTextPosition)?.value, let b = (other as? TranscriptTextPosition)?.value else {
            return .orderedSame
        }
        return a < b ? .orderedAscending : (a == b ? .orderedSame : .orderedDescending)
    }

    /// Exact within 64 blocks; further apart, the blocks between count their source bytes.
    func offset(from: UITextPosition, to toPosition: UITextPosition) -> Int {
        guard let a = (from as? TranscriptTextPosition)?.value, let b = (toPosition as? TranscriptTextPosition)?.value else { return 0 }
        if a.block == b.block { return b.index - a.index }
        let (lower, upper, sign) = a < b ? (a, b, 1) : (b, a, -1)
        var total = length(lower.block) - lower.index + 1
        if upper.block - lower.block > 64 {
            for block in (lower.block + 1)..<upper.block {
                total += Int(document.blocks[block].end - document.blocks[block].start) + 1
            }
        } else {
            for block in (lower.block + 1)..<upper.block { total += length(block) + 1 }
        }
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
        guard let range = range as? TranscriptTextRange else { return .null }
        return rects(range.lower, range.upper).first?.rect ?? caret(range.lower)
    }

    func caretRect(for position: UITextPosition) -> CGRect {
        guard let position = position as? TranscriptTextPosition else { return .null }
        return caret(position.value)
    }

    func selectionRects(for range: UITextRange) -> [UITextSelectionRect] {
        guard let range = range as? TranscriptTextRange else { return [] }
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
        guard let range = range as? TranscriptTextRange,
              let position = (closestPosition(to: point) as? TranscriptTextPosition)?.value else { return nil }
        return TranscriptTextPosition(min(max(position, range.lower), range.upper))
    }

    func characterRange(at point: CGPoint) -> UITextRange? {
        guard let position = closestPosition(to: point) else { return nil }
        return characterRange(byExtending: position, in: .right)
    }
}
#endif
