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
    /// Which of the row's own spots it is on, in one its page laid out (``PlacedControl/spot``).
    public var spot: Int?
    /// The address of the link it is on.
    public var link: String?
    /// The selected text, when it was selected before the click and that is on it.
    public var selected: String?

    public init(item: String, place: String? = nil, action: String? = nil, link: String? = nil, selected: String? = nil) {
        self.item = item; self.place = place; self.action = action; self.link = link; self.selected = selected
    }
}

/// What a right click does to the selection, as in a browser.
public enum TranscriptMenuSelection: Equatable, Sendable {
    /// It is on what is selected, or on a button: that stays selected.
    case stays(onIt: Bool)
    /// It is on a word or a link, which is selected now.
    case takes(TranscriptSelection)
    /// It is beside the words: nothing is selected, and a caret stands at the ones nearest to it, in a row.
    case clears(TranscriptPosition?)
}

extension TranscriptViewport {
    /// What a right click at `point` does to `selection`: a link's words are selected whole, of any others the word under it.
    public func menuSelection(at point: CGPoint, now selection: TranscriptSelection?) -> TranscriptMenuSelection {
        if let on = control(at: point), let control = document.control(on)?.control, !control.isWords, !control.isStill || document.isButton(block: on.block) { return .stays(onIt: false) }
        let position = position(at: point)
        if let position, selection?.contains(position) == true { return .stays(onIt: true) }
        guard isText(at: point), let position else { return .clears(item(at: point) == nil ? nil : position) }
        if let hit = hit(point), let laid = document.cachedBlock(hit.index), let link = laid.linkWords(at: onContent(hit.index, laid, hit.local).point) {
            return .takes(TranscriptSelection(anchor: TranscriptPosition(block: hit.index, index: link.location),
                                              focus: TranscriptPosition(block: hit.index, index: NSMaxRange(link))))
        }
        let word = document.unit(at: position, .word)
        return .takes(TranscriptSelection(anchor: word.lower, focus: word.upper))
    }

    /// What a right click at `point` is on, `selection` what was selected there before it (nil: nothing); nil on no row.
    public func pointed(at point: CGPoint, selection: TranscriptSelection?) -> TranscriptPointed? {
        guard let index = item(at: point), let hit = hit(point) else { return nil }
        let item = document.items[index], block = document.blocks[hit.index]
        var pointed = TranscriptPointed(item: item.id)
        // A button in the gap under a row is that row's, whatever block the point is over.
        if Int(block.item) == index { pointed.place = item.leaf(of: block)?.code?.place }
        let control = control(at: point).flatMap { document.control($0)?.control }
        pointed.action = control.flatMap { $0.isStill ? nil : $0.action }
        pointed.spot = control?.spot
        pointed.link = link(at: point)
        if let text = selection?.text(in: document), !text.isEmpty { pointed.selected = text }
        return pointed
    }
}
