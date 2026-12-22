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

    /// Leaves `range` of item `index` are `new` now: the host that read the reply (``TranscriptItem/leaves``) says what changed
    /// in it. Blocks drawn as they were keep their layouts and heights, so a chunk of a streamed reply costs its own words,
    /// and an answer about one paragraph that paragraph. Returns the blocks that went and how many came for them.
    @discardableResult
    public func replaceLeaves(ofItem index: Int, _ range: Range<Int>, with new: RichText) -> (blocks: Range<Int>, count: Int)? {
        guard items.indices.contains(index), let leaves = items[index].leaves?.count, range.upperBound <= leaves else { return nil }
        let own = itemRange(ofItem: index), still = Self.unchanged(items[index], range, new), level = new.leaves.count == range.count
        let first = range.lowerBound + (still.leaves.firstIndex(of: false) ?? still.leaves.count)
        if level, first == range.upperBound { return nil }
        // The first block of leaf `first`, found by halves, and past its lines that stay.
        var low = own.lowerBound, high = own.upperBound
        while low < high {
            let middle = (low + high) / 2
            if Int(blocks[middle].extra) >= first { high = middle } else { low = middle + 1 }
        }
        defer { foldBoxes() }
        let start = low + still.lines, old = Array(blocks[start..<own.upperBound])
        Self.replace(&items[index], range, new)
        var fresh: [Block] = []
        BlockScanner.scan(items[index].leaves ?? [], items[index].text, itemIndex: Int32(index), from: first, into: &fresh)
        fresh.removeFirst(min(still.lines, fresh.count))
        if fresh.isEmpty, start == own.lowerBound { fresh.append(Block(item: Int32(index), kind: .paragraph, start: 0, end: 0)) }
        if start == own.lowerBound { fresh[0].flags.insert(.firstInItem) }
        if !fresh.isEmpty { fresh[fresh.count - 1].flags.insert(.lastInItem) }
        // By new block: the old one it is drawn the same as.
        var kept = [Int?](repeating: nil, count: fresh.count), from = 0
        if level {
            for (offset, block) in fresh.enumerated() {
                let leaf = Int(block.extra)
                while from < old.count, old[from].extra < block.extra { from += 1 }
                guard from < old.count, old[from].extra == block.extra, leaf >= range.upperBound || still.leaves[leaf - range.lowerBound] else { continue }
                if old[from].flags == block.flags { kept[offset] = start + from }
                from += 1
            }
        }
        // A layout under way in the background was of the old words: it does not land on a block that looks the same.
        if zip(old, fresh).enumerated().contains(where: { kept[$0.offset] != start + $0.offset && Self.same($0.element.0, $0.element.1) }) {
            revisions[Int32(index), default: 0] &+= 1
        }
        lineRuns.forget(item: index, from: max(0, start - 1 - own.lowerBound))
        let delta = fresh.count - old.count
        let laid = kept.map { $0.flatMap { cache[$0] } }, was = kept.map { $0.map { (exact: exact[$0], height: heights.height($0)) } }
        blocks.replaceSubrange(start..<own.upperBound, with: fresh)
        exact.replaceSubrange(start..<own.upperBound, with: was.map { $0?.exact ?? false })
        moveLayouts(from: start, oldEnd: own.upperBound, delta: delta)
        for (offset, laid) in laid.enumerated() { if let laid { cache[start + offset] = laid } }
        setHeights(start..<own.upperBound, count: fresh.count)
        for (offset, was) in was.enumerated() { if let was { heights.set(start + offset, was.height) } }
        if delta != 0 { for later in (index + 1)..<max(index + 1, itemStarts.count) { itemStarts[later] += delta } }
        // The block before: the item's last no more, or its last now.
        var touched = start
        if start > own.lowerBound, blocks[start - 1].flags.contains(.lastInItem) != fresh.isEmpty {
            touched -= 1
            if fresh.isEmpty { blocks[touched].flags.insert(.lastInItem) } else { blocks[touched].flags.remove(.lastInItem) }
            markStale(touched)
            heights.set(touched, estimate(touched))
        }
        var tail = 0
        while tail < kept.count, kept[kept.count - 1 - tail] == own.upperBound - 1 - tail { tail += 1 }
        return (touched..<(own.upperBound - tail), start - touched + fresh.count - tail)
    }

    /// By leaf of `range`, whether `new` has the same one in its place (only as far as the first that differs when their
    /// number does); and how many lines of the first one that differs stay (a fence that grew).
    private static func unchanged(_ item: TranscriptItem, _ range: Range<Int>, _ new: RichText) -> (leaves: [Bool], lines: Int) {
        guard let leaves = item.leaves else { return ([], 0) }
        return item.text.withUnsafeBufferPointer { old in
            new.text.withUnsafeBufferPointer { fresh in
                /// How many bytes both start with.
                func common(_ a: RichLeaf, _ b: RichLeaf) -> Int {
                    let count = min(a.end - a.start, b.end - b.start)
                    guard count > 0, let left = old.baseAddress, let right = fresh.baseAddress else { return 0 }
                    if memcmp(left + a.start, right + b.start, count) == 0 { return count }
                    return (0..<count).first { old[a.start + $0] != fresh[b.start + $0] } ?? count
                }
                var same: [Bool] = [], lines = 0, met = false
                for (offset, place) in range.enumerated() where offset < new.leaves.count {
                    let a = leaves[place], b = new.leaves[offset], frames = a.frames(as: b), length = a.end - a.start
                    let equal = frames && length == b.end - b.start && common(a, b) == length
                    same.append(equal)
                    guard !equal, !met else { continue }
                    met = true
                    if frames, case .code = a.kind {
                        for byte in old[a.start..<a.start + common(a, b)] where byte == 0x0A { lines += 1 }
                    }
                    if new.leaves.count != range.count { break }
                }
                return (same, lines)
            }
        }
    }

    /// Puts `new` in the place of `item`'s leaves, moving its words rather than copying them.
    private static func replace(_ item: inout TranscriptItem, _ range: Range<Int>, _ new: RichText) {
        var rich = RichText()
        swap(&rich.text, &item.text)
        rich.leaves = item.leaves ?? []
        item.leaves = nil
        rich.replace(range, with: new)
        item.leaves = rich.leaves
        swap(&rich.text, &item.text)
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
