import CoreGraphics
import Foundation

/// Edits anywhere in the transcript, for a host that keeps an ordered list of rows and is told what changed in it. An
/// edit costs what it touches and what stands after it: near the newest rows, where a running turn changes, that is a
/// few blocks however long the chat is.
extension TranscriptDocument {
    /// Blocks after an edit whose heights are taken off and put back; more are summed again whole.
    private static let tail = 4096

    /// Replaces items `range` with `new` (either may be empty). The blocks of every other item keep their layouts and
    /// heights; the first item after the edit is laid out again when what stands above it changed its kind, which its
    /// gap is drawn from.
    public func splice(_ range: Range<Int>, with new: [TranscriptItem]) {
        guard !range.isEmpty || !new.isEmpty else { return }
        defer { foldBoxes() }
        let start = range.lowerBound < itemStarts.count ? itemStarts[range.lowerBound] : blocks.count
        let end = range.upperBound < itemStarts.count ? itemStarts[range.upperBound] : blocks.count
        let above = range.upperBound > 0 && range.upperBound < items.count ? items[range.upperBound - 1] : nil
        var scanned: [Block] = [], starts: [Int] = []
        starts.reserveCapacity(new.count)
        for (offset, item) in new.enumerated() {
            starts.append(start + scanned.count)
            var own: [Block] = []
            BlockScanner.scan(item: item, itemIndex: Int32(range.lowerBound + offset), from: 0, fence: nil,
                              foldLines: presenter.toolFoldLines, trims: presenter.trimsFences, into: &own)
            markItemEdges(&own, item: range.lowerBound + offset)
            scanned += own
        }
        let moved = new.count - range.count, delta = scanned.count - (end - start)
        items.replaceSubrange(range, with: new)
        lineRuns.splice(range, count: new.count)
        itemStarts.replaceSubrange(range, with: starts)
        if delta != 0 { for later in (range.lowerBound + new.count)..<itemStarts.count { itemStarts[later] += delta } }
        blocks.replaceSubrange(start..<end, with: scanned)
        let after = start + scanned.count
        if moved != 0 { for index in after..<blocks.count { blocks[index].item += Int32(moved) } }
        exact.replaceSubrange(start..<end, with: repeatElement(false, count: scanned.count))
        moveLayouts(from: start, oldEnd: end, delta: delta)
        setHeights(start..<end, count: scanned.count)
        // A layout under way in the background was of blocks at their old places: none of them lands.
        epoch &+= 1
        revisions.removeAll(keepingCapacity: true)
        let next = range.lowerBound + new.count
        guard next < items.count, after < blocks.count else { return }
        let below = next > 0 ? items[next - 1] : nil
        guard above?.role != below?.role || above?.kind != below?.kind else { return }
        markStale(after)
        heights.set(after, estimate(after))
    }

    /// Adds text to the end of item `index` (a streamed reply with rows under it): re-scans from its last block, and
    /// the blocks after it keep their layouts and heights.
    public func appendText(_ bytes: [UInt8], toItem index: Int) {
        guard items.indices.contains(index), !bytes.isEmpty else { return }
        guard index + 1 < items.count else { return appendText(bytes) }
        guard items[index].kind == .text || items[index].kind == .thought, blocks.count - itemStarts[index + 1] <= Self.tail else {
            var item = items[index]
            item.text.append(contentsOf: bytes)
            return splice(index..<(index + 1), with: [item])
        }
        items[index].text.append(contentsOf: bytes)
        let end = itemStarts[index + 1], count = blocks.count
        let under = (blocks: Array(blocks[end...]), exact: Array(exact[end...]), heights: (end..<count).map { heights.height($0) },
                     laid: (end..<count).map { cache.removeValue(forKey: $0) })
        blocks.removeSubrange(end...)
        exact.removeSubrange(end...)
        heights.removeLast(count - end)
        rescanTail(of: index)
        let delta = blocks.count - end
        for (offset, laid) in under.laid.enumerated() {
            if let laid { cache[blocks.count + offset] = laid }
        }
        blocks += under.blocks
        exact += under.exact
        for height in under.heights { heights.append(height) }
        if delta != 0 { for later in (index + 1)..<itemStarts.count { itemStarts[later] += delta } }
        foldBoxes()
    }

    /// The kept layouts at their blocks' new places; those of blocks `start ..< oldEnd` are dropped.
    private func moveLayouts(from start: Int, oldEnd: Int, delta: Int) {
        if delta == 0 {
            for index in start..<oldEnd { cache[index] = nil }
            return
        }
        let moving = cache.keys.filter { $0 >= start }
        let laid = moving.compactMap { index in cache.removeValue(forKey: index).map { (index, $0) } }
        for (index, block) in laid where index >= oldEnd { cache[index + delta] = block }
    }

    /// Estimated heights for `count` new blocks where `old` were, the heights after them kept.
    private func setHeights(_ old: Range<Int>, count: Int) {
        let fresh = (old.lowerBound..<(old.lowerBound + count)).map { estimate($0) }
        if heights.count - old.upperBound <= Self.tail {
            let under = (old.upperBound..<heights.count).map { heights.height($0) }
            heights.removeLast(heights.count - old.lowerBound)
            for height in fresh { heights.append(height) }
            for height in under { heights.append(height) }
        } else {
            var all = heights.heights
            all.replaceSubrange(old, with: fresh)
            heights.rebuild(all)
        }
    }
}
