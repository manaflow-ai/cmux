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
        /// Whether it fades in and out, or comes and goes at once.
        public var fades: Bool
        public init(lane: CGFloat, border: CGFloat, least: CGFloat, fades: Bool) {
            self.lane = lane; self.border = border; self.least = least; self.fades = fades
        }

        /// The page's own sideways boxes, a table's and a Shell card's (`scrollers.ts` `SIDEWAYS_SCROLLER_CSS`).
        public static let page = Thumb(lane: 8, border: 2, least: 24, fades: true)
        /// A highlighted card's (`@pierre/diffs`, `PIERRE_DIFFS_SCROLLER_CSS`).
        public static let code = Thumb(lane: 6, border: 1, least: 6, fades: false)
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

    private static let edgeSeconds = 0.16, thumbIn = 0.12, thumbHold = 0.8, thumbOut = 0.24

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
        var shown = -Double.infinity, scrolled = -Double.infinity
    }

    private var states: [Key: State] = [:]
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
        let ink = Self.ink(state, now, fades: true)
        // Shown anew it fades in; scrolled again while it goes, it comes back from where it is.
        if ink < 1, now >= state.scrolled + Self.thumbHold { state.shown = now - Self.thumbIn * (1 - (1 - ink).squareRoot()) }
        state.scrolled = now
        state.left.go(state.offset > 0.5, now, glides: glides)
        state.right.go(state.offset < box.reach - 0.5, now, glides: glides)
        states[key] = state
        settles = max(settles, now + Self.thumbHold + Self.thumbOut)
        return true
    }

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
        look.ink = Self.ink(state, now, fades: thumb.fades)
        return look
    }

    private static func ink(_ state: State, _ now: Double, fades: Bool) -> Double {
        guard fades else { return now < state.scrolled + thumbHold ? 1 : 0 }
        let out = (now - state.scrolled - thumbHold) / thumbOut
        guard out < 1 else { return 0 }
        if out > 0 { return 1 - out * out * (3 - 2 * out) }
        let t = min(1, max(0, (now - state.shown) / thumbIn))
        return 1 - (1 - t) * (1 - t)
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
        if box.shared != nil { box.content = max(box.content, document.runWidth(index)) }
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
}
