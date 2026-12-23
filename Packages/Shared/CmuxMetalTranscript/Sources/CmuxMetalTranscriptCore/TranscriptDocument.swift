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
    public internal(set) var items: [TranscriptItem] = []
    public internal(set) var blocks: [Block] = []
    /// The index of each item's first block.
    var itemStarts: [Int] = []
    public internal(set) var heights = PageHeights()
    var exact: [Bool] = []
    var cache: [Int: LaidBlock] = [:]
    var epoch: UInt64 = 0
    public internal(set) var context: BlockLayoutContext
    public let presenter: TranscriptPresenter
    private let queue = DispatchQueue(label: "dev.cmux.metal-transcript.layout", qos: .userInitiated)
    private var prefetchToken: UInt64 = 0
    /// Bumped each time an item is replaced in place (a prefetch of its old text must not land).
    var revisions: [Int32: UInt32] = [:]
    /// The lines that scroll sideways together, and how wide each such box's content is.
    var lineRuns = LineRuns()
    /// The outputs taller than their boxes, by item (``TranscriptPresenter/overflowsBox(_:lines:context:)``).
    private var boxed: Set<String> = []
    /// By a long prompt's id: its text's length, the widest it was found too long to show whole and the narrowest it was not.
    private var folds: [String: (length: Int, long: CGFloat, short: CGFloat)] = [:]
    /// Whether a box holds its sections' first blocks (``ScrollBoxRule/pins``), as tall as a part of the page.
    private(set) var hasStacks = false
    /// The time layout reads (ms since 1970; a test sets its own).
    public var clock: () -> Double = { Date().timeIntervalSince1970 * 1000 }

    /// Counters a bench reads.
    public internal(set) var stats = Stats()
    public struct Stats {
        public var syncLayouts = 0
        public var syncLayoutMs = 0.0
        public var backgroundLayouts = 0
        public var scanMs = 0.0
        /// DEBUG: blocks laid out whose text ran outside their height (``LaidBlock/textOverflow``), and the last one's.
        public var unfitBlocks = 0, lastUnfit: String?
    }

    public init(metrics: TranscriptMetrics, fonts: TranscriptFonts? = nil, width: CGFloat = 600,
                presenter: TranscriptPresenter = DefaultTranscriptPresenter()) {
        let fonts = fonts ?? TranscriptFonts(metrics: metrics)
        context = BlockLayoutContext(width: width, metrics: metrics, fonts: fonts)
        self.presenter = presenter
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
        revisions = [:]
        lineRuns.removeAll()
        resetLayout()
    }

    /// Appends items (a new turn): O(their size).
    public func append(_ newItems: [TranscriptItem]) {
        defer { foldBoxes() }
        for item in newItems {
            // The previous item's last block stays its item's last (a prompt bubble's or a card's bottom edge);
            // it is laid out again only for what now follows it.
            if let last = blocks.indices.last {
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
        case .text, .thought:
            rescanTail(of: itemIndex)
            foldBoxes()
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
                          foldLines: presenter.toolFoldLines, trims: presenter.trimsFences, into: &scanned)
        markItemEdges(&scanned, item: index)
        revisions[Int32(index), default: 0] &+= 1
        lineRuns.forget(item: index)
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
        foldBoxes()
    }

    func rescanTail(of itemIndex: Int) {
        let start = itemStarts[itemIndex]
        let lastBlock = blocks.count - 1
        guard lastBlock >= start else {
            blocks.removeSubrange(start...)
            scanItem(itemIndex, from: 0, fence: nil, appendStart: false)
            for index in start..<blocks.count { heights.append(estimate(index)); exact.append(false) }
            return
        }
        // An empty line at a fence's end goes when the fence closes after it (`trimsFences`), so it is read again too.
        var firstNew = lastBlock
        if presenter.trimsFences, lastBlock > start, BlockScanner.isEmptyCodeLine(blocks[lastBlock - 1]),
           blocks[lastBlock].kind == .codeLine, blocks[lastBlock].extra == blocks[lastBlock - 1].extra { firstNew -= 1 }
        let resume = BlockScanner.resumePoint(for: blocks[firstNew], item: items[itemIndex])
        for index in firstNew...lastBlock { cache[index] = nil }
        blocks.removeSubrange(firstNew...)
        exact.removeSubrange(firstNew...)
        heights.removeLast(lastBlock - firstNew + 1)
        lineRuns.forget(item: itemIndex, from: max(0, firstNew - 1 - start))
        var scanned: [Block] = []
        // The scanner reads `blocks.last` to know whether a resumed fence already has lines: hand it the item's.
        if firstNew > start { scanned.append(blocks[firstNew - 1]) }
        BlockScanner.scan(item: items[itemIndex], itemIndex: Int32(itemIndex), from: resume.offset, fence: resume.fence,
                          foldLines: presenter.toolFoldLines, trims: presenter.trimsFences, into: &scanned)
        if firstNew > start {
            // A closing fence may flag the carried block, and a continuation line may extend it: keep the change,
            // and lay it out again when it changed.
            let carried = scanned.removeFirst()
            if !Self.same(carried, blocks[firstNew - 1]) {
                blocks[firstNew - 1] = carried
                markStale(firstNew - 1)
                heights.set(firstNew - 1, estimate(firstNew - 1))
            }
        }
        blocks.append(contentsOf: scanned)
        markDiagram(before: firstNew, from: start)
        // Only the new tail's flags change: the blocks before it were never the item's last.
        for index in firstNew..<blocks.count { blocks[index].flags.subtract([.firstInItem, .lastInItem]) }
        if firstNew == start, start < blocks.count { blocks[start].flags.insert(.firstInItem) }
        if blocks.count > start { blocks[blocks.count - 1].flags.insert(.lastInItem) }
        for index in firstNew..<blocks.count { heights.append(estimate(index)); exact.append(false) }
    }

    /// A fence whose newest line made it a diagram: its lines before block `index` are its lines too, each shorter now.
    private func markDiagram(before index: Int, from start: Int) {
        guard index > start, index < blocks.count || blocks[index - 1].flags.contains(.diagram) else { return }
        let newest = index < blocks.count && blocks[index].kind == .codeLine ? blocks[index] : blocks[index - 1]
        guard newest.kind == .codeLine, newest.flags.contains(.diagram) else { return }
        for line in stride(from: index - 1, through: start, by: -1) {
            guard blocks[line].kind == .codeLine, blocks[line].extra == newest.extra else { return }
            if blocks[line].flags.contains(.diagram) { if line < index - 1 { return } else { continue } }
            blocks[line].flags.insert(.diagram)
            markStale(line)
            heights.set(line, estimate(line))
        }
    }

    private func scanItem(_ index: Int, from: Int, fence: BlockScanner.FenceState?, appendStart: Bool = true) {
        if appendStart { itemStarts.append(blocks.count) }
        let start = blocks.count
        BlockScanner.scan(item: items[index], itemIndex: Int32(index), from: from, fence: fence,
                          foldLines: presenter.toolFoldLines, trims: presenter.trimsFences, into: &blocks)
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

    func markItemEdges(_ list: inout [Block], item: Int) {
        // An empty item still takes a block, so it has a place.
        if list.isEmpty { list.append(Block(item: Int32(item), kind: .paragraph, start: 0, end: 0)) }
        list[0].flags.insert(.firstInItem)
        list[list.count - 1].flags.insert(.lastInItem)
    }

    func markStale(_ index: Int) {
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

    /// Every block is laid out again: at another width, or in other fonts.
    func resetLayout() {
        epoch &+= 1
        cache.removeAll(keepingCapacity: true)
        exact = [Bool](repeating: false, count: blocks.count)
        var estimates = [Double](repeating: 0, count: blocks.count)
        for index in blocks.indices { estimates[index] = estimate(index) }
        heights.rebuild(estimates)
        foldBoxes()
    }

    // MARK: Boxes

    /// How tall the page is (CSS `100vh`): boxes that are a part of it are fitted again. Whether there are any.
    func setPageHeight(_ height: CGFloat) {
        guard height != context.pageHeight else { return }
        context.pageHeight = height
        if hasStacks { foldBoxes(from: 0) }
    }

    /// Folds the runs that show in a box of their own height, from the first block an edit touched. Every edit ends here.
    /// `start`: from there at least.
    func foldBoxes(from start: Int = .max) {
        var from = min(start, blocks.count), first = items.count
        if from == 0 { hasStacks = false }
        while true {
            from = heights.unfold(from: from)
            guard from < blocks.count else { break }
            // A run of calls is folded whole, from its first call.
            first = Int(blocks[from].item)
            if let run = presenter.runs(items[first]).first {
                while first > 0, presenter.runs(items[first - 1]).first == run { first -= 1 }
            }
            guard itemStarts[first] < from else { break }
            from = itemStarts[first]
        }
        // The boxes by how deep they are: the runs, the outermost first, then the lines in them.
        var lines: [ScrollBox] = [], runs: [[ScrollBox]] = []
        for index in first..<items.count {
            let item = items[index], range = itemRange(ofItem: index)
            if let box = lineBox(item, range) { lines.append(box) }
            for (depth, key) in presenter.runs(item).enumerated() {
                if runs.count == depth { runs.append([]) }
                if let last = runs[depth].last, last.key == key, last.blocks.upperBound == range.lowerBound {
                    runs[depth][runs[depth].count - 1].blocks = last.blocks.lowerBound..<range.upperBound
                } else {
                    let rule = presenter.runBox(after: index > 0 ? items[index - 1] : nil, context: context)
                    runs[depth].append(ScrollBox(key: key, blocks: range, rule: rule))
                }
                // Each file of an edited-files card keeps its name in view.
                let last = runs[depth].count - 1
                guard runs[depth][last].rule.pins != nil else { continue }
                hasStacks = true
                if item.kind == .diff, !range.isEmpty { runs[depth][last].sections.append(range) }
            }
        }
        heights.fold([lines] + runs.reversed())
    }

    /// The box `item`'s output or diff lines (among its blocks, `range`) show in.
    private func lineBox(_ item: TranscriptItem, _ range: Range<Int>) -> ScrollBox? {
        // A long output's box is any output's: its fold is only the row at the card's foot.
        if let fold = item.fold, item.kind != .tool || fold.rows != nil { return foldBox(item, fold, range) }
        guard item.kind == .tool || item.kind == .diff else { return nil }
        func isLine(_ index: Int) -> Bool {
            let kind = blocks[index].kind
            return kind == .toolLine || kind == .diffLine || item.leaves != nil && kind != .toolHeader
        }
        guard let first = range.first(where: isLine), let last = range.last(where: isLine) else { return nil }
        var context = context
        context.boxed = presenter.overflowsBox(item, lines: last - first + 1, context: context)
        if context.boxed { boxed.insert(item.id) } else if !boxed.isEmpty { boxed.remove(item.id) }
        guard var rule = presenter.lineBox(item, context: context) else { return nil }
        // Lines that wrap keep no lane, and eight that do not fit the box: only then is their width worth the reading.
        if last - first >= 8, presenter.keepsLane(item) {
            context.runWidth = runWidth(last)
            rule = presenter.lineBox(item, context: context) ?? rule
        }
        return ScrollBox(key: item.id, blocks: first..<(last + 1), rule: rule)
    }

    /// The box a long prompt's words are cut to until it is opened. Its measure holds at every width on the same side of one it
    /// was taken at: a narrower column makes no text shorter.
    private func foldBox(_ item: TranscriptItem, _ fold: RichFold, _ range: Range<Int>) -> ScrollBox? {
        func isWords(_ index: Int) -> Bool { item.leaf(of: blocks[index]).map { !$0.isOver && !$0.isUnder } ?? true }
        guard let first = range.first(where: isWords), let last = range.last(where: isWords) else { return nil }
        var context = context(for: blocks[first])
        var known = folds[item.id].flatMap { $0.length == item.text.count ? $0 : nil } ?? (length: item.text.count, long: 0, short: .infinity)
        if !fold.cut, context.width > known.long, context.width < known.short {
            if presenter.overflowsBox(item, lines: range.count, context: context) { known.long = context.width } else { known.short = context.width }
            folds[item.id] = known
        }
        context.boxed = fold.cut || context.width <= known.long
        if context.boxed { boxed.insert(item.id) } else if !boxed.isEmpty { boxed.remove(item.id) }
        return presenter.lineBox(item, context: context).map { ScrollBox(key: item.id, blocks: first..<(last + 1), rule: $0) }
    }

    /// Scrolls box `key` (``PageHeights/boxes(at:x:)``) by `delta`. Returns whether it moved.
    @discardableResult
    public func scrollBox(_ key: String, by delta: Double) -> Bool { heights.scroll(key, by: delta) }

    /// Scrolls the box around block `index` so it stands `y` under the box's top.
    func holdInBox(_ index: Int, at y: Double) { heights.hold(index, at: y) }

    /// Scrolls the boxes block `index` is in just far enough to show it.
    @discardableResult
    public func revealInBoxes(_ index: Int) -> Bool { heights.reveal(index) }

    /// Scrolls the boxes block `index` is in so that `part` of it shows (``PageHeights/show(_:of:)``).
    @discardableResult
    func showInBoxes(_ part: ClosedRange<Double>, of index: Int) -> Bool { heights.show(part, of: index) }

    public func isLaidOut(_ index: Int) -> Bool { cache[index] != nil }

    /// The laid-out block, made again if its layout was let go; nil for one never laid out, whose height would change.
    public func settledBlock(_ index: Int) -> LaidBlock? { cache[index] ?? (exact[index] ? laidBlock(index).block : nil) }

    /// The laid-out block, laying it out now when the background has not (counted in `stats.syncLayouts`).
    /// `heightDelta` is how much the block's height changed (its estimate was replaced).
    public func laidBlock(_ index: Int) -> (block: LaidBlock, heightDelta: Double) {
        if let laid = cache[index] { return (laid, 0) }
        let started = CFAbsoluteTimeGetCurrent()
        let (block, item) = snapshot(index)
        let laid = presenter.layout(block, item: item, context: context(of: index, now: clock()))
        noteFit(laid)
        stats.syncLayouts += 1
        stats.syncLayoutMs += (CFAbsoluteTimeGetCurrent() - started) * 1000
        cache[index] = laid
        exact[index] = true
        return (laid, heights.set(index, Double(laid.height)))
    }

    public func cachedBlock(_ index: Int) -> LaidBlock? { cache[index] }

    /// Drops the layouts in `range` whose words went stale (``LaidBlock/changesAt``: a message's age), so the frame
    /// lays them out again with the time now. Their heights stay until then. Whether any went.
    @discardableResult
    public func expire(_ blocks: some Sequence<Int>) -> Bool {
        var now: Double?
        var any = false
        for index in blocks {
            guard let changes = cache[index]?.changesAt else { continue }
            let time = now ?? clock()
            now = time
            if changes <= time { markStale(index); any = true }
        }
        return any
    }

    /// Lays out `indices` (those not yet laid out) on the background queue, then calls `apply` on the main thread
    /// with each landed block's index and height change. A newer prefetch supersedes an older one.
    /// `anchor` is read on the main thread just before the landed heights are written, and handed to `apply`
    /// with them, so the viewport compensates against the block the reader saw (not one picked from the new
    /// heights).
    public func prefetch(_ indices: [Int], anchor: @escaping () -> Int,
                         apply: @escaping ([(Int, Double)], Int) -> Void) {
        // Results land on the main queue and write `cache` and `heights` there: a caller on another thread would
        // race them (a parallel test did, 2026-12-19).
        dispatchPrecondition(condition: .onQueue(.main))
        let wanted = indices.filter { $0 >= 0 && $0 < blocks.count && cache[$0] == nil }
        guard !wanted.isEmpty else { return }
        tokenLock.lock()
        prefetchToken &+= 1
        let token = prefetchToken
        tokenLock.unlock()
        let epoch = epoch
        let presenter = presenter
        let now = clock()
        let jobs = wanted.map { index -> (Int, Block, TranscriptItem, BlockLayoutContext) in
            let (block, item) = snapshot(index)
            return (index, block, item, context(of: index, now: now))
        }
        let originals = wanted.map { blocks[$0] }
        let revisionsAtStart = wanted.map { revisions[blocks[$0].item] ?? 0 }
        queue.async { [weak self] in
            var results: [(Int, LaidBlock)] = []
            results.reserveCapacity(jobs.count)
            for (offset, job) in jobs.enumerated() {
                // A newer prefetch makes the rest of this one moot (the reader moved on).
                if offset % 16 == 15, let self, self.prefetchTokenSnapshot() != token { break }
                results.append((job.0, presenter.layout(job.1, item: job.2, context: job.3)))
            }
            DispatchQueue.main.async {
                guard let self, self.epoch == epoch else { return }
                let anchorBefore = anchor()
                var landed: [(Int, Double)] = []
                for (offset, (index, laid)) in results.enumerated() {
                    // An item replaced in place (a status, an opened row) can keep its block geometry: its
                    // revision tells a layout of the old item apart.
                    guard index < self.blocks.count, self.cache[index] == nil,
                          Self.same(self.blocks[index], originals[offset]),
                          (self.revisions[self.blocks[index].item] ?? 0) == revisionsAtStart[offset],
                          // A picture's size, or an equation, came while it was laid out without it.
                          !laid.pictures.contains(where: { !$0.sized && self.context.pictures[$0.src] != nil }),
                          !laid.equations.waits.contains(where: { self.context.equations[$0] != nil }) else { continue }
                    self.cache[index] = laid
                    self.noteFit(laid)
                    self.exact[index] = true
                    self.stats.backgroundLayouts += 1
                    landed.append((index, self.heights.set(index, Double(laid.height))))
                }
                if !landed.isEmpty { apply(landed, anchorBefore) }
            }
        }
    }

    private let tokenLock = NSLock()
    private func prefetchTokenSnapshot() -> UInt64 {
        tokenLock.lock()
        defer { tokenLock.unlock() }
        return prefetchToken
    }

    static func same(_ a: Block, _ b: Block) -> Bool {
        a.item == b.item && a.kind == b.kind && a.flags == b.flags && a.start == b.start && a.end == b.end
            && a.meta == b.meta && a.extra == b.extra
    }

    /// Drops laid-out blocks far from the `shown` ones, which are in order (memory stays flat at any length). What is
    /// near the ends of a long box's hidden part is near what shows on its other side too.
    public func trimCache(keeping shown: [Int], limit: Int = 3000) {
        guard cache.count > limit, let first = shown.first else { return }
        var near: [ClosedRange<Int>] = [first...first]
        for index in shown.dropFirst() {
            if let last = near.last, index <= last.upperBound + 1 { near[near.count - 1] = last.lowerBound...max(last.upperBound, index) } else { near.append(index...index) }
        }
        let margin = limit / 2 / near.count
        cache = cache.filter { entry in near.contains { entry.key >= $0.lowerBound - margin && entry.key <= $0.upperBound + margin } }
    }

    /// The layout context of one block: the shared one plus the item before its item, which a presenter's spacing reads
    /// (the gap above a row depends on the row before it), and a short user message's whole text (a bubble spans its blocks).
    private func context(for block: Block) -> BlockLayoutContext {
        var context = context
        let index = Int(block.item)
        if index > 0 { context.previous = (items[index - 1].role, items[index - 1].kind) }
        context.itemLength = items[index].text.count
        if items[index].role == .user, items[index].text.count <= 65_536 {
            context.itemText = items[index].text
            context.itemLeaves = items[index].leaves
        }
        return context
    }

    /// ``TranscriptPresenter/foot(of:under:context:)`` of item `index`.
    func foot(ofItem index: Int, under action: String) -> Double? {
        let blocks = itemRange(ofItem: index)
        return blocks.isEmpty ? nil : presenter.foot(of: items[index], under: action, context: context(for: self.blocks[blocks.lowerBound]))
    }

    /// Where what item `index` shows begins in the page, under the room over it (``TranscriptPresenter/head(of:context:)``).
    func head(ofItem index: Int) -> Double {
        let blocks = itemRange(ofItem: index)
        guard !blocks.isEmpty else { return top(of: blocks.lowerBound) }
        return top(of: blocks.lowerBound) + presenter.head(of: items[index], context: context(for: self.blocks[blocks.lowerBound]))
    }

    /// The context block `index` is laid out in at `now`.
    private func context(of index: Int, now: Double) -> BlockLayoutContext {
        var context = context(for: blocks[index])
        context.now = now
        context.fence = fence(index)
        let block = blocks[index], item = items[Int(block.item)]
        context.ink = ink(of: block, in: item)
        guard block.kind == .toolLine || item.fold != nil || item.kind == .tool && item.leaves != nil && block.kind != .toolHeader else { return context }
        context.boxed = !boxed.isEmpty && boxed.contains(item.id)
        if block.flags.contains(.lastInItem), presenter.keepsLane(item) { context.runWidth = runWidth(index) }
        return context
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
        if source.leaves != nil { item.leaves = source.leaf(of: block).map { [$0] } ?? [] }
        block.start = 0
        block.end = Int32(item.text.count)
        return (block, item)
    }

    // MARK: Estimates

    /// A block's height before layout (the presenter's estimate).
    public func estimate(_ index: Int) -> Double {
        let (block, item) = (blocks[index], items[Int(blocks[index].item)])
        return presenter.estimate(block, item: item, context: context(for: block))
    }

    // MARK: Queries

    /// What shows between page offsets `offset` and `offset + height`, from the top down.
    public func pieces(in offset: Double, height: Double) -> [PageHeights.Piece] {
        heights.pieces(from: max(0, offset), to: offset + height)
    }

    /// The blocks that intersect `offset ..< offset + height`, a long box's hidden lines between them included.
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

    /// Whether block `index` is a button in the page, or chrome, whose words no selection takes (`user-select: none`): a call's line, its
    /// "more" row, a file or a line a search found.
    public func isButton(block index: Int) -> Bool {
        let block = blocks[index], item = items[Int(block.item)]
        if block.kind == .toolHeader, let face = item.face { return face.select != true }
        if block.kind == .toolHeader || block.kind == .toolMore || presenter.isChrome(item) { return true }
        if case .hit = item.leaf(of: block)?.kind { return true }
        return false
    }

    /// Whether block `index` belongs to chrome (an action row) by the presenter's rule.
    public func isChrome(block index: Int) -> Bool {
        presenter.isChrome(items[Int(blocks[index].item)])
    }

    public func itemRange(ofItem item: Int) -> Range<Int> {
        itemStarts[item]..<(item + 1 < itemStarts.count ? itemStarts[item + 1] : blocks.count)
    }

    /// A block's display text without keeping its layout (copy over blocks never shown).
    public func displayText(_ index: Int) -> String { displayed(index).text }

    /// Block `index` as it is drawn, which changes no height.
    func displayed(_ index: Int) -> LaidBlock {
        if let laid = cache[index] { return laid }
        let (block, item) = snapshot(index)
        return presenter.layout(block, item: item, context: context(of: index, now: clock()))
    }
}
