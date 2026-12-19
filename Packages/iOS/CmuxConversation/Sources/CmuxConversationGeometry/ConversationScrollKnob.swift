#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation

/// Where the transcript's scroll indicator is, in plain numbers.
///
/// The transcript holds a window of the conversation (`ConversationStore.windowTrimThreshold`
/// messages at most): the far side leaves memory and comes back as pages. The system's indicator
/// shows the place in the rows held, so it moved and changed length whenever the window did. This
/// one shows the place in the conversation as the reader has reached it since it opened, from
/// the oldest message read so far to the newest: `before` and `after` are how much of that lies
/// above the screen's top edge and below its bottom edge (``ConversationScrollKnobModel``), and
/// nothing here depends on which rows are held.
///
/// The bar is the system indicator's: as long as the screen's share of the conversation, never
/// shorter than `shortest`, `pad` from each end of its track, and shorter against an end the
/// content is pulled past.
public struct ConversationScrollKnobGeometry: Equatable, Sendable {
    /// The conversation above the screen's top edge and below its bottom edge.
    public var before: CGFloat = 0
    public var after: CGFloat = 0
    /// What the screen shows, and the conversation reached so far, in the same measure.
    public var visible: CGFloat = 0
    public var all: CGFloat = 0
    /// The track the bar runs in, top to bottom.
    public var track: CGFloat = 0
    /// How far the content is pulled past an end, in points: negative past the oldest message
    /// reached, positive past the newest.
    public var over: CGFloat = 0
    /// The scroll view's room above and below the content (under the header and the composer),
    /// added up. The system indicator's length is the scroll view's whole height over the
    /// content with that room, so it counts in both.
    public var margin: CGFloat = 0

    public init(before: CGFloat = 0, after: CGFloat = 0, visible: CGFloat = 0, all: CGFloat = 0, track: CGFloat = 0, over: CGFloat = 0, margin: CGFloat = 0) {
        self.before = before
        self.after = after
        self.visible = visible
        self.all = all
        self.track = track
        self.over = over
        self.margin = margin
    }

    /// The shortest the bar gets, its gap to each end of the track, and the shortest it is
    /// squeezed to against an end (the system indicator's own numbers, as the Workspaces list's
    /// indicator measured them).
    public static let shortest: CGFloat = 36
    public static let pad: CGFloat = 3
    public static let squeezed: CGFloat = 8

    /// How far the reader can scroll, in the conversation's measure.
    public var range: CGFloat { before + after }

    /// The conversation is longer than the screen, and the track has room for a bar.
    public var scrolls: Bool { visible > 0 && range > 0.5 && track > Self.shortest + Self.pad * 2 }

    /// The reader's place: 0 at the oldest message reached, 1 at the newest.
    public var place: CGFloat { range > 0 ? min(max(before / range, 0), 1) : 0 }

    public var length: CGFloat {
        let room = max(Self.shortest, track - Self.pad * 2)
        let margin = max(0, margin)
        return all > 0 ? min(max(Self.shortest, (track - Self.pad * 2) * (visible + margin) / (all + margin)), room) : Self.shortest
    }

    /// How far the bar's top travels from the oldest message reached to the newest.
    public var travel: CGFloat { max(0, track - Self.pad * 2 - length) }

    /// The bar: its top from the top of the track, and its length.
    public var bar: (top: CGFloat, length: CGFloat) {
        guard over != 0 else { return (Self.pad + travel * place, length) }
        let short = max(Self.squeezed, length - abs(over))
        return over < 0 ? (Self.pad, short) : (track - Self.pad - short, short)
    }

    /// The place a bar whose top is `barTop` shows.
    public func place(barTop: CGFloat) -> CGFloat {
        travel > 0 ? min(max((barTop - Self.pad) / travel, 0), 1) : 0
    }

    /// How much of the conversation lies above the screen at `place`.
    public func before(at place: CGFloat) -> CGFloat { range * min(max(place, 0), 1) }
}

/// The rows the transcript holds, as the indicator needs them: each acknowledged message's
/// number, oldest first, and where its row ends in the content.
///
/// A message's block runs from the end of the message before it to its own end, so the rows
/// between two messages (a date, a notice) and the spacing above a message belong to the message
/// they stand over.
public struct ConversationScrollKnobWindow: Equatable, Sendable {
    public var seqs: [Int]
    public var ends: [CGFloat]
    /// Where the first message's block starts: the top of the content, or below the row that
    /// waits for older messages.
    public var start: CGFloat
    public var contentHeight: CGFloat
    /// Nothing is older than the first message held.
    public var holdsStart: Bool
    /// The window ends at the conversation's newest message.
    public var holdsNewest: Bool

    public init(seqs: [Int] = [], ends: [CGFloat] = [], start: CGFloat = 0, contentHeight: CGFloat = 0,
                holdsStart: Bool = false, holdsNewest: Bool = true) {
        self.seqs = seqs
        self.ends = ends
        self.start = start
        self.contentHeight = contentHeight
        self.holdsStart = holdsStart
        self.holdsNewest = holdsNewest
    }

    var isUsable: Bool { !seqs.isEmpty && seqs.count == ends.count }

    /// The height of the messages held.
    var held: CGFloat { ends.last.map { $0 - start } ?? 0 }

    /// The height of the blocks at `range`.
    func height(_ range: Range<Int>) -> CGFloat {
        guard !range.isEmpty, range.lowerBound >= 0, range.upperBound <= ends.count else { return 0 }
        return ends[range.upperBound - 1] - (range.lowerBound == 0 ? start : ends[range.lowerBound - 1])
    }

    /// The first message numbered `seq` or later.
    func index(from seq: Int) -> Int {
        var low = 0, high = seqs.count
        while low < high {
            let mid = (low + high) / 2
            if seqs[mid] < seq { low = mid + 1 } else { high = mid }
        }
        return low
    }
}

/// One number a message, kept for a stretch of message numbers: 4 bytes each, with a sum for
/// every 256 so a stretch adds up without reading each.
public struct ConversationSeqWeights: Sendable {
    static let block = 256
    /// The number of `values[0]` (a multiple of `block`).
    private var base = 0
    /// NaN: nothing kept for that number.
    private var values: [Float] = []
    private var sums: [Double] = []
    private var counts: [Int32] = []
    /// Everything kept, added up, and how many.
    public private(set) var sum = 0.0
    public private(set) var count = 0

    public init() {}

    public subscript(seq: Int) -> CGFloat? {
        get {
            let index = seq - base
            guard index >= 0, index < values.count else { return nil }
            let value = values[index]
            return value.isNaN ? nil : CGFloat(value)
        }
        set {
            if newValue == nil, seq < base || seq >= base + values.count { return }
            reserve(seq)
            let index = seq - base, block = index / Self.block
            let old = values[index]
            if !old.isNaN {
                sums[block] -= Double(old)
                counts[block] -= 1
                sum -= Double(old)
                count -= 1
            }
            let new = newValue.map { Float($0) } ?? .nan
            values[index] = new
            if !new.isNaN {
                sums[block] += Double(new)
                counts[block] += 1
                sum += Double(new)
                count += 1
            }
        }
    }

    /// What is kept for the numbers in `range`: its sum, and how many.
    public func tally(_ range: Range<Int>) -> (sum: Double, count: Int) {
        let low = max(range.lowerBound - base, 0), high = min(range.upperBound - base, values.count)
        guard low < high else { return (0, 0) }
        var sum = 0.0, count = 0
        var index = low
        while index < high {
            let block = index / Self.block, end = (block + 1) * Self.block
            if index % Self.block == 0, end <= high {
                sum += sums[block]
                count += Int(counts[block])
                index = end
            } else {
                let stop = min(end, high)
                while index < stop {
                    let value = values[index]
                    if !value.isNaN {
                        sum += Double(value)
                        count += 1
                    }
                    index += 1
                }
            }
        }
        return (sum, count)
    }

    private static func floor(_ seq: Int) -> Int {
        seq - ((seq % block) + block) % block
    }

    private mutating func reserve(_ seq: Int) {
        if values.isEmpty {
            base = Self.floor(seq)
            values = Array(repeating: .nan, count: Self.block)
            sums = [0]
            counts = [0]
            return
        }
        if seq < base {
            // Older pages come one after another: room for more than this one.
            let grow = max(base - Self.floor(seq), Self.floor(values.count / 4))
            values.insert(contentsOf: repeatElement(.nan, count: grow), at: 0)
            sums.insert(contentsOf: repeatElement(0, count: grow / Self.block), at: 0)
            counts.insert(contentsOf: repeatElement(0, count: grow / Self.block), at: 0)
            base -= grow
        } else if seq >= base + values.count {
            let grow = Self.floor(seq) + Self.block - (base + values.count)
            values.append(contentsOf: repeatElement(.nan, count: grow))
            sums.append(contentsOf: repeatElement(0, count: grow / Self.block))
            counts.append(contentsOf: repeatElement(0, count: grow / Self.block))
        }
    }
}

/// How much of the conversation lies above and below the screen, for the scroll indicator.
///
/// The conversation counts as far as the reader has reached it since it opened (`known`, by
/// message number): from the oldest message a window has held to the newest. It opens at the
/// newest page, so the bar starts long; each older page the reader reaches adds to it, and the
/// bar gets shorter and sits lower, as the system's does over content that grows at its top
/// (Aziz, 2026-12-14: "in iMessage the indicator shrinks as I Scroll up to show an increased
/// scroll capacity. This is what I want ours to be like. I don't want us to prematurely make the
/// scroll indicator be a reflection of the list from the very top"). History the phone holds from
/// an earlier run counts when it is reached, like a page from the server.
///
/// The window is a part of that stretch, and moves: its far side is let go, and pages come back
/// from the phone's history or the server. The indicator may change only when the reader scrolls
/// and when the stretch grows (an older page reached for the first time, a new message), so each
/// message keeps one weight for as long as the conversation is open, whatever the window does:
///
/// - A message first met in the window weighs its measured height: its block, with the date or
///   notice over it. A change of its height in place (a reply that streams, an edit) changes
///   the weight by as much, as the system's indicator follows the content.
/// - A message known but never measured (what arrived below a reader far up in history) weighs
///   `estimate`: the mean measured height when the first such message was met. It keeps that
///   weight when it is later measured: weighing it anew would move the indicator under a reader
///   who did nothing.
///
/// The reader's place is the weight above the screen's top edge over the weight outside the
/// screen; inside a block it runs evenly through the block's height. So it is exact at both
/// ends, never runs backward, moves in proportion to the scroll wherever heights were measured
/// (in a conversation held whole it is the system's own place), and a trim or a page of known
/// messages changes nothing in it: the weights it adds up are the same before and after.
///
/// The other kinds are the ways tried first, kept so the bench measures all of them over the
/// same scroll (`cmux-next-ios/verify/chief-bench.md`): `held` (the system's: the place in the
/// rows held), `mean` (the Workspaces list's way: the messages outside the window at the mean
/// height of the ones held), `heights` (every measured height remembered as it is now, the rest
/// at the running mean), `extent` (what the system's indicator shows over content padded above
/// and below the window, the padding changed by exactly what leaves and comes back).
public struct ConversationScrollKnobModel: Sendable {
    public enum Kind: String, Sendable, CaseIterable {
        case anchored, held, mean, heights, extent
    }

    public let kind: Kind
    /// The stretch of the conversation reached since it opened, by message number.
    public private(set) var known: ClosedRange<Int>?
    /// The window as last laid out.
    public private(set) var window = ConversationScrollKnobWindow()
    /// What a message known but never measured weighs. Set once.
    public private(set) var estimate: CGFloat?
    /// Each message's weight (`anchored`), or its height as last measured (`heights`).
    public private(set) var weights = ConversationSeqWeights()

    /// The content under the newest acknowledged message (sends on their way, the typing row),
    /// as last seen at the conversation's end.
    private var tail: CGFloat = 0
    /// What lies above the window's first block, and below its last.
    private var lead: CGFloat = 0
    private var trail: CGFloat = 0
    /// Messages known above and below the window.
    private var above = 0
    private var below = 0
    /// `anchored`: the weight up to the end of each block.
    private var marks: [CGFloat] = []
    /// `extent`: the padding above and below the window.
    private var padAbove: CGFloat = 0
    private var padBelow: CGFloat = 0

    /// What a never-measured message weighs when nothing has been measured yet.
    static let fallbackEstimate: CGFloat = 80
    /// Numbers between two messages held that no message has (deleted ones): at most this many
    /// are looked at one by one.
    static let gapLimit = 4096

    public init(kind: Kind = .anchored) {
        self.kind = kind
    }

    private var weighsBlocks: Bool { kind == .anchored }

    /// The conversation reached so far, in the model's measure.
    public var all: CGFloat {
        weighsBlocks && !marks.isEmpty ? (marks.last ?? 0) + trail : lead + window.contentHeight + trail
    }

    /// What changed between two layouts, for the bench: `trim-older`, `trim-newer`,
    /// `page-older-known`, `page-newer-known` (the window moved over messages reached before),
    /// `page-older-new` (an older page reached for the first time), `live` (messages nobody
    /// had), `in-place` (a row held changed height),
    /// `jump` (another stretch), joined by `+`; empty when nothing did.
    public static func change(from previous: ConversationScrollKnobWindow, to next: ConversationScrollKnobWindow,
                              known: ClosedRange<Int>?) -> String {
        guard next.isUsable, let first = next.seqs.first, let last = next.seqs.last else { return "" }
        guard previous.isUsable, let wasFirst = previous.seqs.first, let wasLast = previous.seqs.last else { return "first" }
        if last < wasFirst || first > wasLast { return "jump" }
        var names: [String] = []
        if first > wasFirst {
            names.append("trim-older")
        } else if first < wasFirst {
            names.append(first >= (known?.lowerBound ?? wasFirst) ? "page-older-known" : "page-older-new")
        }
        if last < wasLast {
            names.append("trim-newer")
        } else if last > wasLast {
            names.append(last <= (known?.upperBound ?? wasLast) ? "page-newer-known" : "live")
        }
        if names.isEmpty, previous.seqs.count == next.seqs.count {
            let moved = abs(previous.contentHeight - next.contentHeight) > 0.01
                || zip(previous.ends, next.ends).contains { abs($0 - $1) > 0.01 }
            if moved { names.append("in-place") }
        } else if names.isEmpty {
            names.append("in-place")
        }
        return names.joined(separator: "+")
    }

    /// Messages up to `newest` arrived below a window far up in history: they are part of the
    /// conversation. Never narrows the stretch.
    public mutating func know(newest: Int) {
        guard let current = known, newest > current.upperBound, !window.holdsNewest else { return }
        if kind == .extent, window.isUsable {
            // The padding for what was not known before, at the mean height of the rows held.
            padBelow += window.held / CGFloat(window.seqs.count) * CGFloat(newest - current.upperBound)
        }
        known = current.lowerBound...newest
        derive()
    }

    /// The transcript laid its rows out.
    public mutating func sync(_ next: ConversationScrollKnobWindow) {
        let old = known, previous = window
        window = next
        guard next.isUsable, let first = next.seqs.first, let last = next.seqs.last else {
            derive()
            return
        }
        switch kind {
        case .anchored: weigh(next, from: previous, known: old)
        case .heights:
            for index in next.seqs.indices { weights[next.seqs[index]] = next.height(index..<index + 1) }
        case .extent: pad(from: previous, to: next, known: old)
        case .held, .mean: break
        }
        var lower = min(old?.lowerBound ?? first, first), upper = max(old?.upperBound ?? last, last)
        if next.holdsStart { lower = first }
        if next.holdsNewest { upper = last }
        known = lower...max(lower, upper)
        if kind == .extent {
            // At an end of what is known nothing is left to stand for: what the padding still
            // held there goes at once.
            if lower >= first { padAbove = 0 }
            if upper <= last { padBelow = 0 }
        }
        if next.holdsNewest { tail = max(0, next.contentHeight - (next.ends.last ?? 0)) }
        derive()
    }

    /// `anchored`: gives each message held its weight, by the rule above.
    private mutating func weigh(_ next: ConversationScrollKnobWindow, from previous: ConversationScrollKnobWindow, known old: ClosedRange<Int>?) {
        // The same stretch as the last layout (its newest end may have gained messages nobody
        // had): a measured message whose height changed in place (a reply that streams, an edit)
        // weighs that much more or less. Never across a trim or a page: a row can change with
        // its neighbours there (a reply shows its quote only while the quoted message is held),
        // and that is the window's doing, not the conversation's.
        if previous.isUsable, let was = previous.seqs.first, was == next.seqs.first,
           let wasLast = previous.seqs.last, let last = next.seqs.last,
           last == wasLast || (last > wasLast && wasLast >= (old?.upperBound ?? wasLast)) {
            for index in 0..<min(previous.seqs.count, next.seqs.count) {
                let seq = next.seqs[index]
                guard previous.seqs[index] == seq else { break }
                let change = next.height(index..<index + 1) - previous.height(index..<index + 1)
                if abs(change) > 0.01, let kept = weights[seq] { weights[seq] = max(0, kept + change) }
            }
        }
        // A page reached for the first time landed above the oldest message known: that message
        // was measured as the transcript's first row, with what the transcript draws above its
        // first row (a date), and is measured again now that it has its neighbour. The
        // conversation reached grew in this layout, so the indicator may move.
        if previous.isUsable, let wasFirst = previous.seqs.first, let first = next.seqs.first, first < wasFirst,
           let old, wasFirst == old.lowerBound, weights[wasFirst] != nil {
            let index = next.index(from: wasFirst)
            if index < next.seqs.count, next.seqs[index] == wasFirst { weights[wasFirst] = next.height(index..<index + 1) }
        }
        var before: Int?
        for (index, seq) in next.seqs.enumerated() {
            // A message known already keeps what it weighs, the estimate too.
            if old?.contains(seq) != true { weights[seq] = next.height(index..<index + 1) }
            if let before, seq - before > 1, seq - before <= Self.gapLimit {
                // No message has these numbers: nothing where they were never met, and nothing
                // where a measured message was (it is gone, and the content is shorter).
                for gap in (before + 1)..<seq where old?.contains(gap) != true || (weights[gap] ?? 0) != 0 {
                    weights[gap] = 0
                }
            }
            before = seq
        }
    }

    /// `extent`: the padding takes exactly what left the window, and gives exactly what came
    /// back.
    private mutating func pad(from previous: ConversationScrollKnobWindow, to next: ConversationScrollKnobWindow, known old: ClosedRange<Int>?) {
        guard previous.isUsable, let wasFirst = previous.seqs.first, let wasLast = previous.seqs.last,
              let first = next.seqs.first, let last = next.seqs.last else { return }
        if last < wasFirst || first > wasLast {
            // Another stretch (the jump to the newest message): the whole stays what it was.
            let whole = padAbove + previous.held + padBelow
            if next.holdsNewest {
                padBelow = 0
                padAbove = max(0, whole - next.held)
            } else {
                padAbove = next.held / CGFloat(next.seqs.count) * CGFloat(max(0, first - (old?.lowerBound ?? first)))
                padBelow = max(0, whole - next.held - padAbove)
            }
            return
        }
        if first > wasFirst {
            padAbove += previous.height(0..<previous.index(from: first))
        } else if first < wasFirst {
            // What comes back was known; a page nobody had before only adds to the content.
            let from = max(first, old?.lowerBound ?? wasFirst)
            padAbove = max(0, padAbove - next.height(next.index(from: from)..<next.index(from: wasFirst)))
        }
        if last < wasLast {
            padBelow += previous.height(previous.index(from: last + 1)..<previous.seqs.count)
        } else if last > wasLast {
            let through = min(last, old?.upperBound ?? wasLast)
            padBelow = max(0, padBelow - next.height(next.index(from: wasLast + 1)..<next.index(from: through + 1)))
        }
    }

    /// What lies above and below the window, from the stretch known and the weights.
    private mutating func derive() {
        marks.removeAll(keepingCapacity: true)
        lead = 0
        trail = 0
        above = 0
        below = 0
        guard let known, window.isUsable, let first = window.seqs.first, let last = window.seqs.last else { return }
        above = max(0, first - known.lowerBound)
        below = max(0, known.upperBound - last)
        let count = CGFloat(window.seqs.count)
        switch kind {
        case .held:
            break
        case .mean:
            let row = window.held / count
            lead = row * CGFloat(above)
            trail = row * CGFloat(below)
        case .heights:
            let mean = weights.count > 0 ? CGFloat(weights.sum) / CGFloat(weights.count) : window.held / count
            let over = weights.tally(known.lowerBound..<first), under = weights.tally((last + 1)..<(known.upperBound + 1))
            lead = CGFloat(over.sum) + mean * CGFloat(above - over.count)
            trail = CGFloat(under.sum) + mean * CGFloat(below - under.count)
        case .extent:
            lead = padAbove
            trail = padBelow
        case .anchored:
            let over = weights.tally(known.lowerBound..<first), under = weights.tally((last + 1)..<(known.upperBound + 1))
            let inside = weights.tally(first..<(last + 1))
            let unweighed = (above - over.count) + (below - under.count) + (last - first + 1 - inside.count)
            if estimate == nil, unweighed > 0 {
                // The first message known but never measured: the mean of what has been.
                estimate = weights.count > 0 ? max(1, CGFloat(weights.sum) / CGFloat(weights.count)) : Self.fallbackEstimate
            }
            let each = estimate ?? 0
            lead = CGFloat(over.sum) + each * CGFloat(above - over.count)
            trail = CGFloat(under.sum) + each * CGFloat(below - under.count) + tail
            marks.reserveCapacity(window.seqs.count)
            var place = lead
            var previous = first - 1
            for seq in window.seqs {
                if seq == previous + 1 {
                    place += weights[seq] ?? each
                } else {
                    let between = weights.tally((previous + 1)..<(seq + 1))
                    place += CGFloat(between.sum) + each * CGFloat(seq - previous - between.count)
                }
                marks.append(place)
                previous = seq
            }
        }
    }

    /// `anchored`: the weight above the content's `y`.
    private func weight(above y: CGFloat) -> CGFloat {
        let count = window.seqs.count
        if y <= window.start {
            // Above the oldest row held (the row that says a page is loading): point for point
            // into the messages known above it, so the page that lands there finds the screen
            // where it was.
            return above > 0 ? max(0, lead - (window.start - y)) : lead
        }
        let bottom = window.ends[count - 1]
        if y >= bottom {
            // Under the newest row held the content counts point for point: into the
            // conversation's own end, or into the messages known below.
            return marks[count - 1] + min(y - bottom, below == 0 ? tail : trail)
        }
        var low = 0, high = count - 1
        while low < high {
            let mid = (low + high) / 2
            if window.ends[mid] <= y { low = mid + 1 } else { high = mid }
        }
        let from = low == 0 ? window.start : window.ends[low - 1]
        let base = low == 0 ? lead : marks[low - 1]
        let height = window.ends[low] - from
        return base + (height > 0 ? (y - from) / height : 1) * (marks[low] - base)
    }

    /// The indicator for a screen that shows the content from `top` to `bottom` (the content's
    /// own coordinates), on a track `track` long.
    public func geometry(top: CGFloat, bottom: CGFloat, track: CGFloat, margin: CGFloat = 0) -> ConversationScrollKnobGeometry {
        var geometry = ConversationScrollKnobGeometry(track: track, margin: margin)
        let content = window.contentHeight
        if weighsBlocks, window.isUsable, marks.count == window.seqs.count {
            let all = (marks.last ?? 0) + trail
            geometry.before = weight(above: top)
            geometry.after = max(0, all - weight(above: bottom))
            geometry.all = all
            geometry.visible = bottom - top
            if top < 0, above == 0 { geometry.over = top }
            if bottom > content, below == 0 { geometry.over = bottom - content }
        } else {
            geometry.before = max(0, lead + top)
            geometry.after = max(0, trail + content - bottom)
            geometry.visible = bottom - top
            geometry.all = lead + content + trail
            if lead + top < 0 { geometry.over = lead + top }
            if trail + content - bottom < 0 { geometry.over = bottom - content - trail }
        }
        return geometry
    }

    /// The block the content's `y` is in, for the bench's trace: its message, what it weighs and
    /// how tall it is now.
    public func block(at y: CGFloat) -> (seq: Int, weight: CGFloat, height: CGFloat)? {
        let count = window.seqs.count
        guard weighsBlocks, window.isUsable, marks.count == count, y > window.start, y < window.ends[count - 1] else { return nil }
        var low = 0, high = count - 1
        while low < high {
            let mid = (low + high) / 2
            if window.ends[mid] <= y { low = mid + 1 } else { high = mid }
        }
        let from = low == 0 ? window.start : window.ends[low - 1]
        return (window.seqs[low], marks[low] - (low == 0 ? lead : marks[low - 1]), window.ends[low] - from)
    }

    /// Where in the content the screen's top edge is when `before` of the conversation lies above
    /// it, and whether that is in the rows held: above them (`-1`), below them (`1`), or in
    /// them (`0`, the place itself).
    public func contentY(before: CGFloat) -> (y: CGFloat, side: Int) {
        let count = window.seqs.count
        guard weighsBlocks, window.isUsable, marks.count == count else {
            let y = before - lead
            return (y, y < 0 && above > 0 ? -1 : y > window.contentHeight && below > 0 ? 1 : 0)
        }
        if before < lead { return (window.start, above > 0 ? -1 : 0) }
        if before >= marks[count - 1] {
            let past = before - marks[count - 1]
            return (window.ends[count - 1] + (below == 0 ? past : 0), below > 0 && past > 0 ? 1 : 0)
        }
        var low = 0, high = count - 1
        while low < high {
            let mid = (low + high) / 2
            if marks[mid] <= before { low = mid + 1 } else { high = mid }
        }
        let from = low == 0 ? window.start : window.ends[low - 1]
        let base = low == 0 ? lead : marks[low - 1]
        let span = marks[low] - base
        return (from + (span > 0 ? (before - base) / span : 0) * (window.ends[low] - from), 0)
    }
}
