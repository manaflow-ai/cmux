import CoreGraphics

/// A link or a chip that something can stand beside (a page's hover card): all of its box, whatever lines it is on.
public struct PlacedAnchor: Equatable, Sendable {
    public var on: PointerTarget
    /// Block coordinates.
    public var rect: CGRect

    public init(on target: PointerTarget, rect: CGRect) { on = target; self.rect = rect }
}

/// One of them on screen, for a host with a card for what it names.
public struct TranscriptAnchor: Equatable, Sendable {
    /// Which it is: the item, which of that one's blocks, and which of the block's.
    public struct ID: Equatable, Sendable {
        public var item: String, block: Int, on: PointerTarget
    }

    public var id: ID
    /// What a right click there is on; of words that do nothing of their own, their row.
    public var pointed: TranscriptPointed
    /// Its box, in the transcript's points from the view's top left corner, and how far down the words it is among go.
    public var rect: CGRect, foot: CGFloat
}

extension TranscriptViewport {
    /// What is under `point` that a card can stand beside.
    public func anchor(at point: CGPoint) -> TranscriptAnchor? {
        if let words = words(at: point) { return anchor(.words(words.index), in: words.block) }
        if let control = control(at: point) { return anchor(.control(control.index), in: control.block) }
        return linkRef(at: point).flatMap { anchor(.link($0.index), in: $0.block) }
    }

    /// Where `id` is now; nil once it is gone.
    public func anchor(_ id: TranscriptAnchor.ID) -> TranscriptAnchor? {
        guard let item = document.items.firstIndex(where: { $0.id == id.item }) else { return nil }
        let blocks = document.itemRange(ofItem: item)
        return id.block < blocks.count ? anchor(id.on, in: blocks.lowerBound + id.block) : nil
    }

    /// The words with a card of their own under `point` (``PointerTarget/words(_:)``).
    public func words(at point: CGPoint) -> TranscriptLinkRef? {
        guard let hit = hit(point), let laid = document.cachedBlock(hit.index) else { return nil }
        for anchor in laid.anchors where anchor.rect.contains(hit.local) {
            if case .words(let index) = anchor.on { return TranscriptLinkRef(block: hit.index, index: index) }
        }
        return nil
    }

    private func anchor(_ target: PointerTarget, in index: Int) -> TranscriptAnchor? {
        guard let laid = document.cachedBlock(index), let placed = laid.anchors.first(where: { $0.on == target }) else { return nil }
        let item = Int(document.blocks[index].item), top = CGFloat(document.top(of: index) - offset)
        var pointed = TranscriptPointed(item: document.items[item].id)
        switch target {
        case .control(let control): (pointed.action, pointed.spot) = (laid.controls[control].action, laid.controls[control].spot)
        case .link(let link): pointed.link = laid.links[link]
        case .words: break
        }
        return TranscriptAnchor(id: TranscriptAnchor.ID(item: pointed.item, block: index - document.firstBlock(ofItem: item), on: target), pointed: pointed,
                                rect: onScreen(index, laid, placed.rect).offsetBy(dx: 0, dy: top), foot: top + foot(of: placed, in: index, laid))
    }

    /// How far down the paragraph, the list item or the cell that `anchor` of block `index` is in goes. A line of its own, and words
    /// as they were typed, are none of these.
    private func foot(of anchor: PlacedAnchor, in index: Int, _ laid: LaidBlock) -> CGFloat {
        let block = document.blocks[index], item = document.items[Int(block.item)]
        guard let leaf = item.leaf(of: block), leaf.typed == nil else { return anchor.rect.maxY }
        if case .table = leaf.kind { return anchor.rect.maxY + 8 }
        // An item's own words, in no paragraph, go on with what is nested in it.
        if leaf.own, index + 1 < document.blockCount, document.blocks[index + 1].item == block.item,
           item.leaf(of: document.blocks[index + 1])?.within.starts(with: leaf.within) == true {
            return CGFloat(end(of: index + 1) - document.top(of: index))
        }
        return laid.lines.map(\.bottom).max() ?? anchor.rect.maxY
    }
}
