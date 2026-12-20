import AppKit
#if DEBUG || CMUX_BENCH_HOOKS
import CmuxMetalTranscript
import CmuxMetalTranscriptCore

extension MetalTranscriptNSView {
    /// `items` again after the feed rebuilt them (a page of older records joined the chat). What still stands in
    /// place is changed in place (replace, append); otherwise they are set again with the reader's place and
    /// selection kept by item id: a reader at the bottom stays there, one reading back stays on the same item at the
    /// same depth in it, and a selection stays on its text.
    func setItemsKeepingPlace(_ items: [TranscriptItem]) {
        let document = surface.document, viewport = surface.viewport
        let old = document.items
        if !old.isEmpty, items.count >= old.count, zip(old, items).allSatisfy({ $0.id == $1.id }) {
            for index in old.indices where !Self.same(old[index], items[index]) { replaceItem(at: index, with: items[index]) }
            if items.count > old.count { append(Array(items[old.count...])) }
            return
        }
        let following = old.isEmpty || viewport.isAtBottom
        /// A position as its item's id, its block's place in the item, and its index in the block.
        func kept(_ position: TranscriptPosition) -> (id: String, block: Int, index: Int)? {
            guard position.block < document.blockCount else { return nil }
            let item = Int(document.blocks[position.block].item)
            return (old[item].id, position.block - document.firstBlock(ofItem: item), position.index)
        }
        var place: (id: String, within: Double)?
        if !following, document.blockCount > 0 {
            let item = Int(document.blocks[viewport.anchorBlock].item)
            place = (old[item].id, viewport.offset - document.top(of: document.firstBlock(ofItem: item)))
        }
        let selection = surface.selection.flatMap { selection in
            kept(selection.anchor).flatMap { anchor in kept(selection.focus).map { (anchor, $0) } }
        }
        setItems(items)
        let indices = Dictionary(items.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        func restored(_ kept: (id: String, block: Int, index: Int)) -> TranscriptPosition? {
            guard let item = indices[kept.id] else { return nil }
            let blocks = document.itemRange(ofItem: item), block = blocks.lowerBound + kept.block
            return blocks.contains(block) ? TranscriptPosition(block: block, index: kept.index) : nil
        }
        if let selection, let anchor = restored(selection.0), let focus = restored(selection.1) {
            surface.selection = TranscriptSelection(anchor: anchor, focus: focus)
        }
        if let place, let item = indices[place.id] {
            viewport.followsBottom = false
            surface.setOffset(document.top(of: document.firstBlock(ofItem: item)) + place.within, byReader: false)
        } else {
            scrollToBottom()
        }
        setNeedsRedraw()
    }

    private static func same(_ a: TranscriptItem, _ b: TranscriptItem) -> Bool {
        a.id == b.id && a.kind == b.kind && a.role == b.role && a.status == b.status && a.title == b.title
            && a.imageSize == b.imageSize && a.text == b.text
    }
}
#endif
