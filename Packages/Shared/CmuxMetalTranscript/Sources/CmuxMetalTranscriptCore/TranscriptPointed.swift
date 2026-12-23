import CoreGraphics
import Foundation

/// What a right click is on, for a host with a menu of its own.
public struct TranscriptPointed: Equatable, Sendable {
    /// The row's id.
    public var item: String
    /// The code card it is on, by its place in the row.
    public var place: String?
    /// The action of the control it is on (a chip, a picture, a fold).
    public var action: String?
    /// The address of the link it is on.
    public var link: String?
    /// The selected text, when it is on that.
    public var selected: String?

    public init(item: String, place: String? = nil, action: String? = nil, link: String? = nil, selected: String? = nil) {
        self.item = item; self.place = place; self.action = action; self.link = link; self.selected = selected
    }
}

extension TranscriptViewport {
    /// What a right click at `point` selects, as a page does: the word under it, or a link's words. nil when it is on the selection
    /// already, on a control or on no text: what is selected stays so.
    public func menuSelection(at point: CGPoint, now selection: TranscriptSelection?) -> TranscriptSelection? {
        guard control(at: point) == nil, isText(at: point), let position = position(at: point), selection?.contains(position) != true else { return nil }
        if let hit = hit(point), let laid = document.cachedBlock(hit.index), let link = laid.linkWords(at: onContent(hit.index, laid, hit.local).point) {
            return TranscriptSelection(anchor: TranscriptPosition(block: hit.index, index: link.location),
                                       focus: TranscriptPosition(block: hit.index, index: NSMaxRange(link)))
        }
        let word = document.unit(at: position, .word)
        return TranscriptSelection(anchor: word.lower, focus: word.upper)
    }

    /// What a right click at `point` is on, with `selection` as it left it; nil on no row.
    public func pointed(at point: CGPoint, selection: TranscriptSelection?) -> TranscriptPointed? {
        guard let index = item(at: point), let hit = hit(point) else { return nil }
        let item = document.items[index], block = document.blocks[hit.index]
        var pointed = TranscriptPointed(item: item.id)
        // A button in the gap under a row is that row's, whatever block the point is over.
        if Int(block.item) == index { pointed.place = item.leaf(of: block)?.code?.place }
        let control = control(at: point).flatMap { document.control($0)?.control }
        pointed.action = control?.action
        pointed.link = link(at: point)
        if let selection, !selection.isEmpty, let position = position(at: point),
           selection.contains(position) || control == nil && (selection.lower.block...selection.upper.block).contains(position.block) {
            let text = selection.text(in: document)
            pointed.selected = text.isEmpty ? nil : text
        }
        return pointed
    }
}
