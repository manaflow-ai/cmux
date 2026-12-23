import CoreGraphics
import Foundation

/// A part of a block wider than its box, which the reader scrolls sideways there (CSS `overflow-x: auto`): a table whose
/// words do not fit the column, or one line of a code card, a call's output or a diff, which scrolls with the card's
/// other lines.
public struct SidewaysBox: Sendable {
    /// The box, in block coordinates: how much of the content shows, its thumb's lane under the content included.
    public var rect: CGRect
    /// The content's whole width, from the box's left edge (a `shared` box's own line; the widest line counts).
    public var content: CGFloat
    /// The offset's name inside the item: a block that streams longer keeps its place.
    public var key: Int32
    /// How the content ends at an edge it runs past.
    public var edges: Edges
    /// The box's thumb, under its content (nil: another block of the box holds it).
    public var thumb: Thumb?
    /// The block is one line of the box, with the box's other lines in the blocks around it: they scroll together, as
    /// far as the widest of them (``TranscriptPresenter/lineWidth(_:bytes:)``). Then only these glyphs of the block
    /// scroll, in order from left to right; its rectangles (the card) and its other glyphs (its header) stay.
    public var shared: Range<Int>?
    /// How much of the box's right end its card's corner buttons cover while they show: its content ends short of them.
    public var veil: CGFloat = 0
    /// The box's own padding on both sides, which the width of its widest line leaves out.
    public var pad: CGFloat = 0
    /// What stays put at the box's left and its content passes under (an edit's bar): the thumb runs under it too.
    public var gutter: CGFloat = 0

    public enum Edges: Sendable, Equatable {
        /// Cut on the pixel.
        case cut
        /// The right edge fades over that many points (`mask-image: linear-gradient(to left, transparent, #000 32px)`).
        case fadeRight(CGFloat)
        /// Each edge fades over that many points, and the fade comes and goes (`.cv-table-wrap`).
        case fade(CGFloat)
    }

    /// A scrollbar's thumb in its lane at the box's foot.
    public struct Thumb: Sendable, Equatable {
        /// The lane's height, the thumb's clear border in it, and the thumb's least width with that border.
        public var lane: CGFloat, border: CGFloat, least: CGFloat
        public var timing: ThumbTiming
        public var color = ColorRole.scrollIndicator.rawValue
        public init(lane: CGFloat, border: CGFloat, least: CGFloat, timing: ThumbTiming) {
            self.lane = lane; self.border = border; self.least = least; self.timing = timing
        }

        /// The page's own sideways boxes, a table's and a Shell card's (`scrollers.ts` `SIDEWAYS_SCROLLER_CSS`).
        public static let page = Thumb(lane: 8, border: 2, least: 24, timing: .page)
        /// A highlighted card's (`@pierre/diffs`, `PIERRE_DIFFS_SCROLLER_CSS`).
        public static let code = Thumb(lane: 6, border: 1, least: 6, timing: .code)
    }

    public init(rect: CGRect, content: CGFloat, key: Int32, edges: Edges, thumb: Thumb?, shared: Range<Int>? = nil,
                veil: CGFloat = 0) {
        self.rect = rect; self.content = content; self.key = key; self.edges = edges; self.thumb = thumb
        self.shared = shared; self.veil = veil
    }

    /// Whether something of the block scrolls (an edit's hunk line only has the box: its words stay).
    var moves: Bool { shared?.isEmpty != true }

    /// How far it scrolls.
    public var reach: CGFloat { max(0, content - rect.width) }
    var scrolls: Bool { reach > 0.5 }
}

/// How a scrollbar's thumb comes as its box scrolls and goes after, in seconds.
public struct ThumbTiming: Sendable, Equatable {
    public var enter: Double, hold: Double, leave: Double

    /// The page's own thumbs (`scrollers.ts`).
    public static let page = ThumbTiming(enter: 0.12, hold: 0.8, leave: 0.24)
    /// A highlighted card's: at once.
    public static let code = ThumbTiming(enter: 0, hold: 0.8, leave: 0)
    /// Chromium's own overlay thumb.
    public static let overlay = ThumbTiming(enter: 0, hold: 0.5, leave: 0.2)
}

/// When a thumb came and when its box last scrolled.
private struct ThumbShow {
    var shown = -Double.infinity, scrolled = -Double.infinity

    /// Its box scrolled. Shown anew it fades in; scrolled again while it goes, it comes back from where it is.
    mutating func scroll(_ now: Double, _ timing: ThumbTiming) {
        let ink = ink(now, timing)
        if ink < 1, now >= scrolled + timing.hold { shown = now - timing.enter * (1 - (1 - ink).squareRoot()) }
        scrolled = now
    }

    /// How much of its ink shows, 0 to 1.
    func ink(_ now: Double, _ timing: ThumbTiming) -> Double {
        let since = now - scrolled - timing.hold
        if since >= timing.leave { return 0 }
        if since > 0 { let out = since / timing.leave; return 1 - out * out * (3 - 2 * out) }
        guard timing.enter > 0 else { return 1 }
        let t = min(1, max(0, (now - shown) / timing.enter))
        return 1 - (1 - t) * (1 - t)
    }
}

/// How far each sideways box is scrolled, and how its edges and thumb look at a time: an edge with more past it fades
/// (`sideways.ts`, `conversation.css` `.cv-table-wrap`), and the thumb shows while the box scrolls and goes 800 ms after
/// (`scrollers.ts` `followShownScrollerFade`).
public final class SidewaysScroll {
    public struct Key: Hashable, Sendable {
        public var item: String
        public var box: Int32
    }

    /// A box as a frame draws it.
    public struct Look: Sendable {
        /// How far its content is scrolled.
        public var offset: CGFloat = 0
        /// How wide each edge's fade is now.
        public var left: CGFloat = 0
        public var right: CGFloat = 0
        /// Whether they fade evenly (a plain CSS gradient), not on the table's softer curve.
        public var evenly = false
        /// The thumb, in block coordinates, and how much of its ink shows (0 to 1).
        public var thumb: CGRect = .zero
        public var ink: Double = 0
    }

    /// The clock its fades run on (seconds; a test sets its own).
    public var clock: () -> Double = { ProcessInfo.processInfo.systemUptime }
    /// Whether the edges glide to a new width (off under Reduce Motion; the thumb still fades, as the page's does).
    public var glides = true

    private static let edgeSeconds = 0.16

    private struct Edge {
        var from = 0.0, to = 0.0, at = -Double.infinity
        func value(_ now: Double) -> Double {
            let t = min(1, max(0, (now - at) / SidewaysScroll.edgeSeconds))
            return from + (to - from) * (1 - (1 - t) * (1 - t))
        }
        mutating func go(_ shown: Bool, _ now: Double, glides: Bool) {
            let next = shown ? 1.0 : 0
            guard next != to else { return }
            from = glides ? value(now) : next
            to = next
            at = now
        }
    }

    private struct State {
        var offset: CGFloat = 0
        var left = Edge(), right = Edge(from: 1, to: 1)
        var thumb = ThumbShow()
    }

    private var states: [Key: State] = [:]
    /// The thumbs of the boxes that scroll up and down (``ScrollBoxRule/bar``), by box.
    private var bars: [String: ThumbShow] = [:]
    private var settles = -Double.infinity

    public init() {}

    /// Whether an edge or a thumb is still changing, so the next frame differs from the last.
    public var isMoving: Bool { clock() < settles }

    public func offset(_ key: Key, _ box: SidewaysBox) -> CGFloat { min(states[key]?.offset ?? 0, box.reach) }

    /// Scrolls `box` by `delta` (to the right: more of its end). Returns whether it moved.
    @discardableResult
    public func scroll(_ key: Key, _ box: SidewaysBox, by delta: CGFloat) -> Bool {
        guard box.scrolls else { return false }
        var state = states[key] ?? State()
        let from = min(state.offset, box.reach), now = clock()
        state.offset = min(max(0, from + delta), box.reach)
        guard state.offset != from else { return false }
        let timing = box.thumb?.timing ?? .page
        state.thumb.scroll(now, timing)
        state.left.go(state.offset > 0.5, now, glides: glides)
        state.right.go(state.offset < box.reach - 0.5, now, glides: glides)
        states[key] = state
        settles = max(settles, now + max(timing.hold + timing.leave, Self.edgeSeconds))
        return true
    }

    /// The reader scrolled box `key` up or down: its thumb shows.
    public func scrolled(_ key: String, _ bar: ScrollBoxRule.Bar) {
        let now = clock()
        bars[key, default: ThumbShow()].scroll(now, bar.timing)
        settles = max(settles, now + bar.timing.hold + bar.timing.leave)
    }

    /// How much of box `key`'s thumb shows, 0 to 1.
    func ink(of key: String, _ bar: ScrollBoxRule.Bar) -> Double { bars[key]?.ink(clock(), bar.timing) ?? 0 }

    public func look(_ key: Key, _ box: SidewaysBox) -> Look? {
        guard box.scrolls else { return nil }
        let state = states[key] ?? State(), now = clock(), offset = min(state.offset, box.reach)
        var look = Look(offset: offset)
        switch box.edges {
        case .cut: break
        case .fadeRight(let width):
            look.right = offset < box.reach - 0.5 ? width : 0
            look.evenly = true
        case .fade(let width):
            look.left = width * CGFloat(state.left.value(now))
            look.right = width * CGFloat(state.right.value(now))
        }
        guard let thumb = box.thumb else { return look }
        let view = box.rect.width + box.gutter
        let width = max(thumb.least, view * view / (box.content + box.gutter))
        let x = box.rect.minX - box.gutter + (view - width) * offset / box.reach
        look.thumb = CGRect(x: x, y: box.rect.maxY - thumb.lane, width: width, height: thumb.lane)
            .insetBy(dx: thumb.border, dy: thumb.border)
        look.ink = state.thumb.ink(now, thumb.timing)
        return look
    }
}

extension TranscriptViewport {
    /// A sideways box under the pointer.
    public struct SidewaysHit {
        public let key: SidewaysScroll.Key
        public let box: SidewaysBox
    }

    func sidewaysKey(_ block: Int, _ box: SidewaysBox) -> SidewaysScroll.Key {
        SidewaysScroll.Key(item: document.items[Int(document.blocks[block].item)].id, box: box.key)
    }

    /// The box block `index` draws its text in, as wide as the widest line that scrolls in it.
    func box(_ index: Int, _ laid: LaidBlock) -> SidewaysBox? {
        guard var box = laid.sideways else { return nil }
        if box.shared != nil { box.content = max(box.content, document.runWidth(index) + box.pad) }
        return box
    }

    /// The box under a viewport point that has more to scroll to.
    public func sidewaysBox(at point: CGPoint) -> SidewaysHit? {
        guard let hit = hit(point), let found = sidewaysBox(ofBlock: hit.index), found.box.rect.contains(hit.local) else { return nil }
        return found
    }

    /// The box block `index` draws its text in, if it scrolls.
    public func sidewaysBox(ofBlock index: Int) -> SidewaysHit? {
        guard index < document.blockCount, let laid = document.cachedBlock(index), let box = box(index, laid), box.scrolls
        else { return nil }
        return SidewaysHit(key: sidewaysKey(index, box), box: box)
    }

    /// `point` of block `index` on the content scrolled under it, and whether that part shows there.
    func onContent(_ index: Int, _ laid: LaidBlock, _ point: CGPoint) -> (point: CGPoint, shows: Bool) {
        guard let box = box(index, laid), box.scrolls, box.moves else { return (point, true) }
        let x = min(max(point.x, box.rect.minX), box.rect.maxX)
        return (CGPoint(x: x + sideways.offset(sidewaysKey(index, box), box), y: point.y), x == point.x)
    }

    /// Where `rect` of the content of block `index` is, as that is scrolled.
    func onScreen(_ index: Int, _ laid: LaidBlock, _ rect: CGRect) -> CGRect {
        guard let box = box(index, laid), box.scrolls, box.moves else { return rect }
        return rect.offsetBy(dx: -sideways.offset(sidewaysKey(index, box), box), dy: 0)
    }
}
