// DEBUG and Demo builds only: the Workspaces stress suite's measure (WorkspacesStressUITests).
#if DEBUG
import CoreGraphics

/// Whether the row being read moves on screen in a way the person did not move the list
/// (the viewport principle under a busy Mac: rows arriving, leaving or entering Needs You above
/// the reader must not slide it, at rest or under a finger). Fed once a display frame; plain
/// values, so the rules are tested without UIKit (`ListReaderWatchTests`).
///
/// Read from the list's laid-out values (the reader's top in content space, the content offset)
/// and the finger's translation in the window, all of the same moment, never from what was drawn a
/// frame before (a measure of drawn positions against the pan saw the finger's own move a frame
/// late, as a shift: up to 57 pt per frame on stress run 46796549872).
///
/// Each frame is one ``Motion``:
/// - `still`: no finger moving, no coast, no bounce, no inset change. It counts once the list has
///   been still for `quietFrames` frames (the last step of a coast or an inset change lands on
///   either side of the display link). The reader may not move on screen at all.
/// - `dragging(delta)`: a finger drags the list 1:1 (inside its bounds, the pan already moving in
///   the last frame); `delta` is the finger's move this frame (down is positive). It counts at
///   once: the reader moves on screen by exactly `delta`. A finger resting on the list is
///   `dragging(0)`.
/// - `moving`: UIKit moves the list (a coast, a bounce or rubber band, the bars or the search
///   drawer changing its inset) or the finger lands or lifts. Not measured.
///
/// A counted frame's shift is how far the reader's move on screen (its move in content less the
/// offset's) differs from the finger's. A row drawn away from its laid-out place on screen once the
/// offset and the row's own place are still (`slide`: an animated apply sliding it under bounds that
/// do not move with it) is a shift too. Not while either moved this frame: what is drawn is the last
/// frame committed, which that move has not reached yet (a row moved in content by the finger's
/// move, the offset unchanged, is drawn a frame behind its new place, stress run p1b-ss7). Not in the
/// `topFrames` frames after the list was at its top either: there a row arriving moves the rows on
/// screen (a new row shows at the top), and their animation may still run once a finger takes the
/// list off the top (each fast stress case's second sample, with the switch on and off).
///
/// The reader is the list's rule (`WorkspacesListController.restore`): the first row at or below
/// the one being read that kept its place in the list order. A row that itself left for another
/// place (the reader going into Needs You) is not followed: the list keeps the row after it in
/// place, and that row is measured. Rows that kept their order are the longest run of the reader's
/// neighbours (`around` each side) still in increasing order; a slide moves every one of them, so
/// it still counts. `aboveChanges` counts the counted frames in which the rows above the reader
/// changed (which rows, in which order), so a run shows the load reached it.
struct ListReaderWatch: Equatable {
    enum Motion: Equatable {
        case still
        case dragging(CGFloat)
        case moving
        /// UIKit's coast after a fling, inside the list's bounds: `frames` display frames since the
        /// last one (more than one when frames were missed), each `decay` times the one before.
        case coasting(frames: Int, decay: CGFloat)
    }

    /// Over this, a frame moved the reader (acceptance SB).
    static let shiftBar: CGFloat = 0.5
    /// Still frames after UIKit's or the finger's last move before still frames count.
    static let quietFrames = 2
    /// Frames after the list was at its top in which a row drawn away from its place is not counted:
    /// a structure animation's 0.3 s at 120 Hz.
    static let topFrames = 40
    /// The reader's neighbours each side kept to tell a row that moved from rows that kept order.
    static let around = 3

    private(set) var samples = 0
    private(set) var draggedSamples = 0
    private(set) var shiftedFrames = 0
    private(set) var maxShift: CGFloat = 0
    /// The last frame's shift (0 when the frame was not counted): the performance monitor's.
    private(set) var lastShift: CGFloat = 0
    /// The last frame over the bar: still or dragged, its row, and what `detail` said of it.
    private(set) var lastShiftDetail = ""
    private(set) var aboveChanges = 0
    /// The worst frame, and each frame over the bar (the first 64), with what `detail` said of the
    /// row then: a failing UI test says how the row was drawn away from its place.
    private(set) var worst = ""
    private(set) var shiftLog: [String] = []
    /// The reader's neighbourhood in the list order last frame, the reader's place in it, and
    /// where the reader and the rows after it were laid out (their top in content space).
    private var window: [String] = []
    private var readerAt = 0
    private var lastY: [String: CGFloat] = [:]
    private var lastAbove = 0
    private var lastOffset: CGFloat = 0
    private var quiet = 0
    /// Frames since the list was last at its top (no reader); `Int.max` when it never was.
    private var sinceTop = Int.max
    /// While the list coasts: how far the coast alone moves the offset in the next display frame
    /// (nil before a coast's second frame).
    private var coastUnit: CGFloat?
    /// Coasting frames in which the layout moved the row being read (rows came, went or were
    /// sized above it), measured against the coast (`coasted`).
    private(set) var coastSamples = 0

    /// A coasting frame may be off the coast by this share of its own travel, and by this much at
    /// least, before it counts: the coast is UIKit's own curve, known here only by its last frame.
    static let coastSlack: CGFloat = 0.5
    static let coastBar: CGFloat = 2

    /// The offset's travel over `frames` display frames of a coast, as a multiple of its first
    /// frame's: 1 + decay + decay² + ...
    static func coastSpan(_ frames: Int, decay: CGFloat) -> CGFloat {
        (0..<max(1, frames)).reduce(CGFloat(0)) { $0 + pow(decay, CGFloat($1)) }
    }

    /// One display frame. `offset`: the content offset now. `order`: the list's rows in order now.
    /// `reader`: the row being read now (nil at the top of the list, where a new row shows at the
    /// top). `laid`: where a row is laid out now (its top in content space), nil when it is not
    /// laid out. `slide`: how far a row is drawn on screen from where it is laid out on screen (nil
    /// when not drawn). `places`: each row's place in `order`, when the caller keeps it (a long
    /// list watched every frame); `orderToken` then stands for the rows above the reader, with the
    /// reader's place (it moves whenever the order may have changed), instead of hashing them.
    mutating func frame(_ motion: Motion, offset: CGFloat, order: [String], reader: String?,
                        places: [String: Int]? = nil, orderToken: Int? = nil,
                        laid: (String) -> CGFloat?, slide: (String) -> CGFloat? = { _ in nil },
                        detail: (String) -> String = { _ in "" }) {
        lastShift = 0
        let finger: CGFloat?
        switch motion {
        case .still:
            quiet += 1
            finger = quiet > Self.quietFrames ? 0 : nil
        case .dragging(let delta):
            finger = delta
        case .moving, .coasting:
            quiet = 0
            finger = nil
        }
        var place: [String: Int] = places ?? [:]
        if places == nil { for (index, id) in order.enumerated() { place[id] = index } }
        func aboveKey(_ index: Int) -> Int {
            guard let orderToken else { return Self.key(order[..<index]) }
            var hasher = Hasher()
            hasher.combine(orderToken)
            hasher.combine(index)
            return hasher.finalize()
        }
        if let finger, let measured = keptRow(place), let now = laid(measured.id) {
            let id = measured.id
            samples += 1
            if case .dragging = motion { draggedSamples += 1 }
            let onScreen = (now - offset) - (measured.y - lastOffset)
            var shift = abs(onScreen - finger)
            // Drawn away from its place only once the offset and the row's place are still (the frame
            // on screen is the last one committed, which a move this frame has not reached yet), and
            // not while an animation that began at the top of the list may still run.
            if abs(offset - lastOffset) < 0.01, abs(now - measured.y) < 0.01, sinceTop > Self.topFrames,
               let drawn = slide(id) { shift = max(shift, abs(drawn)) }
            if shift > maxShift {
                let how: String
                switch motion {
                case .still: how = "still"
                case .dragging(let delta): how = "drag\(Int(delta * 10))"
                case .moving, .coasting: how = "moving"
                }
                let drawn = slide(id).map { "\(Int($0 * 10))" } ?? "nil"
                // Tenths of a point: on screen vs the finger, the offset's change, drawn vs laid out.
                worst = "n\(samples)|\(how)|\(id)|os\(Int(onScreen * 10))|do\(Int((offset - lastOffset) * 10))|sl\(drawn)|\(detail(id))"
            }
            maxShift = max(maxShift, shift)
            lastShift = shift
            if shift > Self.shiftBar {
                shiftedFrames += 1
                let said = detail(id)
                let how: String
                switch motion {
                case .still: how = "still"
                case .dragging: how = "drag"
                case .moving, .coasting: how = "moving"
                }
                // Tenths of a point: the offset's change and the layout's move of the row, which say
                // whether the list scrolled under a finger that was not moving or a row above resized.
                lastShiftDetail = "\(how)|\(id)|do\(Int((offset - lastOffset) * 10))|re\(Int((now - measured.y) * 10))|\(said)"
                if shiftLog.count < 64 { shiftLog.append("n\(samples):\(Int(shift * 10)):\(said)") }
            }
            if let index = place[id], aboveKey(index) != lastAbove { aboveChanges += 1 }
        }
        if case .coasting(let frames, let decay) = motion {
            coasted(frames: frames, decay: decay, offset: offset, place: place, laid: laid, detail: detail)
        } else {
            coastUnit = nil
        }
        if let reader, let index = place[reader] {
            let low = max(0, index - Self.around)
            window = Array(order[low..<min(order.count, index + Self.around + 1)])
            readerAt = index - low
            lastY = [:]
            for id in window[readerAt...] { lastY[id] = laid(id) }
            lastAbove = aboveKey(index)
        } else {
            window = []
        }
        sinceTop = reader == nil ? 0 : (sinceTop == .max ? .max : sinceTop + 1)
        lastOffset = offset
    }

    /// A coasting frame. The finger is off the list, so the offset moves by UIKit's coast, which no
    /// one tells the app: it is taken from the frame before (a coast only slows, by `decay` a
    /// frame). When the layout moved the row being read in this frame (a row came, went or was
    /// sized above it), the offset must have moved by the coast and by that much more; what is left
    /// over is the row jumping on screen under a moving list. Frames the layout left alone only
    /// teach the coast's speed: a missed frame is longer travel, never a shift.
    private mutating func coasted(frames: Int, decay: CGFloat, offset: CGFloat, place: [String: Int],
                                  laid: (String) -> CGFloat?, detail: (String) -> String) {
        let moved = offset - lastOffset
        let span = Self.coastSpan(frames, decay: decay)
        guard let measured = keptRow(place), let now = laid(measured.id) else {
            coastUnit = nil
            return
        }
        let relaid = now - measured.y
        guard abs(relaid) > Self.shiftBar else {
            // The coast alone: its next single frame is this one's last, slowed once more.
            coastUnit = moved / span * pow(decay, CGFloat(max(1, frames)))
            return
        }
        guard let unit = coastUnit else { return }
        let coast = unit * span
        coastUnit = unit * pow(decay, CGFloat(max(1, frames)))
        coastSamples += 1
        samples += 1
        let shift = abs(relaid - (moved - coast))
        guard shift > max(Self.coastBar, Self.coastSlack * abs(coast)) else { return }
        maxShift = max(maxShift, shift)
        lastShift = shift
        shiftedFrames += 1
        // Tenths of a point: the layout's move of the row, the offset's, and the coast's share.
        lastShiftDetail = "coast|\(measured.id)|re\(Int(relaid * 10))|do\(Int(moved * 10))|co\(Int(coast * 10))|\(detail(measured.id))"
        if shiftLog.count < 64 { shiftLog.append("n\(samples):\(Int(shift * 10)):coast") }
    }

    /// The list left the screen (another tab, a pushed page): the first frame back measures nothing
    /// against where the rows were before, and the finger's quiet frames count again.
    mutating func away() {
        window = []
        lastY = [:]
        quiet = 0
        lastShift = 0
        coastUnit = nil
    }

    /// The row measured this frame and where it was laid out last frame: the first of the last
    /// reader and the rows after it that is still listed and kept its order among its neighbours.
    private func keptRow(_ place: [String: Int]) -> (id: String, y: CGFloat)? {
        guard !window.isEmpty else { return nil }
        let run = Self.keptOrder(window.map { place[$0] })
        for at in readerAt..<window.count where run.contains(at) {
            guard let y = lastY[window[at]] else { continue }
            return (window[at], y)
        }
        return nil
    }

    /// The places (in `indices`) of the longest run still in increasing order: the rows that kept
    /// their order. Nil indices (rows gone) are in no run. Ties keep the earlier rows.
    static func keptOrder(_ indices: [Int?]) -> Set<Int> {
        var best: [Int] = Array(repeating: 0, count: indices.count)
        var previous: [Int?] = Array(repeating: nil, count: indices.count)
        var end: Int?
        for at in indices.indices {
            guard let value = indices[at] else { continue }
            best[at] = 1
            for before in 0..<at {
                guard let earlier = indices[before], earlier < value, best[before] + 1 > best[at] else { continue }
                best[at] = best[before] + 1
                previous[at] = before
            }
            if end.map({ best[at] > best[$0] }) ?? true { end = at }
        }
        var run: Set<Int> = []
        var at = end
        while let current = at {
            run.insert(current)
            at = previous[current]
        }
        return run
    }

    /// A key of the rows above a row (their ids, in order): it changes exactly when they do.
    private static func key(_ above: ArraySlice<String>) -> Int {
        var hasher = Hasher()
        for id in above { hasher.combine(id) }
        return hasher.finalize()
    }

    /// The accessibility value a UI test reads.
    var summary: String {
        "samples=\(samples) dragged=\(draggedSamples) shifted=\(shiftedFrames) maxShift=\((maxShift * 10).rounded() / 10) above=\(aboveChanges)"
    }

    /// The counts, then the worst frame and the first frames over the bar (the UI test's label).
    var report: String {
        summary + (worst.isEmpty ? "" : " worst=\(worst) shifts=\(shiftLog.prefix(8).joined(separator: ","))")
    }
}
#endif

#if os(iOS) && DEBUG
import CmuxMobileDesign
import UIKit

/// The list's pace and frame times while it moves (the Workspaces stress suite at Aziz's pace,
/// `WorkspacesStressUITests.testAzizPace*`): how fast and how often the finger flung it, and how
/// often the main thread missed a frame then. Plain values, fed once a display frame.
///
/// - `flings`: pans that began; `flingsPerS` over the time from the first to the last.
/// - `speedP50`/`speedMax`: the list's speed (pt/s) over the frames it moved more than 5 pt/s
///   (his 2026-12-03 recording: median 2,100, peaks 4,000-7,500).
/// - `hitchMsPerS`: frame intervals over 1.5 frames while a finger drags or the list coasts, the
///   time past one frame, per second of motion (target 10, the volatility bench's).
/// - `frozen1`, `frozen2`, `frozenMax`: while the list coasts (decelerating this frame and the last),
///   runs of frames it did not move because the main thread missed them: one frame, two or more, the
///   longest. His recording froze 1-7 frames 32 times in 150 frames of motion.
/// - `applyMs`: the list's apply passes while it moved (sum, max), from `ListApplyProbe`.
/// - `liftP50`/`liftMax`: the finger's speed (pt/s) as it lifted, each fling's (the pan's velocity).
/// - `stalls`: main run-loop turns over 25 ms, the first 16, each with what it spent its time on
///   (`ListApplyProbe.phase`: `in` the inbox, `mo` the list model, `ap` the list's apply, `ce` cells
///   filled, inside an apply or a layout; `cm` the before-waiting stage, SwiftUI's updates, layout and
///   the render commit, and a part marked `*` ran inside it; `pr` this probe; `ot` the rest), and
///   where it fell (`d` a finger down, `c` coasting, `r` at rest). `stallN`/`stallMs`: all of them.
struct ListFramePace: Equatable {
    private(set) var flings = 0
    private(set) var movingSeconds: Double = 0
    private(set) var hitchMs: Double = 0
    private(set) var frozen1 = 0
    private(set) var frozen2 = 0
    private(set) var frozenMax = 0
    private(set) var worstFrameMs: Double = 0
    private(set) var applyMs: Double = 0
    private(set) var applyMaxMs: Double = 0
    private(set) var applies = 0
    private var firstFling: Double?
    private var lastFling: Double?
    private var speeds: [Double] = []
    private var lifts: [Double] = []
    /// The longest stalls (ms, and the line each prints as), at most 16.
    private var stalls: [(ms: Double, line: String)] = []
    private(set) var stallCount = 0
    private(set) var stallMs: Double = 0
    /// Each part's ms over every stall.
    private var stallParts: [String: Double] = [:]
    private var probeMs: Double = 0
    private var probeFrames = 0
    /// The longest frames while moving (ms, and seconds after the first fling), the first 12.
    private(set) var hitches: [String] = []

    /// One frame: `at` (the frame's timestamp), `interval` since the last frame, the frame's
    /// length, whether the list moves (`moving`: dragged or coasting), coasts now and coasted last
    /// frame, a pan that began this frame, and how far the list moved since the last frame.
    /// A pan began (the list's own pan gesture, its action).
    mutating func fling(at: Double) {
        flings += 1
        if firstFling == nil {
            firstFling = at
            // The stalls counted from the first fling on (the launch's and the first reads' go).
            stalls = []
            stallCount = 0
            stallMs = 0
            stallParts = [:]
        }
        lastFling = at
    }

    /// A pan ended with the finger moving at `speed` (pt/s).
    mutating func lift(speed: Double) {
        if lifts.count < 2_000 { lifts.append(abs(speed)) }
    }

    /// A main run-loop turn of `ms` (over 25), with its `parts` (name, ms) and `state` (d, c or r).
    mutating func stall(ms: Double, at: Double, parts: [(String, Double)], state: String) {
        stallCount += 1
        stallMs += ms
        for (name, partMs) in parts { stallParts[name, default: 0] += partMs }
        if stalls.count == 16, let least = stalls.indices.min(by: { stalls[$0].ms < stalls[$1].ms }) {
            guard stalls[least].ms < ms else { return }
            stalls.remove(at: least)
        }
        let since = firstFling.map { at - $0 } ?? 0
        let detail = parts.filter { $0.1 >= 0.5 }.map { String(format: "%@%.0f", $0.0, $0.1) }.joined(separator: "/")
        stalls.append((ms, String(format: "%.0f@%.2f%@[%@]", ms, since, state, detail)))
    }

    static func == (a: Self, b: Self) -> Bool { a.summary == b.summary }

    /// This probe's own main-thread time for one frame.
    mutating func probe(ms: Double) {
        probeMs += ms
        probeFrames += 1
    }

    mutating func frame(at: Double, interval: Double?, frame: Double, moving: Bool, coasting: Bool, coasted: Bool,
                        moved: Double) {
        guard let interval, interval > 0, frame > 0, moving else { return }
        movingSeconds += interval
        let speed = abs(moved) / interval
        if speed > 5, speeds.count < 20_000 { speeds.append(speed) }
        if interval > 1.5 * frame {
            hitchMs += (interval - frame) * 1000
            if hitches.count < 12 {
                let since = firstFling.map { at - $0 } ?? 0
                hitches.append(String(format: "%.0f@%.2f%@", interval * 1000, since, coasting ? "c" : "d"))
            }
        }
        worstFrameMs = max(worstFrameMs, interval * 1000)
        if coasting, coasted {
            let missed = Int((interval / frame).rounded()) - 1
            if missed == 1 { frozen1 += 1 }
            if missed >= 2 { frozen2 += 1 }
            frozenMax = max(frozenMax, missed)
        }
    }

    /// An apply pass of the list (main-thread ms), counted while it moves.
    mutating func apply(_ ms: Double, moving: Bool) {
        guard moving else { return }
        applies += 1
        applyMs += ms
        applyMaxMs = max(applyMaxMs, ms)
    }

    var summary: String {
        let sorted = speeds.sorted()
        let p50 = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
        let peak = sorted.last ?? 0
        let span = (lastFling ?? 0) - (firstFling ?? 0)
        let rate = flings > 1 && span > 0 ? Double(flings - 1) / span : 0
        let perS = movingSeconds > 0 ? hitchMs / movingSeconds : 0
        let lifted = lifts.sorted()
        let liftP50 = lifted.isEmpty ? 0 : lifted[lifted.count / 2]
        let probe = probeFrames > 0 ? probeMs / Double(probeFrames) : 0
        return String(format: "flings=%d flingsPerS=%.2f speedP50=%.0f speedMax=%.0f liftP50=%.0f liftMax=%.0f movingS=%.2f hitchMsPerS=%.1f frozen1=%d frozen2=%d frozenMax=%d worstFrameMs=%.0f applies=%d applyMs=%.0f applyMaxMs=%.1f stallN=%d stallMs=%.0f probeMs=%.2f",
                      flings, rate, p50, peak, liftP50, lifted.last ?? 0, movingSeconds, perS, frozen1, frozen2, frozenMax, worstFrameMs,
                      applies, applyMs, applyMaxMs, stallCount, stallMs, probe)
            + (hitches.isEmpty ? "" : " hitches=" + hitches.joined(separator: ","))
            + (stallParts.isEmpty ? "" : " stallParts=" + stallParts.sorted { $0.value > $1.value }
                .map { String(format: "%@%.0f", $0.key, $0.value) }.joined(separator: "/"))
            + (stalls.isEmpty ? "" : " stalls=" + stalls.sorted { $0.ms > $1.ms }.map { $0.line }.joined(separator: ","))
    }
}

/// `CMUX_MOBILE_LIST_READER_WATCH=1` (the list rig, `LIST_PASSES=0`): feeds `ListReaderWatch` from
/// the list on screen every display frame, and shows its counts as an invisible element
/// ("list.reader.watch", the counts as its label, set in the frame they change) for a UI test. The rows are a
/// diffable list's (`String` item ids): their order, their laid-out frames, and their cells'
/// presentation layers against the list's for a slide drawn while the offset is still.
@MainActor
final class ListReaderWatchProbe: NSObject {
    private let find: () -> UIScrollView?
    /// The list's `ListApplyProbe` name: its rows' order is read again only when the list says it
    /// may have changed (`orderSerial`), not every frame (nil: every frame, as the UI tests' rig).
    private let name: String?
    private weak var list: UICollectionView?
    private var label: UILabel?
    private var link: CADisplayLink?
    private(set) var watch = ListReaderWatch()
    /// False: no accessibility element (the performance monitor reads the values itself).
    var showsLabel = true
    /// The stress bench scrolls the list from code: a frame whose offset moved is the bench's move,
    /// not the reader's, and is not measured (UIKit's flags say nothing of a scroll from code).
    var codeScrolls = false
    private var lastCodeOffset: CGFloat?
    /// A main run-loop turn over 25 ms: its ms, where it fell (`d`, `c`, `r`; `-` with no list on
    /// screen) and its parts (`ListFramePace`'s names).
    var onStall: ((Double, String, String) -> Void)?
    /// A counted frame that moved the row being read: by how much, and the frame's detail.
    var onShift: ((CGFloat, String) -> Void)?
    private var orderSerial: Int?
    private var rowOrder: [String] = []
    private var rowPlaces: [String: Int] = [:]
    private var lastTranslation: CGFloat = 0
    /// The touch is on the list's scroll indicator (told from the gesture, `step`), and the frames
    /// in a row that said so.
    private var fingerOnIndicator = false
    private var indicatorFrames = 0
    /// How near the list's side edge a finger on its scroll indicator is (points).
    static let indicatorEdge: CGFloat = 28
    private var lastPanState: UIGestureRecognizer.State = .possible
    private var lastInBounds = false
    private var lastInset: UIEdgeInsets?
    private(set) var pace = ListFramePace()
    private var lastStamp: CFTimeInterval?
    private var lastPaceOffset: CGFloat?
    private var lastDecelerating = false
    private var lastMoving = false
    /// The main run loop's turn: when it woke, when its before-waiting observers began (layout and
    /// the render commit run there), and the list's phases in it (`ListApplyProbe.phase`).
    private var turnStart: CFTimeInterval?
    private var commitStart: CFTimeInterval?
    private var turnParts: [String: Double] = [:]
    private var observers: [CFRunLoopObserver] = []
    private weak var panned: UIPanGestureRecognizer?

    init(name: String? = nil, find: @escaping () -> UIScrollView?) {
        self.find = find
        self.name = name
        super.init()
    }

    /// Starts the counts again (a bench run's own numbers).
    func reset() {
        watch = ListReaderWatch()
        pace = ListFramePace()
    }

    func start() {
        let link = CADisplayLink(target: self, selector: #selector(step))
        link.add(to: .main, forMode: .common)
        self.link = link
        // Each apply pass's main-thread time, counted while the list moves (the frame pace).
        ListApplyProbe.shared.onApplyTime = { [weak self] list, ms in
            guard let self, list == "workspaces", let scroll = self.list else { return }
            self.pace.apply(ms, moving: scroll.isDragging || scroll.isDecelerating)
            self.addPart("ap", ms)
        }
        ListApplyProbe.shared.onPhase = { [weak self] name, ms in
            guard let self else { return }
            // Inside an apply (`ap`): `pl` its plan, `sn` the snapshot, `tr` the rows that travelled,
            // and the live apply's `lp` layout before, `lc` copies, `la` the snapshot applied, `lr` the
            // restore, `ll` the layout after, `ls` cells settled.
            let short = switch name {
            case "ws.inbox": "in"
            case "ws.model": "mo"
            case "ws.cell": "ce"
            case "ws.plan": "pl"
            case "ws.snap": "sn"
            case "ws.travel": "tr"
            case "ws.ls.prelayout": "lp"
            case "ws.ls.copies": "lc"
            case "ws.ls.apply": "la"
            case "ws.ls.restore": "lr"
            case "ws.ls.layout": "ll"
            case "ws.ls.settle": "ls"
            default: name
            }
            self.addPart(short, ms)
        }
        // Each main run-loop turn: woken (first of all), its before-waiting observers begin (first),
        // and end (last of all, after the render commit).
        let main = CFRunLoopGetMain()
        let woke = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue, true, CFIndex.min) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.turnBegan() }
        }
        let committing = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, CFIndex.min) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.commitStart = CACurrentMediaTime() }
        }
        let waiting = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, CFIndex.max) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.turnEnded() }
        }
        for observer in [woke, committing, waiting].compactMap({ $0 }) {
            CFRunLoopAddObserver(main, observer, .commonModes)
            observers.append(observer)
        }
    }

    func stop() {
        link?.invalidate()
        link = nil
        label?.removeFromSuperview()
        ListApplyProbe.shared.onApplyTime = nil
        ListApplyProbe.shared.onPhase = nil
        for observer in observers { CFRunLoopObserverInvalidate(observer) }
        observers = []
        panned?.removeTarget(self, action: #selector(pan(_:)))
    }

    /// A part of this turn; `*` when it ran in the before-waiting stage (inside `cm`).
    private func addPart(_ name: String, _ ms: Double) {
        turnParts[commitStart == nil ? name : name + "*", default: 0] += ms
    }

    private func turnBegan() {
        turnStart = CACurrentMediaTime()
        commitStart = nil
        turnParts = [:]
    }

    /// A turn over 25 ms is a stall: what it spent its time on, and where it fell.
    private func turnEnded() {
        let now = CACurrentMediaTime()
        defer { turnBegan() }
        guard let started = turnStart else { return }
        let ms = (now - started) * 1000
        guard ms > 25 else { return }
        var parts = turnParts
        if let commitStart { parts["cm"] = (now - commitStart) * 1000 }
        // The parts that ran before the before-waiting stage and inside no other part (cells are
        // filled inside an apply or a layout): the rest of the turn is `ot`.
        let named = ["in", "mo", "ap", "pr"].reduce(0) { $0 + (parts[$1] ?? 0) } + (parts["cm"] ?? 0)
        parts["ot"] = max(0, ms - named)
        let nested = ["pl", "sn", "tr", "lp", "lc", "la", "lr", "ll", "ls"]
        let order = ["in", "mo", "ap"] + nested + ["ce", "pr", "cm", "in*", "mo*", "ap*"] + nested.map { $0 + "*" } + ["ce*", "ot"]
        let shown = list.flatMap { $0.window == nil ? nil : $0 }
        let state = shown.map { $0.isDragging && $0.isTracking ? "d" : $0.isDecelerating || $0.isDragging ? "c" : "r" } ?? "-"
        let ordered = order.compactMap { name in parts[name].map { (name, $0) } }
        if shown != nil { pace.stall(ms: ms, at: now, parts: ordered, state: state) }
        if let onStall {
            onStall(ms, state, ordered.filter { $0.1 >= 0.5 }.map { String(format: "%@%.0f", $0.0, $0.1) }.joined(separator: "/"))
        }
    }

    /// The list's pan: each one that begins is a fling, and the finger's speed as it lifts.
    @objc private func pan(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began: pace.fling(at: CACurrentMediaTime())
        case .ended: pace.lift(speed: gesture.velocity(in: gesture.view).y)
        default: break
        }
    }

    @objc private func step() {
        // The list on screen: found when there is none, and again when the one held left the window
        // for another (a screen rebuilt its list).
        if list?.window == nil, let found = find() as? UICollectionView, found !== list, let window = found.window {
            panned?.removeTarget(self, action: #selector(pan(_:)))
            label?.removeFromSuperview()
            label = nil
            list = found
            orderSerial = nil
            if showsLabel {
                let label = UILabel(frame: CGRect(x: 0, y: 0, width: 2, height: 2))
                label.isAccessibilityElement = true
                label.accessibilityIdentifier = "list.reader.watch"
                label.accessibilityLabel = ListReaderWatch().summary
                label.textColor = .clear
                label.isUserInteractionEnabled = false
                window.addSubview(label)
                self.label = label
            }
            found.panGestureRecognizer.addTarget(self, action: #selector(pan(_:)))
            panned = found.panGestureRecognizer
        }
        let stepStarted = CACurrentMediaTime()
        defer {
            let ms = (CACurrentMediaTime() - stepStarted) * 1000
            pace.probe(ms: ms)
            addPart("pr", ms)
        }
        guard let list, list.window != nil,
              let source = list.dataSource as? UICollectionViewDiffableDataSource<String, String> else {
            // Off screen (another tab, a pushed page): the next frame on screen starts a new interval.
            lastStamp = nil
            watch.away()
            return
        }
        let pan = list.panGestureRecognizer
        let state = pan.state
        // The pace: flings, the list's speed, and frames missed while it moves.
        let stamp = link?.timestamp ?? CACurrentMediaTime()
        let moving = list.isDragging || list.isDecelerating
        let interval = lastStamp.map { stamp - $0 }
        let wasDecelerating = lastDecelerating
        pace.frame(at: stamp, interval: interval, frame: link?.duration ?? 1.0 / 60,
                   moving: moving || lastMoving, coasting: list.isDecelerating, coasted: lastDecelerating,
                   moved: lastPaceOffset.map { list.contentOffset.y - $0 } ?? 0)
        lastStamp = stamp
        lastPaceOffset = list.contentOffset.y
        lastDecelerating = list.isDecelerating
        lastMoving = moving
        // In the window: a scroll view's own coordinates move with the finger.
        let translation = pan.translation(in: nil).y
        let offset = list.contentOffset.y
        let inset = list.adjustedContentInset
        let insetChanged = lastInset.map { $0 != inset } ?? false
        let top = -inset.top
        let bottom = max(top, list.contentSize.height - list.bounds.height + inset.bottom)
        let inBounds = offset >= top - 0.5 && offset <= bottom + 0.5
        let codeMoved = codeScrolls && lastCodeOffset.map { abs($0 - offset) > 0.01 } ?? false
        let went = lastCodeOffset.map { offset - $0 } ?? 0
        lastCodeOffset = offset
        // A finger on the list's scroll indicator moves the list far more than it moves itself:
        // nothing to measure a row against. It is told from the gesture: at the list's side edge,
        // and the list goes the way the finger does and further (a finger on the list moves it
        // the other way, and as far). Two such frames in a row, and the touch is the indicator's
        // until it lifts (one frame alone can be an apply's own offset change under a finger).
        let step = translation - lastTranslation
        var onIndicatorNow = false
        if state == .changed, lastPanState == .changed {
            let x = pan.location(in: list).x
            let atEdge = min(x - list.bounds.minX, list.bounds.maxX - x) < Self.indicatorEdge
            if abs(step) > 0.5 {
                onIndicatorNow = atEdge && went * step > 0 && abs(went) > abs(step) * 2
                indicatorFrames = onIndicatorNow ? indicatorFrames + 1 : 0
                if indicatorFrames >= 2 { fingerOnIndicator = true }
            }
        } else if state != .began, state != .changed {
            fingerOnIndicator = false
            indicatorFrames = 0
        }
        let indicatorHeld = fingerOnIndicator || onIndicatorNow || (name.flatMap { ListApplyProbe.shared.indicatorHeld[$0]?() } ?? false)
        let motion: ListReaderWatch.Motion
        if !codeMoved, !insetChanged, !indicatorHeld, list.isDecelerating, wasDecelerating, inBounds, lastInBounds,
           state != .began, state != .changed, let interval {
            // A coast inside the list's bounds, the finger off it: measured against the coast itself.
            let frame = link?.duration ?? 1.0 / 60
            motion = .coasting(frames: max(1, Int((interval / frame).rounded())),
                               decay: CGFloat(pow(Double(list.decelerationRate.rawValue), frame * 1000)))
        } else if codeMoved || insetChanged || indicatorHeld || list.isDecelerating || !inBounds || !lastInBounds {
            // UIKit's own moves: a coast's first frame, a bounce or rubber band, the bars or the search
            // drawer, the scroll indicator under a finger.
            motion = .moving
        } else if state == .changed, lastPanState == .changed {
            motion = .dragging(translation - lastTranslation)
        } else if state == .began || state == .changed || lastPanState == .began || lastPanState == .changed {
            // The finger lands or lifts.
            motion = .moving
        } else {
            motion = .still
        }
        lastTranslation = translation
        lastPanState = state
        lastInBounds = inBounds
        lastInset = inset
        let order: [String]
        var places: [String: Int]?
        var token: Int?
        if let name {
            let serial = ListApplyProbe.shared.orderSerial[name] ?? 0
            if serial != orderSerial {
                orderSerial = serial
                rowOrder = source.snapshot().itemIdentifiers
                rowPlaces = [:]
                rowPlaces.reserveCapacity(rowOrder.count)
                for (index, id) in rowOrder.enumerated() { rowPlaces[id] = index }
            }
            (order, places, token) = (rowOrder, rowPlaces, serial)
        } else {
            order = source.snapshot().itemIdentifiers
        }
        watch.frame(motion, offset: offset, order: order, reader: reader(list, source), places: places, orderToken: token, laid: { id in
            guard let path = source.indexPath(for: id) else { return nil }
            return list.layoutAttributesForItem(at: path)?.frame.minY
        }, slide: { id in
            // On screen: the cell as drawn against the list's bounds as drawn, less the same as laid
            // out. A live apply leaves a row that kept its place on screen with no animation at all
            // (the list's bounds never animate), so any difference here is a row drawn off its place.
            guard let path = source.indexPath(for: id), let cell = list.cellForItem(at: path),
                  let drawn = cell.layer.presentation(), let bounds = list.layer.presentation() else { return nil }
            return (drawn.frame.minY - bounds.bounds.minY) - (cell.layer.frame.minY - list.layer.bounds.minY)
        }, detail: { id in
            // The row's cell and the list each drawn off their model (tenths of a point), their
            // running animations, and the finger's flags.
            guard let path = source.indexPath(for: id), let cell = list.cellForItem(at: path) else { return "nocell" }
            let cellOff = cell.layer.presentation().map { $0.frame.minY - cell.layer.frame.minY } ?? 0
            let listOff = list.layer.presentation().map { $0.bounds.minY - list.layer.bounds.minY } ?? 0
            let listKeys = (list.layer.animationKeys() ?? []).joined(separator: "+")
            let cellKeys = (cell.layer.animationKeys() ?? []).joined(separator: "+")
            return "trk\(list.isTracking ? 1 : 0)drg\(list.isDragging ? 1 : 0)|cp\(Int(cellOff * 10))|bp\(Int(listOff * 10))|lk[\(listKeys)]|ck[\(cellKeys)]"
        })
        if watch.lastShift > ListReaderWatch.shiftBar, let onShift { onShift(watch.lastShift, watch.lastShiftDetail) }
        // Every frame it changes: a test reads the counts of the frame it asks in.
        guard let label else { return }
        let summary = watch.report + " " + pace.summary
        if label.accessibilityLabel != summary {
            label.accessibilityLabel = summary
            label.superview?.bringSubviewToFront(label)
        }
    }

    /// The first row at least half below the bars (`WorkspacesListController.readingAnchor`'s
    /// rule); nil at the top of the list.
    private func reader(_ list: UICollectionView, _ source: UICollectionViewDiffableDataSource<String, String>) -> String? {
        let top = list.contentOffset.y + list.adjustedContentInset.top
        guard top > 0.5 else { return nil }
        for path in list.indexPathsForVisibleItems.sorted() {
            guard let frame = list.layoutAttributesForItem(at: path)?.frame, frame.midY > top else { continue }
            return source.itemIdentifier(for: path)
        }
        return nil
    }
}
#endif
