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

    /// Called when background layout changed heights (the host redraws, and on the phone sets content size and
    /// offset).
    public var onBackgroundLayout: (() -> Void)?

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
        if byReader { followsBottom = isAtBottom }
    }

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

    /// The block at the top of the viewport (the reading anchor).
    public var anchorBlock: Int { document.heights.block(at: offset).index }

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

    /// One visible block of a frame: its layout and its top relative to the viewport's top.
    public struct VisibleBlock {
        public let index: Int
        public let block: LaidBlock
        public let y: Double
    }

    /// What this frame draws. Lays out (on this thread) any visible block the background has not, keeping the
    /// anchor, and asks the background for the blocks around the viewport. Never returns a visible block without
    /// its layout, so a frame never shows a blank row.
    public func frame() -> (blocks: [VisibleBlock], syncLayouts: Int) {
        guard document.blockCount > 0, height > 0 else { lastFrameVisible = []; return ([], 0) }
        var syncLayouts = 0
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
            visible.append(VisibleBlock(index: index, block: laid, y: y))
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
        document.prefetch(order) { [weak self] landed in
            guard let self else { return }
            let anchor = self.anchorBlock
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
        return laid.link(at: hit.local)
    }

    public func position(at point: CGPoint) -> TranscriptPosition? {
        guard let hit = hit(point) else { return nil }
        let laid = document.laidBlock(hit.index).block
        return TranscriptPosition(block: hit.index, index: laid.index(at: hit.local))
    }
}

/// A place in the transcript: a block and a UTF-16 index into its display text.
public struct TranscriptPosition: Comparable, Sendable {
    public var block: Int
    public var index: Int
    public init(block: Int, index: Int) { self.block = block; self.index = index }
    public static func < (a: Self, b: Self) -> Bool { a.block != b.block ? a.block < b.block : a.index < b.index }
}

/// A selection across blocks: what is highlighted, and what copy writes.
public struct TranscriptSelection: Sendable {
    public var anchor: TranscriptPosition
    public var focus: TranscriptPosition
    public init(anchor: TranscriptPosition, focus: TranscriptPosition) { self.anchor = anchor; self.focus = focus }

    public var lower: TranscriptPosition { min(anchor, focus) }
    public var upper: TranscriptPosition { max(anchor, focus) }
    public var isEmpty: Bool { anchor == focus }

    /// The UTF-16 range selected inside `block` (nil when the block is outside the selection).
    public func range(in block: Int, length: Int) -> (Int, Int)? {
        let lower = lower, upper = upper
        guard block >= lower.block, block <= upper.block else { return nil }
        let from = block == lower.block ? lower.index : 0
        let to = block == upper.block ? upper.index : length
        return from < to || block != upper.block ? (from, max(from, to)) : nil
    }

    /// The selected text: blocks joined by newlines (a blank line between items).
    public func text(in document: TranscriptDocument) -> String {
        let lower = lower, upper = upper
        var out = ""
        var previousItem: Int32?
        for block in lower.block...upper.block {
            let text = document.displayText(block) as NSString
            let from = block == lower.block ? min(lower.index, text.length) : 0
            let to = block == upper.block ? min(upper.index, text.length) : text.length
            let item = document.blocks[block].item
            if let previousItem { out += previousItem == item ? "\n" : "\n\n" }
            previousItem = item
            if to > from { out += text.substring(with: NSRange(location: from, length: to - from)) }
        }
        return out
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
            let what: String
            switch item.kind {
            case .tool: what = "Tool call, \(item.title), \(item.status == .failed ? "failed" : "completed"). "
            case .diff: what = "Edit, \(item.title). "
            case .image: what = "Image. "
            case .thought: what = "Thinking. "
            case .text: what = ""
            }
            out.append(TranscriptAccessibilityItem(
                item: current.item,
                frame: CGRect(x: 0, y: current.top, width: Double(width), height: current.bottom - current.top),
                label: "\(who): \(what)\(current.text.joined(separator: "\n"))",
                links: current.links))
        }
        for visible in blocks {
            let item = Int(document.blocks[visible.index].item)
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
