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
    /// Device pixels per point: a frame's blocks start on whole pixels, so a card drawn in slices meets on a pixel
    /// edge and its 1 px ring lands crisp at any offset (verify 558bb23 7c: a seam under a heading in an opened
    /// message's card, the Details card's top edge soft over two rows).
    public var scale: Double = 1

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

    public func setHeight(_ newHeight: Double) {
        height = newHeight
        if followsBottom { offset = maxOffset } else { offset = min(offset, maxOffset) }
    }

    /// A scroll by the reader (wheel, drag, fling). Leaving the bottom stops following; reaching it resumes.
    public func scroll(by delta: Double) {
        setOffset(offset + delta, byReader: true)
    }

    public func setOffset(_ newOffset: Double, byReader: Bool) {
        offset = min(max(0, newOffset), maxOffset)
        guard byReader else { return }
        followsBottom = isAtBottom
        readerMoves &+= 1
    }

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

    /// Runs `edit`, the reader's own (a disclosure they pressed on item `id`), keeping that item's row where it was on
    /// screen, as a web page keeps the row a reader clicks: what opens under it grows down, and the view follows the
    /// bottom after only if it is still there (verify 558bb23: a fold opened at the bottom moved its row up 64-130).
    /// Closed at the end, what went pulls the rows above down and the view stays at the bottom (React's bottom stack).
    public func keeping(itemID id: String?, _ edit: () -> Void) {
        let row = { (id: String) in self.document.items.firstIndex { $0.id == id }.map { self.document.firstBlock(ofItem: $0) } }
        guard let id, let before = row(id) else { edit(); return }
        let screen = document.top(of: before) - offset
        edit()
        guard let after = row(id) else { return }
        let top = document.top(of: after) - screen
        // Whether the view is still at the bottom is read off laid-out heights, not estimates: from the row to just
        // past the view's foot, what the next frame draws anyway. A replaced row's estimate can be far under its
        // height (the chat's last footer, which holds the pane's bottom room), so opening the last turn's fold at the
        // end read as still at the bottom, and the next frame's layout pinned the row 41 up (verify 627660d).
        var index = after
        while index < document.blockCount, document.top(of: index) < top + height + bottomSlack {
            _ = document.laidBlock(index)
            index += 1
        }
        setOffset(top, byReader: true)
    }

    /// The block at the top of the viewport (the reading anchor).
    public var anchorBlock: Int { document.heights.block(at: offset).index }

    /// Where the reader is, by item id rather than offset or block number, so it survives `setItems` with items
    /// added above (history paged in), removed (the working line at a turn's end) or rebuilt.
    public struct ReadingAnchor {
        public let followsBottom: Bool
        /// Nearest first: the item at the top of the viewport, the others on screen below it, then those above.
        /// Each with a block of the item and the distance from that block's top to the viewport's top.
        let marks: [(id: String, block: Int, within: Double)]
    }

    public var readingAnchor: ReadingAnchor {
        guard !followsBottom, document.blockCount > 0 else { return ReadingAnchor(followsBottom: followsBottom, marks: []) }
        let items = document.items
        let top = document.heights.block(at: offset)
        let topItem = Int(document.blocks[top.index].item)
        var marks: [(id: String, block: Int, within: Double)] = [
            (items[topItem].id, top.index - document.firstBlock(ofItem: topItem), top.within),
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
        return ReadingAnchor(followsBottom: false, marks: marks)
    }

    /// Puts the reader back after `document.setItems`: at the bottom if they followed it, else on the first of
    /// their marks still there, at the same distance into it (not following the bottom).
    public func restore(_ anchor: ReadingAnchor) {
        guard !anchor.followsBottom else { scrollToBottom(); return }
        followsBottom = false
        let wanted = Set(anchor.marks.map(\.id))
        var found: [String: Int] = [:]
        for (index, item) in document.items.enumerated() where wanted.contains(item.id) && found[item.id] == nil {
            found[item.id] = index
        }
        for mark in anchor.marks {
            guard let item = found[mark.id] else { continue }
            let blocks = document.itemRange(ofItem: item)
            guard !blocks.isEmpty else { continue }
            let block = min(blocks.upperBound - 1, blocks.lowerBound + mark.block)
            offset = min(max(0, document.top(of: block) + mark.within), maxOffset)
            return
        }
        offset = min(offset, maxOffset)
    }

    /// A new width keeps the block at the top of the viewport, and how far into it the reader was (as a fraction).
    public func setWidth(_ width: CGFloat) {
        guard abs(width - document.context.width) > 0.5 else { return }
        let anchor = document.heights.block(at: offset)
        let fraction = document.blockCount > 0 ? anchor.within / max(1, document.heights.height(anchor.index)) : 0
        document.setWidth(width)
        if followsBottom {
            offset = maxOffset
        } else if document.blockCount > 0 {
            offset = min(maxOffset, document.top(of: anchor.index) + fraction * document.heights.height(anchor.index))
        }
    }

    /// The blocks the last frame drew (VoiceOver, hit tests between frames).
    public private(set) var lastFrameVisible: [VisibleBlock] = []

    /// When the words of a block the last frame drew go stale (ms since 1970, ``LaidBlock/changesAt``): the host
    /// draws again then, as the page's one label clock wakes at the next minute a label's words change.
    public var nextChange: Double? { lastFrameVisible.compactMap(\.block.changesAt).min() }

    /// One visible block of a frame: its layout and its top relative to the viewport's top.
    public struct VisibleBlock {
        public let index: Int
        public let block: LaidBlock
        public let y: Double
        /// How its sideways box is scrolled and faded now (nil: it has none, or everything fits).
        public let sideways: SidewaysScroll.Look?
    }

    /// What this frame draws. Lays out (on this thread) any visible block the background has not, keeping the
    /// anchor, and asks the background for the blocks around the viewport. Never returns a visible block without
    /// its layout, so a frame never shows a blank row.
    public func frame() -> (blocks: [VisibleBlock], syncLayouts: Int) {
        guard document.blockCount > 0, height > 0 else { lastFrameVisible = []; return ([], 0) }
        var syncLayouts = 0
        // Words that read the time (a message's age) are laid out again once they went stale.
        document.expire(document.blockRange(in: offset, height: height))
        // Layout changes heights, which changes what is visible: settle (estimates are close, so 1-3 passes).
        for _ in 0..<6 {
            let anchor = anchorBlock
            let range = document.blockRange(in: offset, height: height)
            var changed = false
            for index in range where !document.isLaidOut(index) {
                let (_, delta) = document.laidBlock(index)
                syncLayouts += 1
                if delta != 0 {
                    applyHeightChange(block: index, delta: delta, anchor: anchor)
                    changed = true
                }
            }
            if !changed { break }
        }
        let range = document.blockRange(in: offset, height: height)
        var visible: [VisibleBlock] = []
        visible.reserveCapacity(range.count)
        var y = document.top(of: range.lowerBound) - offset
        for index in range {
            let laid = document.laidBlock(index).block
            // Half a pixel rounds up on both sides of the viewport's top: `rounded()` took a block above it (y < 0)
            // down and the next one up, a pixel apart for a whole-pixel height (verify 627660d 3-code-stray-line).
            visible.append(VisibleBlock(index: index, block: laid, y: scale > 0 ? (y * scale + 0.5).rounded(.down) / scale : y,
                                        sideways: box(index, laid).flatMap { sideways.look(sidewaysKey(index, $0), $0) }))
            y += document.heights.height(index)
        }
        prefetchAround(range)
        document.trimCache(keeping: range)
        lastFrameVisible = visible
        return (visible, syncLayouts)
    }

    private var lastPrefetch: Range<Int>?

    private func prefetchAround(_ range: Range<Int>) {
        let margin = height * prefetchScreens
        let wide = document.blockRange(in: max(0, offset - margin), height: height + 2 * margin)
        guard wide != lastPrefetch else { return }
        lastPrefetch = wide
        // Nearest first: below then above, outward.
        var order: [Int] = []
        order.reserveCapacity(wide.count)
        var below = range.upperBound
        var above = range.lowerBound - 1
        while below < wide.upperBound || above >= wide.lowerBound {
            if below < wide.upperBound { order.append(below); below += 1 }
            if above >= wide.lowerBound { order.append(above); above -= 1 }
        }
        document.prefetch(order, anchor: { [weak self] in self?.anchorBlock ?? 0 }) { [weak self] landed, anchor in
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
            if current?.item != item {
                flush()
                current = (item, visible.y, visible.y, [], [])
            }
            current?.bottom = visible.y + Double(visible.block.height)
            current?.text.append(visible.block.text)
            current?.links.append(contentsOf: visible.block.links)
        }
        flush()
        return out
    }
}
