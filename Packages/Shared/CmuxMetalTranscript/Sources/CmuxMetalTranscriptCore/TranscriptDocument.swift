import CoreGraphics
import CoreText
import Foundation

/// The transcript as the renderer sees it: items, their blocks, every block's height (exact once laid out,
/// estimated before), and a cache of laid-out blocks near the viewport.
///
/// Owned by the main thread. Layout runs on the main thread only for blocks a frame needs that the background has
/// not laid out yet; the background queue lays out what is near the viewport ahead of time. A background result
/// lands only if its block is unchanged and the width is the same.
public final class TranscriptDocument {
    public private(set) var items: [TranscriptItem] = []
    public private(set) var blocks: [Block] = []
    /// The index of each item's first block.
    private var itemStarts: [Int] = []
    public private(set) var heights = HeightIndex()
    private var exact: [Bool] = []
    private var cache: [Int: LaidBlock] = [:]
    private var epoch: UInt64 = 0
    public private(set) var context: BlockLayoutContext
    private let queue = DispatchQueue(label: "dev.cmux.metal-transcript.layout", qos: .userInitiated)
    private var prefetchToken: UInt64 = 0
    private var lineHeights: (body: Double, mono: Double, small: Double)

    /// Counters a bench reads.
    public private(set) var stats = Stats()
    public struct Stats {
        public var syncLayouts = 0
        public var syncLayoutMs = 0.0
        public var backgroundLayouts = 0
        public var scanMs = 0.0
    }

    public init(metrics: TranscriptMetrics, fonts: TranscriptFonts? = nil, width: CGFloat = 600) {
        let fonts = fonts ?? TranscriptFonts(metrics: metrics)
        context = BlockLayoutContext(width: width, metrics: metrics, fonts: fonts)
        lineHeights = (0, 0, 0)
        lineHeights = (lineHeight(fonts.body), lineHeight(fonts.mono), lineHeight(fonts.small))
    }

    private func lineHeight(_ font: CTFont) -> Double {
        Double(ceil((CTFontGetAscent(font) + CTFontGetDescent(font)) * context.metrics.lineSpacing))
    }

    public var totalHeight: Double { heights.total }
    public var blockCount: Int { blocks.count }

    // MARK: Content

    public func setItems(_ newItems: [TranscriptItem]) {
        let started = CFAbsoluteTimeGetCurrent()
        items = newItems
        blocks = []
        blocks.reserveCapacity(newItems.count * 3)
        itemStarts = []
        itemStarts.reserveCapacity(newItems.count)
        for index in newItems.indices { scanItem(index, from: 0, fence: nil) }
        stats.scanMs = (CFAbsoluteTimeGetCurrent() - started) * 1000
        resetLayout()
    }

    /// Appends items (a new turn): O(their size).
    public func append(_ newItems: [TranscriptItem]) {
        for item in newItems {
            if let last = blocks.indices.last {
                blocks[last].flags.remove(.lastInItem)
                markStale(last)
                heights.set(last, estimate(last))
            }
            items.append(item)
            let firstNew = blocks.count
            scanItem(items.count - 1, from: 0, fence: nil)
            for index in firstNew..<blocks.count { heights.append(estimate(index)); exact.append(false) }
        }
    }

    /// Appends text to the newest item (a streamed answer): re-scans from its last block only.
    public func appendText(_ bytes: [UInt8]) {
        guard !items.isEmpty, !bytes.isEmpty else { return }
        let itemIndex = items.count - 1
        items[itemIndex].text.append(contentsOf: bytes)
        switch items[itemIndex].kind {
        case .text, .thought: rescanTail(of: itemIndex)
        case .tool, .diff, .image: replaceItem(at: itemIndex, with: items[itemIndex])
        }
    }

    /// Replaces an item (a tool call's status or output changed). The newest item re-scans its tail; others
    /// re-scan whole and shift the blocks after them.
    public func replaceItem(at index: Int, with item: TranscriptItem) {
        items[index] = item
        let start = itemStarts[index]
        let end = index + 1 < itemStarts.count ? itemStarts[index + 1] : blocks.count
        var scanned: [Block] = []
        BlockScanner.scan(item: item, itemIndex: Int32(index), from: 0, fence: nil,
                          foldLines: context.metrics.toolFoldLines, into: &scanned)
        markItemEdges(&scanned)
        blocks.replaceSubrange(start..<end, with: scanned)
        let delta = scanned.count - (end - start)
        if delta != 0 { for later in (index + 1)..<itemStarts.count { itemStarts[later] += delta } }
        // Heights after `start` shift: rebuild (O(n), only for edits that are not the newest item's).
        var newHeights = heights.heights
        newHeights.replaceSubrange(start..<end, with: scanned.indices.map { _ in 0.0 })
        exact.replaceSubrange(start..<end, with: scanned.map { _ in false })
        heights.rebuild(newHeights)
        for i in start..<(start + scanned.count) { heights.set(i, estimate(i)) }
        shiftCache(from: start, oldEnd: end, delta: delta)
    }

    private func rescanTail(of itemIndex: Int) {
        let start = itemStarts[itemIndex]
        let lastBlock = blocks.count - 1
        guard lastBlock >= start else {
            blocks.removeSubrange(start...)
            scanItem(itemIndex, from: 0, fence: nil, appendStart: false)
            for index in start..<blocks.count { heights.append(estimate(index)); exact.append(false) }
            return
        }
        let resume = BlockScanner.resumePoint(for: blocks[lastBlock], item: items[itemIndex])
        blocks.removeLast()
        heights.removeLast(1)
        exact.removeLast()
        cache[lastBlock] = nil
        let firstNew = blocks.count
        var scanned: [Block] = []
        // The scanner reads `blocks.last` to know whether a resumed fence already has lines: hand it the item's.
        if firstNew > start { scanned.append(blocks[firstNew - 1]) }
        BlockScanner.scan(item: items[itemIndex], itemIndex: Int32(itemIndex), from: resume.offset, fence: resume.fence,
                          foldLines: context.metrics.toolFoldLines, into: &scanned)
        if firstNew > start {
            // A closing fence may have flagged the carried block; keep that change.
            blocks[firstNew - 1] = scanned.removeFirst()
        }
        blocks.append(contentsOf: scanned)
        // Only the new tail's flags change: the blocks before it were never the item's last.
        for index in firstNew..<blocks.count { blocks[index].flags.subtract([.firstInItem, .lastInItem]) }
        if firstNew == start, start < blocks.count { blocks[start].flags.insert(.firstInItem) }
        if blocks.count > start { blocks[blocks.count - 1].flags.insert(.lastInItem) }
        for index in firstNew..<blocks.count { heights.append(estimate(index)); exact.append(false) }
    }

    private func scanItem(_ index: Int, from: Int, fence: BlockScanner.FenceState?, appendStart: Bool = true) {
        if appendStart { itemStarts.append(blocks.count) }
        let start = blocks.count
        BlockScanner.scan(item: items[index], itemIndex: Int32(index), from: from, fence: fence,
                          foldLines: context.metrics.toolFoldLines, into: &blocks)
        if blocks.count == start {
            // An empty item still takes a block, so it has a place (an empty streamed answer).
            blocks.append(Block(item: Int32(index), kind: .paragraph, start: 0, end: 0))
        }
        markItemEdges(start: start)
    }

    private func markItemEdges(start: Int) {
        guard start < blocks.count else { return }
        for index in start..<blocks.count { blocks[index].flags.subtract([.firstInItem, .lastInItem]) }
        blocks[start].flags.insert(.firstInItem)
        blocks[blocks.count - 1].flags.insert(.lastInItem)
    }

    private func markItemEdges(_ list: inout [Block]) {
        if list.isEmpty, let item = items.indices.last { list.append(Block(item: Int32(item), kind: .paragraph, start: 0, end: 0)) }
        guard !list.isEmpty else { return }
        list[0].flags.insert(.firstInItem)
        list[list.count - 1].flags.insert(.lastInItem)
    }

    private func markStale(_ index: Int) {
        cache[index] = nil
        exact[index] = false
    }

    private func shiftCache(from start: Int, oldEnd: Int, delta: Int) {
        var moved: [Int: LaidBlock] = [:]
        for (index, laid) in cache {
            if index < start { moved[index] = laid } else if index >= oldEnd { moved[index + delta] = laid }
        }
        cache = moved
    }

    // MARK: Layout

    /// A new width (or text size): every block is estimated again and laid out again as it is shown.
    public func setWidth(_ width: CGFloat) {
        guard abs(width - context.width) > 0.5 else { return }
        context.width = width
        resetLayout()
    }

    private func resetLayout() {
        epoch &+= 1
        cache.removeAll(keepingCapacity: true)
        exact = [Bool](repeating: false, count: blocks.count)
        var estimates = [Double](repeating: 0, count: blocks.count)
        for index in blocks.indices { estimates[index] = estimate(index) }
        heights.rebuild(estimates)
    }

    public func isLaidOut(_ index: Int) -> Bool { cache[index] != nil }

    /// The laid-out block, laying it out now when the background has not (counted in `stats.syncLayouts`).
    /// `heightDelta` is how much the block's height changed (its estimate was replaced).
    public func laidBlock(_ index: Int) -> (block: LaidBlock, heightDelta: Double) {
        if let laid = cache[index] { return (laid, 0) }
        let started = CFAbsoluteTimeGetCurrent()
        let (block, item) = snapshot(index)
        let laid = BlockLayout.layout(block, item: item, context: context)
        stats.syncLayouts += 1
        stats.syncLayoutMs += (CFAbsoluteTimeGetCurrent() - started) * 1000
        cache[index] = laid
        exact[index] = true
        return (laid, heights.set(index, Double(laid.height)))
    }

    public func cachedBlock(_ index: Int) -> LaidBlock? { cache[index] }

    /// Lays out `indices` (those not yet laid out) on the background queue, then calls `apply` on the main thread
    /// with each landed block's index and height change. A newer prefetch supersedes an older one.
    public func prefetch(_ indices: [Int], apply: @escaping ([(Int, Double)]) -> Void) {
        let wanted = indices.filter { $0 >= 0 && $0 < blocks.count && cache[$0] == nil }
        guard !wanted.isEmpty else { return }
        tokenLock.lock()
        prefetchToken &+= 1
        let token = prefetchToken
        tokenLock.unlock()
        let epoch = epoch
        let context = context
        let jobs = wanted.map { index -> (Int, Block, TranscriptItem) in
            let (block, item) = snapshot(index)
            return (index, block, item)
        }
        let originals = wanted.map { blocks[$0] }
        queue.async { [weak self] in
            var results: [(Int, LaidBlock)] = []
            results.reserveCapacity(jobs.count)
            for (offset, job) in jobs.enumerated() {
                // A newer prefetch makes the rest of this one moot (the reader moved on).
                if offset % 16 == 15, let self, self.prefetchTokenSnapshot() != token { break }
                results.append((job.0, BlockLayout.layout(job.1, item: job.2, context: context)))
            }
            DispatchQueue.main.async {
                guard let self, self.epoch == epoch else { return }
                var landed: [(Int, Double)] = []
                for (offset, (index, laid)) in results.enumerated() {
                    guard index < self.blocks.count, self.cache[index] == nil,
                          Self.same(self.blocks[index], originals[offset]) else { continue }
                    self.cache[index] = laid
                    self.exact[index] = true
                    self.stats.backgroundLayouts += 1
                    landed.append((index, self.heights.set(index, Double(laid.height))))
                }
                if !landed.isEmpty { apply(landed) }
            }
        }
    }

    private let tokenLock = NSLock()
    private func prefetchTokenSnapshot() -> UInt64 {
        tokenLock.lock()
        defer { tokenLock.unlock() }
        return prefetchToken
    }

    private static func same(_ a: Block, _ b: Block) -> Bool {
        a.item == b.item && a.kind == b.kind && a.flags == b.flags && a.start == b.start && a.end == b.end
            && a.meta == b.meta && a.extra == b.extra
    }

    /// Drops laid-out blocks far from `keep` (memory stays flat at any length).
    public func trimCache(keeping keep: Range<Int>, limit: Int = 3000) {
        guard cache.count > limit else { return }
        let margin = limit / 2
        let low = keep.lowerBound - margin
        let high = keep.upperBound + margin
        cache = cache.filter { $0.key >= low && $0.key < high }
    }

    /// The block as layout takes it: its bytes copied out (so a background layout never holds a growing item).
    private func snapshot(_ index: Int) -> (Block, TranscriptItem) {
        var block = blocks[index]
        let source = items[Int(block.item)]
        var item = source
        if block.kind == .image || block.kind == .toolHeader || block.kind == .toolMore {
            item.text = block.kind == .image ? source.text : []
            return (block, item)
        }
        let start = Int(block.start)
        let end = min(Int(block.end), source.text.count)
        item.text = start < end ? Array(source.text[start..<end]) : []
        block.start = 0
        block.end = Int32(item.text.count)
        return (block, item)
    }

    // MARK: Estimates

    /// A block's height before layout, from its byte count and line count.
    public func estimate(_ index: Int) -> Double {
        let block = blocks[index]
        let item = items[Int(block.item)]
        let metrics = context.metrics
        let carded = item.role == .user || item.kind == .tool || item.kind == .diff
        let pad = carded ? Double(metrics.cardPadding) : 0
        var height = 0.0
        if block.flags.contains(.firstInItem) { height += Double(metrics.itemGap) + (carded ? pad : 0) }
        if block.flags.contains(.lastInItem), carded { height += pad }
        let width = Double(context.contentWidth) - 2 * pad
        let bytes = Int(block.end) - Int(block.start)
        switch block.kind {
        case .codeLine, .toolLine, .diffLine:
            let columns = max(1, Int((width - 20) / Double(context.fonts.monoAdvance)))
            height += Double(max(1, (bytes + columns - 1) / columns)) * lineHeights.mono
            if block.kind == .codeLine {
                if block.flags.contains(.firstInGroup) { height += 8 }
                if block.flags.contains(.lastInGroup) { height += 8 + (block.flags.contains(.lastInItem) ? 0 : Double(metrics.blockGap)) }
            }
        case .toolHeader:
            height += lineHeights.small + 4
        case .toolMore:
            height += lineHeights.small
        case .image:
            let size = item.imageSize
            let maxWidth = min(width, 480)
            let scale = size.width > 0 ? min(1, maxWidth / Double(size.width)) : 1
            height += max(40, Double(size.height) * scale)
        case .rule:
            height += lineHeights.body + Double(metrics.blockGap)
        case .table:
            height += Double(max(1, newlines(block, item) + 1)) * lineHeights.mono + Double(metrics.blockGap)
        case .heading:
            height += lineHeights.body * 1.4 + Double(metrics.blockGap) * 1.5
        case .paragraph, .listItem, .quote:
            let columns = max(1, Int(width / Double(context.fonts.bodyAdvance)))
            let lines = max(1, (bytes + columns - 1) / columns) + newlines(block, item)
            height += Double(lines) * lineHeights.body + Double(metrics.blockGap)
        }
        return ceil(height)
    }

    private func newlines(_ block: Block, _ item: TranscriptItem) -> Int {
        let start = Int(block.start)
        let end = min(Int(block.end), item.text.count)
        guard start < end else { return 0 }
        return item.text.withUnsafeBufferPointer { buffer in
            var count = 0
            var offset = start
            while offset < end {
                let next = BlockScanner.lineEnd(UnsafeBufferPointer(rebasing: buffer[0..<end]), from: offset)
                if next < end { count += 1 }
                offset = next + 1
            }
            return count
        }
    }

    // MARK: Queries

    /// The blocks that intersect `offset ..< offset + height`.
    public func blockRange(in offset: Double, height: Double) -> Range<Int> {
        guard !blocks.isEmpty else { return 0..<0 }
        let first = heights.block(at: max(0, offset)).index
        let last = heights.block(at: offset + height).index
        return first..<min(blocks.count, last + 1)
    }

    public func top(of index: Int) -> Double { heights.top(index) }

    /// The item a block belongs to, and the index of that item's first block.
    public func itemRange(ofBlock index: Int) -> Range<Int> {
        let item = Int(blocks[index].item)
        let start = itemStarts[item]
        let end = item + 1 < itemStarts.count ? itemStarts[item + 1] : blocks.count
        return start..<end
    }

    public func firstBlock(ofItem item: Int) -> Int { itemStarts[item] }

    /// A block's display text without keeping its layout (copy over blocks never shown).
    public func displayText(_ index: Int) -> String {
        if let laid = cache[index] { return laid.text }
        let (block, item) = snapshot(index)
        return BlockLayout.layout(block, item: item, context: context).text
    }
}
