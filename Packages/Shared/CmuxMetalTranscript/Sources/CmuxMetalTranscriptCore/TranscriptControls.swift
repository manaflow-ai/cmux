import CoreGraphics
import Foundation

/// A control drawn inside a block: a card's button, a group's disclosure, a copy button, an approve or deny. The
/// presenter places it with the rest of the block; the view hit-tests it (hover, press, the pointing hand) and
/// hands `action` to the host for the block's item, which runs the same action the web pane runs.
public struct PlacedControl: Sendable {
    /// Block coordinates.
    public var rect: CGRect
    /// The rest of a control a line cut in pieces (a chip's words).
    public var others: [CGRect] = []
    /// What the host runs, e.g. "retry", "sign-in", "toggle", "approve:<id>".
    public var action: String
    /// What VoiceOver says; empty: part of the row's other control, no button of its own.
    public var label: String
    public var radius: Float
    /// Fills drawn under the control's content while hovered and while pressed (`TranscriptPalette.clear`: none).
    public var hover: ColorIndex
    public var pressed: ColorIndex
    /// The part of it `hover` and `pressed` fill, when that is not all of it (a Show more row's words).
    public var plate: CGRect?
    /// The ink of the glyphs and icons inside the control while it is hovered (a button's `:hover { color }`;
    /// `TranscriptPalette.clear`: their own).
    public var hoverInk: ColorIndex
    /// The part of it that takes `hoverInk`, when that is not all of it (a tool line's words, `.cv-tool:hover > .cv-tool__text`).
    public var lit: CGRect?
    /// The ink of its icon once it is done (``TranscriptViewport/did(_:ofItem:saying:)``; `TranscriptPalette.clear`: as it was).
    public var doneInk = TranscriptPalette.clear
    /// Shown dimmed: under the pointer it says why it cannot be pressed.
    public var isOff = false
    /// Under the pointer some words of its row give way to what a press on it does (``PlacedGlyph/swap``), until it is pressed: from
    /// then on they stay as they were as long as the pointer stays.
    public var swaps = false
    /// It is words of its line (a chip in a sentence), which a selection takes as any others.
    public var isWords = false
    /// Under the pointer it lights alone: what its row shows there (``TranscriptPresenter/revealed(by:in:)``) stays away.
    public var isAlone = false
    /// What comes up as the pointer rests on it. Empty: it says so itself.
    public var tip = ""
    /// What VoiceOver says of it when asked for more.
    public var help = ""
    /// Which of its row's spots it is (``RowFace/spots``): what the page knows what the pointer is on by.
    public var spot: Int?
    /// A press on it does nothing: the row only looks otherwise there, or says more.
    public var isStill: Bool { action.isEmpty }

    public init(rect: CGRect, action: String, label: String, radius: Float = 6,
                hover: ColorIndex = TranscriptPalette.clear, pressed: ColorIndex = TranscriptPalette.clear,
                hoverInk: ColorIndex = TranscriptPalette.clear) {
        self.rect = rect; self.action = action; self.label = label; self.radius = radius
        self.hover = hover; self.pressed = pressed; self.hoverInk = hoverInk
    }
}

/// A control in the document: which block, and which of its controls.
public struct TranscriptControlRef: Equatable, Sendable {
    public var block: Int
    public var index: Int
    public init(block: Int, index: Int) { self.block = block; self.index = index }
}

extension PlacedControl {
    public var rects: [CGRect] { [rect] + others }
    /// The same, a glyph with no words: the pointer's rest on it brings up its name.
    public func named() -> PlacedControl {
        var control = self
        control.tip = label
        return control
    }

    /// It opens or closes something.
    public var opens: Bool { action.hasPrefix("toggle") }

    /// Where its fill goes.
    public var filled: [CGRect] { plate.map { [$0] } ?? rects }
    public func contains(_ point: CGPoint) -> Bool { rect.contains(point) || others.contains { $0.contains(point) } }
}

/// A link in the document: which block, and which of its links.
public struct TranscriptLinkRef: Equatable, Sendable {
    public var block: Int
    public var index: Int
    public init(block: Int, index: Int) { self.block = block; self.index = index }
}

extension PlacedRect {
    /// Whether it draws with the pointer on `targets` of its block's.
    public func isDrawn(pointing targets: [PointerTarget]) -> Bool { pointed.map { targets.contains($0.on) == $0.shows } ?? true }
}

extension LaidBlock {
    /// The index of the control under `point` (block coordinates), the topmost when they overlap.
    public func controlIndex(at point: CGPoint) -> Int? {
        controls.lastIndex { $0.contains(point) }
    }

    /// The ink a glyph or icon at `point` takes while control `hovered` of this block is hovered: the control's
    /// `hoverInk` when the point is inside what lights of it, else nil (its own colour).
    public func hoverInk(at point: CGPoint, hovered: Int?) -> ColorIndex? {
        guard let hovered, hovered < controls.count, controls[hovered].hoverInk != TranscriptPalette.clear,
              controls[hovered].lit?.contains(point) ?? controls[hovered].contains(point) else { return nil }
        return controls[hovered].hoverInk
    }
}

extension TranscriptViewport {
    /// The control under a viewport point (only in blocks already laid out: a control is drawn, so its block is).
    public func control(at point: CGPoint) -> TranscriptControlRef? {
        if let over = overhang(at: point), let index = document.cachedBlock(over.index)?.controlIndex(at: over.local) {
            return TranscriptControlRef(block: over.index, index: index)
        }
        guard let hit = hit(point) else { return nil }
        // An output's corner button hangs from its row's block, over the lines that scroll under it.
        if document.blocks[hit.index].kind == .toolLine {
            let head = document.itemRange(ofItem: Int(document.blocks[hit.index].item)).lowerBound
            let local = CGPoint(x: point.x, y: CGFloat(offset + Double(point.y) - document.top(of: head)))
            if let index = document.cachedBlock(head)?.controlIndex(at: local) { return TranscriptControlRef(block: head, index: index) }
        }
        guard let laid = document.cachedBlock(hit.index), !laid.controls.isEmpty else { return nil }
        // A chip scrolls sideways with the words it is among, a button does not.
        let on = onContent(hit.index, laid, hit.local)
        let index = laid.controls.lastIndex { $0.isWords ? on.shows && $0.contains(on.point) : $0.contains(hit.local) }
        return index.map { TranscriptControlRef(block: hit.index, index: $0) }
    }

    /// Where a control is, in the transcript's points from the view's top left corner.
    public func frame(of ref: TranscriptControlRef) -> CGRect? {
        guard let laid = document.cachedBlock(ref.block), laid.controls.indices.contains(ref.index) else { return nil }
        let control = laid.controls[ref.index]
        return (control.isWords ? onScreen(ref.block, laid, control.rect) : control.rect).offsetBy(dx: 0, dy: CGFloat(document.top(of: ref.block) - offset))
    }

    /// What says more where the pointer is: the block, and which of that one's.
    func tip(at point: CGPoint) -> (block: Int, tip: Int)? {
        if let control = control(at: point), let laid = document.cachedBlock(control.block), !laid.controls[control.index].tip.isEmpty {
            return (control.block, control.index)
        }
        guard let place = overhang(at: point) ?? hit(point).map({ ($0.index, $0.local) }) else { return nil }
        return document.cachedBlock(place.index)?.tipIndex(at: place.local).map { (place.index, $0) }
    }

    /// The link under a viewport point.
    public func linkRef(at point: CGPoint) -> TranscriptLinkRef? {
        guard let hit = hit(point), let laid = document.cachedBlock(hit.index) else { return nil }
        let on = onContent(hit.index, laid, hit.local)
        return on.shows ? laid.linkIndex(at: on.point).map { TranscriptLinkRef(block: hit.index, index: $0) } : nil
    }

    /// The index of the item under a viewport point (its icons that reveal on hover show). The room between two rows is neither's,
    /// but for what the one over it has there.
    public func item(at point: CGPoint) -> Int? {
        if let over = overhang(at: point) { return Int(document.blocks[over.index].item) }
        guard document.presenter.reach(width: document.context.width).contains(point.x), let hit = hit(point) else { return nil }
        let item = Int(document.blocks[hit.index].item)
        return hit.index == document.firstBlock(ofItem: item) && offset + Double(point.y) < document.head(ofItem: item) ? nil : item
    }

    /// Where block `index` ends in the page. A folded prompt's last one starts somewhere in the box that cuts it short.
    func end(of index: Int) -> Double { index + 1 < document.blockCount ? document.top(of: index + 1) : document.totalHeight }

    /// The block whose place in the gap under it (``LaidBlock/reach``) a viewport point is in: one of the last few over the
    /// block there, as what stands in the gap between two rows takes no room.
    private func overhang(at point: CGPoint) -> (index: Int, local: CGPoint)? {
        guard let hit = hit(point) else { return nil }
        for index in stride(from: min(hit.index + 1, document.blockCount - 1), through: max(0, hit.index - 3), by: -1) {
            guard let laid = document.cachedBlock(index), !laid.reach.isEmpty else { continue }
            let local = CGPoint(x: point.x, y: CGFloat(offset + Double(point.y) - end(of: index)) + laid.height)
            if laid.reach.contains(where: { $0.contains(local) }) { return (index, local) }
        }
        return nil
    }

    /// The card under a viewport point: the blocks of a code card's lines, or of an opened call (what shows only while the
    /// pointer is on its card is drawn then).
    public func card(at point: CGPoint) -> Range<Int>? {
        guard let hit = hit(point), let rects = document.cachedBlock(hit.index)?.rects else { return nil }
        let block = document.blocks[hit.index]
        switch block.kind {
        case .codeLine: return rects.last?.rect.contains(hit.local) == true ? document.lineRun(hit.index) : nil
        case .table: return rects.contains { $0.color == TranscriptPalette.clear && $0.rect.contains(hit.local) } ? hit.index..<(hit.index + 1) : nil
        case .toolHeader, .toolLine: return rects.first?.rect.contains(hit.local) == true ? document.itemRange(ofItem: Int(block.item)) : nil
        default: return nil
        }
    }

    /// The first block of the message's card under a viewport point: the button in its corner is faint until the pointer is on the card.
    public func messageCard(at point: CGPoint) -> Range<Int>? {
        guard let hit = hit(point), document.cachedBlock(hit.index)?.rects.first?.rect.contains(hit.local) == true else { return nil }
        let first = document.firstBlock(ofItem: Int(document.blocks[hit.index].item))
        return document.cachedBlock(first)?.icons.contains { $0.rests > 0 } == true ? first..<(first + 1) : nil
    }
}

extension TranscriptDocument {
    /// The control `ref` names, with its item's id (nil when the block changed since).
    public func control(_ ref: TranscriptControlRef) -> (itemID: String, control: PlacedControl)? {
        guard ref.block < blockCount, let laid = cachedBlock(ref.block), ref.index < laid.controls.count else { return nil }
        return (items[Int(blocks[ref.block].item)].id, laid.controls[ref.index])
    }
}

extension PlacedIcon {
    /// Whether the icon draws while the pointer is on its card or not: one that reveals on hover (a Shell card's Wrap
    /// lines, `.cv-shell:hover .cv-shell__wrap`) only then.
    public func isDrawn(hovered: Bool) -> Bool { !revealsOnHover || rests > 0 || hovered }

    /// How much of it draws, `card` of what its card's hover brings out and `row` of what its row's does.
    public func ink(card: Float, row: Float) -> Float { (isOffered ? row : revealsOnHover ? rests + (1 - rests) * card : 1) * (isDim ? 0.5 : 1) }
}

extension PlacedGlyph {
    /// Drawn only while the pointer brings its row out: a row's hover-only words (a message's age, `.cv-received__hover`). Not
    /// in the block's text, so never selected or copied.
    public var revealsOnHover: Bool {
        get { pad & 1 != 0 }
        set { pad = newValue ? pad | 1 : pad & ~1 }
    }

    /// Drawn while the pointer is on its row's button that swaps words (``PlacedControl/swaps``), or only while it is not. The first
    /// are not in the block's text either.
    public enum Swap: UInt16, Sendable { case none = 0, comes = 2, goes = 4 }
    public var swap: Swap {
        get { Swap(rawValue: pad & 6) ?? .none }
        set { pad = pad & ~6 | newValue.rawValue }
    }
}
