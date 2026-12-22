import Foundation

/// How a run of blocks too tall for its box shows (CSS `max-height` with `overflow: auto`): a call's output or a diff past
/// eight lines, an opened run of calls past fourteen. The presenter gives it; what is in the run says whether it scrolls.
public struct ScrollBoxRule: Sendable, Equatable {
    /// The most of the run that shows, in points.
    public var height: Double
    /// What of the run's first block stands over the box, and of its last under it: these never scroll.
    public var head = 0.0, foot = 0.0
    /// How far text scrolls on past the box's top before it is cut (its first line's padding), and how far the box runs on
    /// under what shows, empty (its last line's, or the lane of a sideways thumb).
    public var over = 0.0, under = 0.0
    /// How far the box's top and bottom edges fade while more lies past them.
    public var fadeTop = 0.0, fadeBottom = 0.0
    /// The fades mask everything in the box (a run's cards too), not only the text and what fades with it
    /// (``PlacedRect/fades``).
    public var fadesAll = false
    /// A box at its end stays there as its run grows (a call that still runs).
    public var follows = false
    /// A swipe at the box's end does not go on to the transcript (`overscroll-behavior: contain`).
    public var contains = false
    /// Where the box stands across the pane: a wheel beside it scrolls the transcript.
    public var left = 0.0, right = Double.infinity
    /// The thumb that shows while the box scrolls.
    public var bar: Bar?

    /// A scrollbar's thumb at a box's right edge.
    public struct Bar: Sendable, Equatable {
        /// How wide it is, how far from the box's right edge and from its ends, and the least it is tall with those.
        public var width: Double, right: Double, ends: Double, least: Double
        public var timing: ThumbTiming
        public var color: ColorIndex
        /// How far past the box's rows it runs, over and under them (the card's paddings, where they scroll too).
        public var over = 0.0, under = 0.0

        public init(width: Double, right: Double, ends: Double, least: Double, timing: ThumbTiming, color: ColorIndex) {
            self.width = width; self.right = right; self.ends = ends; self.least = least; self.timing = timing; self.color = color
        }
    }

    public init(height: Double) { self.height = height }
}

/// A run of blocks in its box.
public struct ScrollBox: Sendable, Equatable {
    /// Names the box across edits, so it keeps its place.
    public var key: String
    public var blocks: Range<Int>
    public var rule: ScrollBoxRule

    public init(key: String, blocks: Range<Int>, rule: ScrollBoxRule) {
        self.key = key; self.blocks = blocks; self.rule = rule
    }
}

/// Block heights as the page stacks them: each block's own height, and the runs that show in a box of their own height.
/// Such a run takes its box's room whatever is in it, so tops, the total and the block at an offset come from an index
/// where the run is folded into its first block. A box may hold boxes (a run of calls holds each call's output): one
/// folded index per depth, none while no box scrolls, so a transcript without them costs what ``HeightIndex`` does.
public struct PageHeights: Sendable {
    /// Each block's own height.
    private var own = HeightIndex()
    /// The folded indexes, the innermost boxes' first. The last is the page's.
    private var levels: [Level] = []
    /// The blocks the folded indexes cover: an edit's new blocks wait for ``fold(from:_:)``.
    private var folded = 0
    /// Where each box was scrolled, kept while its run is edited; `atEnd`: it stood at its end.
    private var places: [String: (offset: Double, atEnd: Bool)] = [:]

    private struct Level: Sendable {
        var index = HeightIndex()
        /// In order, none over another.
        var boxes: [Placed] = []

        func box(holding block: Int) -> Int? {
            var low = 0, high = boxes.count
            while low < high {
                let middle = (low + high) / 2
                if boxes[middle].box.blocks.upperBound <= block { low = middle + 1 } else { high = middle }
            }
            return low < boxes.count && boxes[low].box.blocks.contains(block) ? low : nil
        }
    }

    private struct Placed: Sendable {
        var box: ScrollBox
        /// The run's whole height, and whether it is taller than its box.
        var content = 0.0
        var scrolls = false
        var offset = 0.0

        var reach: Double { max(0, content - box.rule.head - box.rule.foot - box.rule.height) }
        var shown: Double { box.rule.head + box.rule.height + box.rule.foot }

        /// As long of the box as the box is of its content, and as far down it as the content is scrolled.
        var thumb: Thumb? {
            guard scrolls, let bar = box.rule.bar else { return nil }
            let view = box.rule.height + bar.over + bar.under, whole = max(bar.least, view * view / (view + reach))
            return Thumb(key: box.key, bar: bar, x: box.rule.right - bar.right - bar.width,
                         y: (view - whole) * offset / reach + bar.ends - bar.over, height: max(0, whole - 2 * bar.ends))
        }

        mutating func measure(_ height: Double) {
            content = height
            scrolls = height - box.rule.head - box.rule.foot > box.rule.height + 0.5
            offset = scrolls ? min(max(0, offset), reach) : 0
        }
    }

    public init() {}

    public var count: Int { own.count }
    /// Every block's own height.
    var heights: [Double] { own.heights }
    /// The transcript's whole height.
    public var total: Double { page.total }

    private var page: HeightIndex { levels.last?.index ?? own }

    /// The index box level `level` folds: the blocks' own for the innermost.
    private func under(_ level: Int) -> HeightIndex { level == 0 ? own : levels[level - 1].index }

    /// A block's own height.
    public func height(_ index: Int) -> Double { own.height(index) }

    // MARK: Edits

    public mutating func rebuild(_ heights: [Double]) {
        own.rebuild(heights)
        drop(from: 0)
    }

    public mutating func append(_ height: Double) { own.append(height) }

    public mutating func removeLast(_ count: Int) {
        own.removeLast(count)
        drop(from: own.count)
    }

    /// The folded indexes forget the blocks from `block` on, and every box that reaches past it.
    private mutating func drop(from block: Int) {
        guard !levels.isEmpty, block < folded else { folded = min(folded, block); return }
        var keep = block
        // A box cut in two goes whole, with what holds it.
        for level in levels { if let at = level.box(holding: keep) { keep = min(keep, level.boxes[at].box.blocks.lowerBound) } }
        for level in levels.indices {
            while let last = levels[level].boxes.last, last.box.blocks.upperBound > keep {
                remember(last)
                levels[level].boxes.removeLast()
            }
            levels[level].index.removeLast(levels[level].index.count - keep)
        }
        folded = keep
    }

    private mutating func remember(_ placed: Placed) {
        guard placed.scrolls else { return }
        places[placed.box.key] = (placed.offset, placed.offset >= placed.reach - 1)
    }

    /// Forgets the folds from block `from` on. Returns where the boxes are needed from: the first block of a box `from` is
    /// in, or that an edit before it already took.
    public mutating func unfold(from: Int) -> Int {
        drop(from: from)
        return folded
    }

    /// Folds the blocks ``unfold(from:)`` left open: `boxes` are the ones there, by depth, the innermost first, each depth
    /// in order. O(those blocks).
    public mutating func fold(_ boxes: [[ScrollBox]]) {
        let depths = max(levels.count, (boxes.lastIndex { !$0.isEmpty } ?? -1) + 1)
        guard depths > 0 else { folded = count; return }
        while levels.count < depths {
            // A depth no box had: what stands before `from` is as in the index under it.
            var level = Level()
            level.index.rebuild(Array(under(levels.count).heights.prefix(folded)))
            levels.append(level)
        }
        for depth in 0..<depths {
            var next = folded
            func plain(to end: Int) {
                while next < end { levels[depth].index.append(under(depth).height(next)); next += 1 }
            }
            for box in depth < boxes.count ? boxes[depth] : [] where !box.blocks.isEmpty && box.blocks.lowerBound >= next {
                plain(to: box.blocks.lowerBound)
                var placed = Placed(box: box)
                let kept = places[box.key]
                placed.offset = box.rule.follows && kept?.atEnd != false ? .infinity : kept?.offset ?? 0
                placed.measure(under(depth).top(box.blocks.upperBound) - under(depth).top(box.blocks.lowerBound))
                if placed.scrolls {
                    levels[depth].index.append(placed.shown)
                    for _ in box.blocks.dropFirst() { levels[depth].index.append(0) }
                    next = box.blocks.upperBound
                } else {
                    plain(to: box.blocks.upperBound)
                }
                levels[depth].boxes.append(placed)
            }
            plain(to: count)
        }
        folded = count
        if levels.allSatisfy(\.boxes.isEmpty) { levels = [] }
    }

    /// Sets a block's own height. Returns how much taller the page is: nothing while the block's box is full. A box scrolled
    /// past the block keeps what it shows.
    @discardableResult
    public mutating func set(_ block: Int, _ height: Double) -> Double {
        let old = own.height(block)
        guard height != old else { return 0 }
        guard !levels.isEmpty else { return own.set(block, height) }
        guard block < folded else { own.set(block, height); return 0 }
        let tops = levels.indices.map { top(block, under: $0) }
        var delta = own.set(block, height), changed = block..<(block + 1)
        for depth in levels.indices {
            guard let at = levels[depth].box(holding: block) else {
                copy(changed, at: depth)
                continue
            }
            var placed = levels[depth].boxes[at]
            let blocks = placed.box.blocks, start = under(depth).top(blocks.lowerBound), did = placed.scrolls
            let before = did ? placed.shown : placed.content
            if did, placed.box.rule.follows, placed.offset >= placed.reach - 1 {
                placed.offset = .infinity
            } else if did, tops[depth] + old <= start + placed.box.rule.head + placed.offset {
                placed.offset += delta
            }
            placed.measure(under(depth).top(blocks.upperBound) - start)
            levels[depth].boxes[at] = placed
            if did, placed.scrolls { return 0 }
            if did || placed.scrolls { changed = blocks }
            if placed.scrolls {
                for index in blocks { levels[depth].index.set(index, index == blocks.lowerBound ? placed.shown : 0) }
            } else {
                copy(changed, at: depth)
            }
            delta = (placed.scrolls ? placed.shown : placed.content) - before
        }
        return delta
    }

    private mutating func copy(_ blocks: Range<Int>, at depth: Int) {
        for index in blocks { levels[depth].index.set(index, under(depth).height(index)) }
    }

    // MARK: Queries

    /// The block whose top holds block `block`'s place on the page: the first of the outermost box it scrolls in, itself
    /// with none.
    public func entry(of block: Int) -> Int {
        guard block < folded else { return block }
        for level in levels.reversed() {
            if let at = level.box(holding: block), level.boxes[at].scrolls { return level.boxes[at].box.blocks.lowerBound }
        }
        return block
    }

    /// Where a block's top is on the page. A block scrolled out of its box stands at the box's near edge.
    public func top(_ block: Int) -> Double { top(block, under: levels.count) }

    /// Where a block's top is in the space level `depth` folds.
    private func top(_ block: Int, under depth: Int) -> Double {
        var y = own.top(block), entry = block
        for level in 0..<min(depth, block < folded ? depth : 0) {
            let from = under(level), to = levels[level].index
            guard let placed = levels[level].box(holding: entry).map({ levels[level].boxes[$0] }), placed.scrolls else {
                y = to.top(entry) + y - from.top(entry)
                continue
            }
            entry = placed.box.blocks.lowerBound
            let within = y - from.top(entry)
            // The first block's own top is the box's; one further in shows as far down as the box is scrolled to it.
            y = to.top(entry)
            if within > 0 { y += placed.box.rule.head + min(max(0, within - placed.box.rule.head - placed.offset), placed.box.rule.height) }
        }
        return y
    }

    /// The block at a page offset (the last one past the end), and how far below that block's top the offset is.
    public func block(at offset: Double) -> (index: Int, within: Double) {
        locate(offset, depth: levels.count)
    }

    private func locate(_ offset: Double, depth: Int) -> (index: Int, within: Double) {
        let index = under(depth)
        let (entry, within) = index.block(at: offset)
        for level in stride(from: depth - 1, through: 0, by: -1) {
            guard let at = levels[level].box(holding: entry), case let placed = levels[level].boxes[at], placed.scrolls else { continue }
            let rule = placed.box.rule, blocks = placed.box.blocks, last = blocks.upperBound - 1
            // Past the page's end the entry found is the run's last, of no height of its own.
            let y = entry == blocks.lowerBound ? within : within + placed.shown
            if y < rule.head { return (blocks.lowerBound, y) }
            if y >= rule.head + rule.height { return (last, own.height(last) - rule.foot + y - rule.head - rule.height) }
            return locate(under(level).top(blocks.lowerBound) + y + placed.offset, depth: level)
        }
        return (entry, within)
    }

    /// A box's edges on the page: what draws in it stops there, and fades before it.
    public struct Band: Sendable, Equatable {
        public var top: Double, bottom: Double
        /// How far past the top text still shows (``ScrollBoxRule/over``).
        public var over = 0.0
        public var fadeTop = 0.0, fadeBottom = 0.0
        public var fadesAll = false
        /// The box's thumb, where the box is scrolled now.
        public var thumb: Thumb?
    }

    /// A box's thumb (``ScrollBoxRule/Bar``), from the box's top.
    public struct Thumb: Sendable, Equatable {
        public var key: String
        public var bar: ScrollBoxRule.Bar
        public var x: Double, y: Double, height: Double
    }

    /// A block that shows between two page offsets.
    public struct Piece: Sendable, Equatable {
        public var index: Int
        /// The page offset of the block's own top, which may be scrolled out of its box.
        public var top: Double
        /// The boxes it shows in, the innermost first. The first block of a box may show twice, once over the box and
        /// once in it; the last too.
        public var bands: [Band]
    }

    /// What shows between page offsets `from` and `to`, from the top down.
    public func pieces(from: Double, to: Double) -> [Piece] {
        var out: [Piece] = []
        if count > 0 { walk(levels.count, 0..<count, shift: 0, from, to, [], into: &out) }
        return out
    }

    /// `shift`: from the space level `depth` folds to the page.
    private func walk(_ depth: Int, _ blocks: Range<Int>, shift: Double, _ from: Double, _ to: Double, _ bands: [Band],
                      into out: inout [Piece]) {
        let index = under(depth)
        var block = min(blocks.upperBound - 1, max(blocks.lowerBound, index.block(at: max(0, from - shift)).index))
        // An offset past the page's end finds the last run's last block, of no height of its own.
        for level in 0..<depth {
            if let at = levels[level].box(holding: block), levels[level].boxes[at].scrolls { block = levels[level].boxes[at].box.blocks.lowerBound }
        }
        var y = index.top(block) + shift
        repeat {
            if let (level, placed) = scrolling(startingAt: block, under: depth) {
                show(placed, level, at: y, from, to, bands, into: &out)
                block = placed.box.blocks.upperBound
                y += placed.shown
            } else {
                out.append(Piece(index: block, top: y, bands: bands))
                y += index.height(block)
                block += 1
            }
        } while block < blocks.upperBound && y < to
    }

    /// The outermost box under `depth` that scrolls and starts at `block`.
    private func scrolling(startingAt block: Int, under depth: Int) -> (level: Int, placed: Placed)? {
        for level in stride(from: depth - 1, through: 0, by: -1) {
            guard let at = levels[level].box(holding: block), case let placed = levels[level].boxes[at],
                  placed.scrolls, placed.box.blocks.lowerBound == block else { continue }
            return (level, placed)
        }
        return nil
    }

    private func show(_ placed: Placed, _ level: Int, at y: Double, _ from: Double, _ to: Double, _ bands: [Band],
                      into out: inout [Piece]) {
        let rule = placed.box.rule, blocks = placed.box.blocks, last = blocks.upperBound - 1
        let top = y + rule.head, bottom = top + rule.height
        if rule.head > 0, top > from { out.append(Piece(index: blocks.lowerBound, top: y, bands: [Band(top: y, bottom: top)] + bands)) }
        let over = placed.offset > 0 ? rule.over : 0
        if top - over < to, bottom > from {
            let band = Band(top: top, bottom: bottom, over: over, fadeTop: placed.offset > 1 ? rule.fadeTop : 0,
                            fadeBottom: placed.offset < placed.reach - 1 ? rule.fadeBottom : 0, fadesAll: rule.fadesAll,
                            thumb: placed.thumb)
            walk(level, blocks, shift: y - under(level).top(blocks.lowerBound) - placed.offset, max(from, top - over), min(to, bottom),
                 [band] + bands, into: &out)
        }
        if rule.foot > 0, bottom < to, bottom + rule.foot > from {
            out.append(Piece(index: last, top: bottom + rule.foot - own.height(last), bands: [Band(top: bottom, bottom: bottom + rule.foot)] + bands))
        }
    }

    // MARK: Scrolling

    /// A box that scrolls, as a wheel over it finds it.
    public struct Hit: Sendable, Equatable {
        public var key: String
        public var offset: Double, reach: Double
        public var rule: ScrollBoxRule
        /// Its edges on the page.
        public var top: Double, bottom: Double
    }

    /// The boxes that scroll under page offset `y`, `x` across the pane, the innermost first.
    public func boxes(at y: Double, x: Double) -> [Hit] {
        guard !levels.isEmpty, y >= 0, y < total else { return [] }
        let block = block(at: y).index
        return levels.indices.compactMap { hit(block, $0) }
            .filter { y >= $0.top && y < $0.bottom && x >= $0.rule.left && x < $0.rule.right }
    }

    /// The innermost box block `block` scrolls in.
    public func innermostBox(of block: Int) -> Hit? { levels.indices.lazy.compactMap { hit(block, $0) }.first }

    private func hit(_ block: Int, _ level: Int) -> Hit? {
        guard block < folded, let at = levels[level].box(holding: block), case let placed = levels[level].boxes[at], placed.scrolls
        else { return nil }
        let entry = placed.box.blocks.lowerBound, rule = placed.box.rule
        // Its top through the boxes around it, where it may be scrolled out.
        var top = levels[level].index.top(entry) + rule.head
        for outer in (level + 1)..<max(level + 1, levels.count) {
            let around = levels[outer].box(holding: entry).map { levels[outer].boxes[$0] }
            let start = around?.scrolls == true ? around?.box.blocks.lowerBound ?? entry : entry
            top += levels[outer].index.top(start) - under(outer).top(start) - (around?.offset ?? 0)
        }
        return Hit(key: placed.box.key, offset: placed.offset, reach: placed.reach, rule: rule, top: top, bottom: top + rule.height + rule.under)
    }

    /// Scrolls box `key` by `delta`. Returns whether it moved.
    @discardableResult
    public mutating func scroll(_ key: String, by delta: Double) -> Bool {
        guard let (level, at) = place(of: key) else { return false }
        let placed = levels[level].boxes[at], offset = min(max(0, placed.offset + delta), placed.reach)
        guard offset != placed.offset else { return false }
        levels[level].boxes[at].offset = offset
        return true
    }

    /// How far box `key` is scrolled; nil when it shows whole.
    func offset(of key: String) -> Double? { place(of: key).map { levels[$0.level].boxes[$0.at].offset } }

    func rule(of key: String) -> ScrollBoxRule? { place(of: key).map { levels[$0.level].boxes[$0.at].box.rule } }

    private func place(of key: String) -> (level: Int, at: Int)? {
        for level in levels.indices {
            if let at = levels[level].boxes.firstIndex(where: { $0.box.key == key && $0.scrolls }) { return (level, at) }
        }
        return nil
    }

    /// Scrolls the boxes around `block` just far enough to show it. Returns whether any moved.
    @discardableResult
    public mutating func reveal(_ block: Int) -> Bool {
        guard block < folded else { return false }
        var moved = false
        for level in levels.indices {
            guard let at = levels[level].box(holding: block), case let placed = levels[level].boxes[at], placed.scrolls else { continue }
            let rule = placed.box.rule, within = top(block, under: level) - under(level).top(placed.box.blocks.lowerBound) - rule.head
            let height = min(own.height(block), rule.height)
            var offset = min(placed.offset, max(0, within))
            offset = min(max(offset, within + height - rule.height), placed.reach)
            if offset != placed.offset { levels[level].boxes[at].offset = offset; moved = true }
        }
        return moved
    }
}
