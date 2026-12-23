import CoreGraphics
import Foundation

/// Where the reader is, and what a frame draws. Platform-free: the Mac view scrolls it from wheel events, the
/// phone view from its UIScrollView.
///
/// Anchoring: when a block above the reading position changes height (an estimate replaced by its layout, a
/// width change), `offset` moves by the same amount, so the rows on screen stay put. A reader at the bottom
/// (`followsBottom`) stays at the bottom while an answer streams; a reader who scrolled up stays where they are.
public final class TranscriptViewport {
    public let document: TranscriptDocument
    public private(set) var offset: Double = 0
    public private(set) var height: Double = 0
    public var followsBottom = true
    /// Extra distance above and below the viewport laid out ahead of time.
    public var prefetchScreens: Double = 2
    /// The distance from the bottom within which a reader counts as at the bottom.
    public var bottomSlack: Double = 4
    /// Device pixels per point. Where the renderer snaps each edge and line itself (``TranscriptPresenter/snapsEdges``, as a
    /// browser does) a frame scrolls by whole pixels and its blocks keep their parts of one. Elsewhere its blocks start on
    /// whole pixels, so a card drawn in slices meets on a pixel edge at any offset.
    public var scale: Double = 1
    /// View points per point laid out here: a page's zoom. Everything but the host view's own coordinates is in laid-out points,
    /// as a page's is in CSS pixels.
    public var zoom: Double = 1

    /// Called when background layout changed heights (the host redraws, and on the phone sets content size and
    /// offset).
    public var onBackgroundLayout: (() -> Void)?

    /// Where the reader scrolled each table or card that runs past the column.
    public let sideways = SidewaysScroll()

    public init(document: TranscriptDocument) {
        self.document = document
    }

    public var maxOffset: Double { max(0, document.totalHeight - height) }
    public var isAtBottom: Bool { offset >= maxOffset - bottomSlack }
    /// The chat goes on under its last item here, which the host adds as the reader comes near: a reader who scrolls down to
    /// that item is not at the chat's end, and stays on it when the rest comes. One who asked for the end goes on to it.
    public var goesOn = false {
        didSet { if oldValue, !goesOn, isAtBottom, jump == nil { followsBottom = true } }
    }
    /// Whether the reader who got here by scrolling is at the chat's end, to stay there.
    public var isAtEnd: Bool { isAtBottom && !goesOn }

    /// A reader who is not at the end keeps what stands at the view's foot there as its height changes, not what stands at its
    /// top: the phone's keyboard and composer rise under the chat and cover its top.
    public var pinsFoot = false

    public func setHeight(_ newHeight: Double) {
        let grew = height > 0 && pinsFoot ? newHeight - height : 0
        height = newHeight
        if followsBottom { offset = maxOffset } else { offset = min(max(0, offset - grew), maxOffset) }
    }

    /// A scroll by the reader (wheel, drag, fling). Leaving the bottom stops following; reaching it resumes.
    public func scroll(by delta: Double) {
        setOffset(offset + delta, byReader: true)
    }

    public func setOffset(_ newOffset: Double, byReader: Bool) {
        offset = min(max(0, newOffset), maxOffset)
        restored = nil
        guard byReader else { return }
        jump = nil
        followsBottom = isAtEnd
        readerMoves &+= 1
    }

    // MARK: Jumps

    /// The jump under way (``reveal(note:inItem:still:now:)``, ``rideToEnd(still:now:)``).
    private var jump: JumpGlide?
    public var isJumping: Bool { jump != nil }
    /// Whether the reader is at the end and stays there, or rides to it.
    public var isEndBound: Bool { followsBottom || jump?.goal == .end }

    /// Rides to the chat's end and follows it from there, as the page's Jump to latest does (webviews `jumpToLatestWith`):
    /// of a long way only the last screen is ridden (`jumpGlideStart`). `still`: at once (Reduce Motion).
    public func rideToEnd(still: Bool, now: Double = ProcessInfo.processInfo.systemUptime) {
        guard !still, !isAtBottom else { followEnd(); return }
        readerMoves &+= 1
        followsBottom = false
        offset = max(offset, maxOffset - height)
        jump = JumpGlide(.end, from: offset, distance: maxOffset - offset, now: now, still: false)
    }

    /// Scrolls by `way` for a key (down: more of the end), what a glide of the last one still has to go included, as Chromium's
    /// key scrolls add up. Of a long way only the last screen is ridden. `still`: at once.
    public func glide(by way: Double, still: Bool, now: Double = ProcessInfo.processInfo.systemUptime) {
        let goal = goal(after: way)
        guard !still, abs(goal - offset) > 0.5 else { setOffset(goal, byReader: true); return }
        readerMoves &+= 1
        followsBottom = false
        offset = min(max(offset, goal - height), goal + height)
        jump = JumpGlide(.way(goal - offset), from: offset, distance: goal - offset, now: now, still: false)
    }

    /// Where the view is once it has gone `way` more than what a glide by the last one still has to.
    private func goal(after way: Double) -> Double {
        var left = 0.0
        if let jump, case .way(let whole) = jump.goal { left = jump.from + whole - offset }
        return min(max(0, offset + left + way), maxOffset)
    }

    /// Scrolls by `way` for a notch of a mouse's wheel, eased, with what the last one still has to go, as the page eases one
    /// (webviews `installWheelGlide`). `still`: at once.
    public func notch(by way: Double, still: Bool, now: Double = ProcessInfo.processInfo.systemUptime) {
        let goal = goal(after: way), spins = isJumping
        guard !still, abs(goal - offset) > 0.5 else { setOffset(goal, byReader: true); return }
        readerMoves &+= 1
        followsBottom = false
        jump = JumpGlide(.way(goal - offset), from: offset, distance: goal - offset, now: now, still: false, pace: spins ? .spin : .notch)
    }

    /// Puts the top of item `item` `under` points below the view's, as the page's prompt rail and its keys do (webviews
    /// `TranscriptMover.toRow`). With a `ride` it glides there when that is no more than a view away; else it is there at once. The
    /// view stops following the chat's end.
    public func show(item: Int, under: Double, ride: RowRide? = nil, now: Double = ProcessInfo.processInfo.systemUptime) {
        guard document.items.indices.contains(item), height > 0 else { return }
        let goal = JumpGlide.Goal.item(document.items[item].id, under: under)
        if let ride, let place = target(goal, from: offset), abs(place - offset) <= height {
            readerMoves &+= 1
            followsBottom = false
            jump = JumpGlide(goal, from: offset, distance: place - offset, now: now, still: false, pace: ride == .step ? .step : .jump)
        } else {
            land { self.document.head(ofItem: item) - under }
            stay()
        }
    }

    /// Rides to note `number` of item `id`, just far enough to show it whole (`scrollIntoView`'s "nearest"), as the page does
    /// for a click on its number. `still`: at once (Reduce Motion). Nothing when it shows already.
    public func reveal(note number: String, inItem id: String, still: Bool, now: Double = ProcessInfo.processInfo.systemUptime) {
        guard let index = document.items.firstIndex(where: { $0.id == id }),
              let leaf = document.items[index].leaves?.firstIndex(where: { $0.marks.contains { $0.kind == .note(number + ".") } }),
              let place = place(ofLeaf: Int32(leaf), in: index) else { return }
        let above = place.lowerBound < offset, below = place.upperBound > offset + height
        guard above != below else { return }
        readerMoves &+= 1
        followsBottom = false
        jump = JumpGlide(.leaf(Int32(leaf), item: id, above: above), from: offset, distance: target(place, above: above) - offset, now: now, still: still)
    }

    /// Where leaf `leaf` of item `index` lies, its room over it aside.
    private func place(ofLeaf leaf: Int32, in index: Int) -> ClosedRange<Double>? {
        guard let block = document.itemRange(ofItem: index).first(where: { document.blocks[$0].extra == leaf }) else { return nil }
        _ = document.laidBlock(block)
        let top = document.top(of: block), room = Double(document.items[index].leaves?[Int(leaf)].above ?? 0)
        return (top + room)...max(top + room, top + document.heights.height(block))
    }

    private func target(_ goal: JumpGlide.Goal, from: Double) -> Double? {
        switch goal {
        case .end: return maxOffset
        case .way(let way): return min(max(0, from + way), maxOffset)
        case .item(let id, let under):
            guard let index = document.items.firstIndex(where: { $0.id == id }) else { return nil }
            return min(max(0, document.head(ofItem: index) - under), maxOffset)
        case .leaf(let leaf, let id, let above):
            guard let index = document.items.firstIndex(where: { $0.id == id }) else { return nil }
            return place(ofLeaf: leaf, in: index).map { target($0, above: above) }
        }
    }

    private func target(_ place: ClosedRange<Double>, above: Bool) -> Double {
        // One taller than the view shows its nearer end.
        let fits = place.upperBound - place.lowerBound <= height
        return min(maxOffset, max(0, above == fits ? place.lowerBound : place.upperBound - height))
    }

    /// Moves the view along its jump, once a frame.
    func ride(now: Double = ProcessInfo.processInfo.systemUptime) {
        guard var ride = jump else { return }
        ride.settle(at: offset)
        guard let goal = target(ride.goal, from: ride.from) else { jump = nil; return }
        let next = ride.step(to: goal, now: now)
        offset = min(max(0, next.offset), maxOffset)
        jump = next.done ? nil : ride
        guard next.done else { return }
        switch ride.goal {
        case .end: followsBottom = isAtBottom
        // A row asked for stays where it was put.
        case .item: followsBottom = false
        case .way, .leaf: followsBottom = isAtEnd
        }
    }

    /// The control the reader pressed last, which ``keeping(itemID:inRowOf:_:)`` may hold in its place.
    public var pressed: (item: String, action: String)?
    /// The buttons that say so now (``did(_:ofItem:saying:)``).
    var done: [DoneControl] = []
    /// What the last press on a control at its item's foot held, and how far under the item's top the view was after it.
    var held: (item: String, foot: Bool, within: Double)?

    /// How many times the reader moved the view (a scroll, a drag, a disclosure they pressed): a host that placed the
    /// reader itself keeps that place through size changes until this moves.
    public private(set) var readerMoves = 0

    /// After the document changed (items appended, text streamed): a following reader stays at the bottom; any
    /// other reader keeps their offset (content above them did not move: only the newest item grows).
    public func contentChanged() {
        if followsBottom { offset = maxOffset } else { offset = min(offset, maxOffset) }
    }

    public func scrollToBottom() {
        followsBottom = true
        offset = maxOffset
    }

    /// The reader goes to the end and follows it (they sent a prompt), a jump under way let go.
    public func followEnd() {
        jump = nil
        readerMoves &+= 1
        scrollToBottom()
    }

    /// The view stays where it is: a jump under way is let go, and the end is not followed.
    func stay() {
        jump = nil
        followsBottom = false
    }

    public func scrollToTop() {
        followsBottom = false
        offset = 0
    }

    /// A height change at `block`: keeps the reading position when the block is above it.
    public func applyHeightChange(block: Int, delta: Double, anchor: Int) {
        guard delta != 0 else { return }
        if followsBottom {
            offset = maxOffset
        } else if block < anchor {
            offset = min(max(0, offset + delta), maxOffset)
        }
    }

    /// Lays out what shows from block `block` down to page offset `bottom`, `most` blocks at most.
    func layOut(from block: Int, to bottom: Double, most: Int = .max) {
        guard block < document.blockCount else { return }
        _ = document.laidBlock(block)
        var laid = 1
        // A layout changes what shows under it: settle, as a frame does.
        for _ in 0..<6 {
            var changed = false
            for piece in document.heights.pieces(from: document.top(of: block), to: bottom) where !document.isLaidOut(piece.index) {
                guard laid < most else { return }
                changed = settle(piece.index).changed || changed
                laid += 1
            }
            if !changed { return }
        }
    }

    /// Lays block `index` out: how much taller the page got, and whether the block's own height changed.
    private func settle(_ index: Int) -> (delta: Double, changed: Bool) {
        let before = document.heights.height(index), delta = document.laidBlock(index).heightDelta
        return (delta, document.heights.height(index) != before)
    }

    /// The block at the top of the viewport (the reading anchor).
    public var anchorBlock: Int { document.heights.block(at: offset).index }

    /// The item a rebuild put the reader back on, and how often they had moved then: it stands where it does until they move.
    private var restored: (id: String, item: Int, moves: Int)?

    /// The block that stays where it is on screen as heights are worked out: the one at the view's top, or lower down the item the
    /// reader was put back on. What came in over that one can show above it, and grew or shrank with it pushed along (the phone at
    /// 797ea3fc: 24 px as the turn before the first one came in).
    public var standingBlock: Int {
        let top = anchorBlock
        guard let held = restored, !followsBottom, held.moves == readerMoves else { return top }
        if held.item >= document.items.count || document.items[held.item].id != held.id {
            restored = document.items.firstIndex { $0.id == held.id }.map { (held.id, $0, held.moves) }
        }
        guard let item = restored?.item else { return top }
        let first = document.firstBlock(ofItem: item)
        return first > top && first < document.blockCount && document.top(of: first) < offset + height ? first : top
    }

    /// Where the reader is, by item id rather than offset or block number, so it survives `setItems` with items
    /// added above (history paged in), removed (the working line at a turn's end) or rebuilt.
    public struct ReadingAnchor {
        public let followsBottom: Bool
        /// Nearest first: the item at the top of the viewport, the others on screen below it, then those above.
        /// Each with a block of the item and the distance from that block's top to the viewport's top.
        let marks: [(id: String, block: Int, within: Double)]
        /// Where they stay when none of those is left.
        let offset: Double

        /// The place held by the first item that `moves` does not name: one that goes up with what comes in under it (a line
        /// that stands for the turns above it, or for steps still being read) holds it only when nothing else is left.
        public func passing(_ moves: (String) -> Bool) -> ReadingAnchor {
            ReadingAnchor(followsBottom: followsBottom, marks: marks.filter { !moves($0.id) } + marks.filter { moves($0.id) }, offset: offset)
        }
    }

    public var readingAnchor: ReadingAnchor {
        guard !followsBottom, document.blockCount > 0 else { return ReadingAnchor(followsBottom: followsBottom, marks: [], offset: offset) }
        let items = document.items
        // Lines of a box scroll there: the box holds the place.
        let top = document.heights.entry(of: anchorBlock)
        let topItem = Int(document.blocks[top].item)
        var marks: [(id: String, block: Int, within: Double)] = [
            (items[topItem].id, top - document.firstBlock(ofItem: topItem), offset - document.top(of: top)),
        ]
        var below = topItem + 1
        while below < items.count, marks.count < 8 {
            let start = document.firstBlock(ofItem: below)
            guard start < document.blockCount, document.top(of: start) < offset + height else { break }
            marks.append((items[below].id, 0, offset - document.top(of: start)))
            below += 1
        }
        for above in stride(from: topItem - 1, through: max(0, topItem - 8), by: -1) {
            marks.append((items[above].id, 0, offset - document.top(of: document.firstBlock(ofItem: above))))
        }
        return ReadingAnchor(followsBottom: false, marks: marks, offset: offset)
    }

    /// Puts the reader back after `document.setItems`: at the bottom if they followed it, else on the first of
    /// their marks still there, at the same distance into it (not following the bottom). `places`: the only items it can be among.
    public func restore(_ anchor: ReadingAnchor, among places: Range<Int>? = nil) {
        restored = nil
        guard !anchor.followsBottom else { scrollToBottom(); return }
        followsBottom = false
        let wanted = Set(anchor.marks.map(\.id))
        var found: [String: Int] = [:]
        for index in places ?? document.items.indices where wanted.contains(document.items[index].id) && found[document.items[index].id] == nil {
            found[document.items[index].id] = index
        }
        for mark in anchor.marks {
            guard let item = found[mark.id] else { continue }
            let blocks = document.itemRange(ofItem: item)
            guard !blocks.isEmpty else { continue }
            let block = min(blocks.upperBound - 1, blocks.lowerBound + mark.block)
            offset = min(max(0, document.top(of: block) + mark.within), maxOffset)
            restored = (mark.id, item, readerMoves)
            return
        }
        offset = min(anchor.offset, maxOffset)
    }

    /// A new width keeps the block at the top of the viewport, and how far into it the reader was (as a fraction).
    public func setWidth(_ width: CGFloat) {
        guard abs(width - document.context.width) > 0.5 else { return }
        relayout { document.setWidth(width) }
    }

    /// Lays everything out again (the presenter's fonts or column changed), with the reader kept where they are.
    public func relayout() { relayout { document.resetLayout() } }

    private func relayout(_ change: () -> Void) {
        let anchor = document.heights.block(at: offset), entry = document.heights.entry(of: anchor.index)
        let fraction = document.blockCount > 0 ? anchor.within / max(1, document.heights.height(anchor.index)) : 0
        let inBox = document.blockCount > 0 ? offset - document.top(of: entry) : 0
        change()
        if followsBottom {
            offset = maxOffset
        } else if document.blockCount > 0 {
            // A box is as tall at any width: a view whose top is in one stays as far into it.
            let within = entry == anchor.index ? fraction * document.heights.height(anchor.index) : inBox
            offset = min(maxOffset, document.top(of: entry) + within)
        }
    }

    /// The blocks the last frame drew (VoiceOver, hit tests between frames).
    public private(set) var lastFrameVisible: [VisibleBlock] = []

    /// When the words of a block the last frame drew go stale (ms since 1970, ``LaidBlock/changesAt``), or a done button's check: the host
    /// draws again then, as the page's one label clock wakes at the next minute a label's words change.
    public var nextChange: Double? { (lastFrameVisible.compactMap(\.block.changesAt) + [doneEnds].compactMap(\.self)).min() }

    /// One visible block of a frame: its layout and its top relative to the viewport's top.
    public struct VisibleBlock {
        public let index: Int
        public let block: LaidBlock
        public let y: Double
        /// How its sideways box is scrolled and faded now (nil: it has none, or everything fits).
        public let sideways: SidewaysScroll.Look?
        /// The boxes it shows in, from the viewport's top, the innermost first (``PageHeights/Piece/bands``).
        public var bands: [PageHeights.Band] = []
        /// The thumbs of the boxes this is the last block of on screen, drawn over everything in them.
        public var thumbs: [BoxThumb] = []
        /// The feet of the cards (``ScrollBoxRule/card``) this is the last block of on screen.
        public var feet: [CardFoot] = []

        /// A card's foot over what its box shows there: the corners' height of it, `bottom` from the viewport's top, in the
        /// boxes around the card's. `fade`: how far over its foot the box fades all it shows, the card's ring with it.
        public struct CardFoot {
            public var card: ScrollBoxRule.Card
            public var bottom: Double
            public var fade: Double
            public var bands: [PageHeights.Band]
        }

        public struct BoxThumb {
            /// From the viewport's top.
            public var rect: CGRect
            public var color: ColorIndex
            public var ink: Double
            /// Its box, run out as far as the thumb does, and those around it, the innermost first.
            public var bands: [PageHeights.Band]
        }

        /// The part of it from `top` to `bottom` (from the viewport's top) that its boxes let show.
        public func shown(_ top: Double, _ bottom: Double) -> (top: Double, bottom: Double) {
            bands.reduce((top, bottom)) { (min(max($0.0, $1.top), $1.bottom), max(min($0.1, $1.bottom), $1.top)) }
        }

        /// The part of `rect` its boxes let show; nil when they hide it all.
        public func shown(_ rect: CGRect) -> CGRect? {
            let (top, bottom) = shown(Double(rect.minY), Double(rect.maxY))
            return bands.isEmpty ? rect : bottom - top < 0.5 ? nil : CGRect(x: rect.minX, y: top, width: rect.width, height: bottom - top)
        }
    }

    /// What this frame draws. Lays out (on this thread) any visible block the background has not, keeping the
    /// anchor, and asks the background for the blocks around the viewport. Never returns a visible block without
    /// its layout, so a frame never shows a blank row.
    public func frame() -> (blocks: [VisibleBlock], syncLayouts: Int) {
        guard document.blockCount > 0, height > 0 else { lastFrameVisible = []; return ([], 0) }
        ride()
        var syncLayouts = 0
        var pieces = document.pieces(in: offset, height: height)
        // Words that read the time (a message's age) are laid out again once they went stale.
        document.expire(pieces.lazy.map(\.index))
        // Layout changes heights, which changes what is visible: settle (estimates are close, so 1-3 passes).
        for _ in 0..<6 {
            let anchor = standingBlock
            var changed = false
            for index in pieces.lazy.map(\.index) where !document.isLaidOut(index) {
                let laid = settle(index)
                syncLayouts += 1
                if laid.changed {
                    applyHeightChange(block: index, delta: laid.delta, anchor: anchor)
                    changed = true
                }
            }
            if !changed { break }
            pieces = document.pieces(in: offset, height: height)
        }
        // What hangs from a block just over the top shows there still.
        for index in stride(from: (pieces.first?.index ?? 0) - 1, through: max(0, (pieces.first?.index ?? 0) - 3), by: -1) {
            guard let laid = document.cachedBlock(index), let foot = laid.reach.map(\.maxY).max() else { continue }
            let top = end(of: index) - Double(laid.height)
            if top + Double(foot) > offset { pieces.insert(.init(index: index, top: top, bands: []), at: 0) }
        }
        // Each block on a whole pixel of its own drew a line under one 42.75 tall a pixel from where the page has it (verify on
        // 768eb1fe, M1: 0 and -1 by turns down one reply).
        let snaps = document.presenter.snapsEdges, start = snaps ? snapped(offset) : offset
        let place = { (y: Double) in snaps ? y - start : self.snapped(y - start) }
        var visible = pieces.map { piece -> VisibleBlock in
            let laid = document.laidBlock(piece.index).block
            return VisibleBlock(index: piece.index, block: laid, y: place(piece.top),
                                sideways: box(piece.index, laid).flatMap { sideways.look(sidewaysKey(piece.index, $0), $0) },
                                bands: piece.bands.map { band in
                                    var band = band
                                    band.top = place(band.top)
                                    band.bottom = place(band.bottom)
                                    return band
                                })
        }
        for index in visible.indices {
            for (depth, band) in visible[index].bands.enumerated() {
                if let card = band.card, index + 1 == visible.count || !visible[index + 1].bands.contains(where: { $0.card == card && $0.bottom == band.bottom }) {
                    visible[index].feet.append(.init(card: card, bottom: band.bottom, fade: band.fadesAll ? band.fadeBottom : 0, bands: Array(visible[index].bands[(depth + 1)...])))
                }
                guard let thumb = band.thumb,
                      index + 1 == visible.count || !visible[index + 1].bands.contains(where: { $0.thumb?.key == thumb.key }) else { continue }
                let ink = sideways.ink(of: thumb.key, thumb.bar)
                guard ink > 0 else { continue }
                let rect = CGRect(x: thumb.x, y: band.top + thumb.y, width: thumb.bar.width, height: thumb.height)
                // The fade over what lies further down hides the thumb below the lines too.
                var own = band
                own.over = max(own.over, thumb.bar.over)
                if own.fadeBottom == 0 { own.bottom += thumb.bar.under }
                visible[index].thumbs.append(.init(rect: rect, color: thumb.bar.color, ink: ink, bands: [own] + visible[index].bands[(depth + 1)...]))
            }
        }
        prefetchAround(pieces)
        document.trimCache(keeping: pieces.map(\.index))
        lastFrameVisible = visible
        return (visible, syncLayouts)
    }

    /// On a whole pixel. Half a pixel rounds up on both sides of the viewport's top: `rounded()` took a block above it
    /// (y < 0) down and the next one up, a pixel apart for a whole-pixel height (verify 627660d 3-code-stray-line).
    private func snapped(_ y: Double) -> Double { scale > 0 ? (y * scale + 0.5).rounded(.down) / scale : y }

    private var lastPrefetch: [Int]?
    /// The pictures on screen and as far around it as blocks are laid out ahead, the nearest first: their host loads them. Told
    /// again whenever other blocks are.
    public var onPictures: (([String]) -> Void)?
    /// How many lines past each end of what a long box shows are laid out ahead: one swipe's worth.
    private static let boxReach = 40

    private func prefetchAround(_ shown: [PageHeights.Piece]) {
        let margin = height * prefetchScreens
        let below = document.pieces(in: offset + height, height: margin).map(\.index)
        let above = offset > 0 ? document.heights.pieces(from: max(0, offset - margin), to: offset).map(\.index) : []
        // Nearest first: a box's hidden lines, then below and above, outward.
        var order: [Int] = []
        order.reserveCapacity(below.count + above.count)
        for (at, piece) in shown.enumerated() where !piece.bands.isEmpty {
            if at == 0 || shown[at - 1].index < piece.index - 1 { order += (max(0, piece.index - Self.boxReach)..<piece.index).reversed() }
            if at + 1 == shown.count || shown[at + 1].index > piece.index + 1 {
                order += (piece.index + 1)..<max(piece.index + 1, min(document.blockCount, piece.index + 1 + Self.boxReach))
            }
        }
        for step in 0..<max(below.count, above.count) {
            if step < below.count { order.append(below[step]) }
            if step < above.count { order.append(above[above.count - 1 - step]) }
        }
        guard order != lastPrefetch else { return }
        lastPrefetch = order
        if let onPictures, case let near = document.pictures(in: shown.map(\.index) + order), !near.isEmpty { onPictures(near) }
        document.prefetch(order, anchor: { [weak self] in self?.standingBlock ?? 0 }) { [weak self] landed, anchor in
            guard let self else { return }
            for (index, delta) in landed { self.applyHeightChange(block: index, delta: delta, anchor: anchor) }
            self.lastPrefetch = nil
            self.onBackgroundLayout?()
        }
    }

    // MARK: Hit testing

    /// The block under a viewport point, and the point in that block's coordinates.
    public func hit(_ point: CGPoint) -> (index: Int, local: CGPoint)? {
        guard document.blockCount > 0 else { return nil }
        let documentY = offset + Double(point.y)
        let (index, within) = document.heights.block(at: min(max(0, documentY), max(0, document.totalHeight - 0.5)))
        return (index, CGPoint(x: point.x, y: CGFloat(within)))
    }

    public func link(at point: CGPoint) -> String? {
        guard let hit = hit(point), let laid = document.cachedBlock(hit.index) else { return nil }
        let on = onContent(hit.index, laid, hit.local)
        return on.shows ? laid.link(at: on.point) : nil
    }

    /// Whether `point` is over text (hover: a block not laid out yet counts as text, and is not laid out for it).
    public func isText(at point: CGPoint) -> Bool {
        guard let hit = hit(point) else { return false }
        guard let laid = document.cachedBlock(hit.index) else { return true }
        let on = onContent(hit.index, laid, hit.local)
        return on.shows && laid.isText(at: on.point)
    }

    public func position(at point: CGPoint) -> TranscriptPosition? {
        guard let hit = hit(point) else { return nil }
        let laid = document.laidBlock(hit.index).block
        return TranscriptPosition(block: hit.index, index: laid.index(at: onContent(hit.index, laid, hit.local).point))
    }
}

/// What VoiceOver reads: one element per visible item (its whole text), with the item's frame on screen.
public struct TranscriptAccessibilityItem {
    public let item: Int
    public let frame: CGRect
    public let label: String
    public let links: [String]

    public static func visible(_ blocks: [TranscriptViewport.VisibleBlock], document: TranscriptDocument,
                               width: CGFloat) -> [TranscriptAccessibilityItem] {
        var out: [TranscriptAccessibilityItem] = []
        var current: (item: Int, top: Double, bottom: Double, text: [String], links: [String])?
        var lastBlock = -1
        func flush() {
            guard let current else { return }
            let item = document.items[current.item]
            let who = item.role == .user ? "You" : "Agent"
            var what: String
            switch item.kind {
            case .tool: what = "Tool call, \(item.title), \(item.status == .failed ? "failed" : "completed"). "
            case .diff: what = "Edit, \(item.title). "
            case .image: what = "Image. "
            case .thought: what = "Thinking. "
            case .text: what = ""
            }
            if let kind = document.presenter.accessibilityKind(item) { what = kind }
            out.append(TranscriptAccessibilityItem(
                item: current.item,
                frame: CGRect(x: 0, y: current.top, width: Double(width), height: current.bottom - current.top),
                label: "\(who): \(what)\(current.text.joined(separator: "\n"))",
                links: current.links))
        }
        for visible in blocks where visible.index < document.blockCount {
            let item = Int(document.blocks[visible.index].item)
            // Chrome (an action row) is read as its buttons, not as an item.
            guard item < document.items.count, !document.presenter.isChrome(document.items[item]) else { continue }
            let shown = visible.shown(visible.y, visible.y + Double(visible.block.height))
            if current?.item != item {
                flush()
                current = (item, shown.top, shown.top, [], [])
            }
            current?.bottom = shown.bottom
            // A long box's first and last line can show in two parts.
            if visible.index == lastBlock { continue }
            lastBlock = visible.index
            if case .chart(let chart)? = document.items[item].leaf(of: document.blocks[visible.index])?.kind { current?.text.append(chart.label) }
            current?.text.append(InlineRoom.words(visible.block.text))
            current?.links.append(contentsOf: visible.block.links)
        }
        flush()
        return out
    }
}
