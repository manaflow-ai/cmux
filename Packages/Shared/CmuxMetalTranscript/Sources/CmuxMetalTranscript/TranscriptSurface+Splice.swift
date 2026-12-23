import CmuxMetalTranscriptCore

/// Edits anywhere in the transcript (``TranscriptDocument/splice(_:with:)``): the reader stays on the text they were
/// reading, and a selection on its words.
extension TranscriptSurface {
    public func splice(_ range: Range<Int>, with items: [TranscriptItem]) {
        guard !range.isEmpty || !items.isEmpty else { return }
        let anchor = viewport.anchorBlock, before = document.totalHeight
        let start = range.lowerBound < document.items.count ? document.firstBlock(ofItem: range.lowerBound) : document.blockCount
        let end = range.upperBound < document.items.count ? document.firstBlock(ofItem: range.upperBound) : document.blockCount
        let blocks = document.blockCount, held = held(by: start..<end)
        document.splice(range, with: items)
        let count = document.blockCount - blocks + (end - start)
        hoveredControl = nil // block indices after the edit moved
        (hoveredLink, hoveredWords) = (nil, nil)
        controlPressed = false
        selection = selection?.replacingBlocks(start..<end, with: count)
        drag = drag?.replacingBlocks(start..<end, with: count)
        caret = caret?.replacingBlocks(start..<end, with: count)
        visibleChanged()
        // Rows put in or changed over the reader's top row push it down by what they add; the row itself changed in
        // place keeps its top.
        if let held {
            restore(held, near: range.lowerBound..<(range.lowerBound + items.count))
        } else if end <= anchor {
            viewport.applyHeightChange(block: start, delta: document.totalHeight - before, anchor: anchor + 1)
        }
        viewport.contentChanged()
        setNeedsDraw()
    }

    /// The reader's place, when the block at the view's top is one of `edited`. That row may come back with others put in over it: it is
    /// sent again for the gap over it as a chat's older rows come in, and the reader was left at the oldest of those instead.
    func held(by edited: Range<Int>) -> TranscriptViewport.ReadingAnchor? {
        !viewport.followsBottom && edited.contains(viewport.anchorBlock) ? viewport.readingAnchor : nil
    }

    /// Puts the reader back after an edit that left items `edited` where the row they were on was.
    func restore(_ held: TranscriptViewport.ReadingAnchor, near edited: Range<Int>) {
        viewport.restore(held, among: max(0, edited.lowerBound - 8)..<min(document.items.count, edited.upperBound + 8))
    }

    /// Leaves `range` of item `index` are `new` now (``TranscriptDocument/replaceLeaves(ofItem:_:with:)``).
    public func replaceLeaves(ofItem index: Int, _ range: Range<Int>, with new: RichText) {
        let anchor = viewport.anchorBlock, before = document.totalHeight
        guard let (old, count) = document.replaceLeaves(ofItem: index, range, with: new) else { return }
        hoveredControl = nil // which of its controls and links is under the pointer is read again
        (hoveredLink, hoveredWords) = (nil, nil)
        selection = selection?.replacingBlocks(old, with: count)
        drag = drag?.replacingBlocks(old, with: count)
        caret = caret?.replacingBlocks(old, with: count)
        visibleChanged()
        if old.upperBound <= anchor { viewport.applyHeightChange(block: old.lowerBound, delta: document.totalHeight - before, anchor: anchor) }
        viewport.contentChanged()
        setNeedsDraw()
    }

    public func appendText(_ text: [UInt8], toItem index: Int) {
        guard index + 1 < document.items.count else { return appendText(text) }
        let anchor = viewport.anchorBlock, before = document.totalHeight
        let old = document.itemRange(ofItem: index)
        document.appendText(text, toItem: index)
        let count = document.itemRange(ofItem: index).count
        selection = selection?.replacingBlocks(old, with: count)
        drag = drag?.replacingBlocks(old, with: count)
        caret = caret?.replacingBlocks(old, with: count)
        visibleChanged()
        if old.upperBound <= anchor { viewport.applyHeightChange(block: old.lowerBound, delta: document.totalHeight - before, anchor: anchor) }
        viewport.contentChanged()
        setNeedsDraw()
    }
}
