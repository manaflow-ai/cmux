import CoreGraphics
import Foundation

/// A control drawn inside a block: a card's button, a group's disclosure, a copy button, an approve or deny. The
/// presenter places it with the rest of the block; the view hit-tests it (hover, press, the pointing hand) and
/// hands `action` to the host for the block's item, which runs the same action the web pane runs.
public struct PlacedControl: Sendable {
    /// Block coordinates.
    public var rect: CGRect
    /// What the host runs, e.g. "retry", "sign-in", "toggle", "approve:<id>".
    public var action: String
    /// What VoiceOver says; empty: part of the row's other control, no button of its own.
    public var label: String
    public var radius: Float
    /// Fills drawn under the control's content while hovered and while pressed (`TranscriptPalette.clear`: none).
    public var hover: ColorIndex
    public var pressed: ColorIndex
    /// The ink of the glyphs and icons inside the control while it is hovered (a button's `:hover { color }`;
    /// `TranscriptPalette.clear`: their own).
    public var hoverInk: ColorIndex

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

extension LaidBlock {
    /// The index of the control under `point` (block coordinates), the topmost when they overlap.
    public func controlIndex(at point: CGPoint) -> Int? {
        controls.lastIndex { $0.rect.contains(point) }
    }

    /// The ink a glyph or icon at `point` takes while control `hovered` of this block is hovered: the control's
    /// `hoverInk` when the point is inside it, else nil (its own colour).
    public func hoverInk(at point: CGPoint, hovered: Int?) -> ColorIndex? {
        guard let hovered, hovered < controls.count, controls[hovered].hoverInk != TranscriptPalette.clear,
              controls[hovered].rect.contains(point) else { return nil }
        return controls[hovered].hoverInk
    }
}

extension TranscriptViewport {
    /// The control under a viewport point (only in blocks already laid out: a control is drawn, so its block is).
    public func control(at point: CGPoint) -> TranscriptControlRef? {
        guard let hit = hit(point) else { return nil }
        // An output's corner button hangs from its row's block, over the lines that scroll under it.
        if document.blocks[hit.index].kind == .toolLine {
            let head = document.itemRange(ofItem: Int(document.blocks[hit.index].item)).lowerBound
            let local = CGPoint(x: point.x, y: CGFloat(offset + Double(point.y) - document.top(of: head)))
            if let index = document.cachedBlock(head)?.controlIndex(at: local) { return TranscriptControlRef(block: head, index: index) }
        }
        guard let index = document.cachedBlock(hit.index)?.controlIndex(at: hit.local) else { return nil }
        return TranscriptControlRef(block: hit.index, index: index)
    }

    /// The index of the item under a viewport point (its icons that reveal on hover show).
    public func item(at point: CGPoint) -> Int? {
        hit(point).map { Int(document.blocks[$0.index].item) }
    }

    /// The card under a viewport point: the blocks of a code card's lines, or of an opened call (what shows only while the
    /// pointer is on its card is drawn then).
    public func card(at point: CGPoint) -> Range<Int>? {
        guard let hit = hit(point), let rects = document.cachedBlock(hit.index)?.rects else { return nil }
        let block = document.blocks[hit.index]
        switch block.kind {
        case .codeLine: return rects.last?.rect.contains(hit.local) == true ? document.lineRun(hit.index) : nil
        case .toolHeader, .toolLine: return rects.first?.rect.contains(hit.local) == true ? document.itemRange(ofItem: Int(block.item)) : nil
        default: return nil
        }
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
    public func isDrawn(hovered: Bool) -> Bool { !revealsOnHover || hovered }
}

extension PlacedGlyph {
    /// Drawn only while the pointer is over its item: a row's hover-only words (a received message's age,
    /// `.cv-received__hover`). Not in the block's text, so never selected or copied.
    public var revealsOnHover: Bool {
        get { pad & 1 != 0 }
        set { pad = newValue ? pad | 1 : pad & ~1 }
    }

    public func isDrawn(item: Int, hovered: Int?) -> Bool { !revealsOnHover || hovered == item }
}
