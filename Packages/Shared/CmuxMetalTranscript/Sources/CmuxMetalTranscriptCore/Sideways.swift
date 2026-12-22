import CoreGraphics
import Foundation

/// A part of a block wider than its box, which the reader scrolls sideways there (CSS `overflow-x: auto`): a table whose
/// words do not fit the column.
public struct SidewaysBox: Sendable {
    /// The box, in block coordinates: how much of the content shows, its thumb's lane under the content included.
    public var rect: CGRect
    /// The content's whole width, from the box's left edge.
    public var content: CGFloat
    /// The offset's name inside the item: a block that streams longer keeps its place.
    public var key: Int32
    /// How far in the content fades at an edge it runs past.
    public var fade: CGFloat

    /// The thumb's lane under the content (`--cmux-scroller-size`).
    public static let lane: CGFloat = 8

    public init(rect: CGRect, content: CGFloat, key: Int32, fade: CGFloat) {
        self.rect = rect; self.content = content; self.key = key; self.fade = fade
    }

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
        let ink = Self.ink(state, now)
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
        guard let state = states[key] else { return Look(right: box.fade) }
        let now = clock(), offset = min(state.offset, box.reach)
        let width = max(24, box.rect.width * box.rect.width / box.content)
        let x = box.rect.minX + (box.rect.width - width) * offset / box.reach
        return Look(offset: offset, left: box.fade * CGFloat(state.left.value(now)),
                    right: box.fade * CGFloat(state.right.value(now)),
                    // 2 px of clear border all round (`border: 2px solid transparent`).
                    thumb: CGRect(x: x + 2, y: box.rect.maxY - Self.thumbInset, width: width - 4, height: 4),
                    ink: Self.ink(state, now))
    }

    private static let thumbInset = SidewaysBox.lane - 2

    private static func ink(_ state: State, _ now: Double) -> Double {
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

    /// The box under a viewport point that has more to scroll to.
    public func sidewaysBox(at point: CGPoint) -> SidewaysHit? {
        guard let hit = hit(point), let box = document.cachedBlock(hit.index)?.sideways, box.scrolls,
              box.rect.contains(hit.local) else { return nil }
        return SidewaysHit(key: sidewaysKey(hit.index, box), box: box)
    }

    /// The box block `index` draws its text in, if it scrolls.
    public func sidewaysBox(ofBlock index: Int) -> SidewaysHit? {
        guard index < document.blockCount, let box = document.cachedBlock(index)?.sideways, box.scrolls else { return nil }
        return SidewaysHit(key: sidewaysKey(index, box), box: box)
    }

    /// `point` of block `index` on the content scrolled under it, and whether that part shows there.
    func onContent(_ index: Int, _ laid: LaidBlock, _ point: CGPoint) -> (point: CGPoint, shows: Bool) {
        guard let box = laid.sideways, box.scrolls else { return (point, true) }
        let x = min(max(point.x, box.rect.minX), box.rect.maxX)
        return (CGPoint(x: x + sideways.offset(sidewaysKey(index, box), box), y: point.y), x == point.x)
    }
}
