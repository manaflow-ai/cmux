// DEBUG and Demo builds only (compiled out of Release): what moved the chat transcript under the reader.
#if DEBUG && os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import QuartzCore
import UIKit

/// The chat transcript's truth recorder: each frame the display takes, where the rows the reader
/// sees are on screen, and every move of them that neither the reader's finger nor the list's own
/// glide explains.
///
/// The scroll bench (`ChatScrollBench`) asks the same question, but it moves the offset itself, on a
/// fixture, and reads 0 where a phone shifts. This reads the real list under real touches:
///
/// - A frame is the rows and the offset as the list's last layout pass before a display refresh
///   left them: read at the end of each pass (`ChatTranscriptCollectionView.laidOut`), where the
///   cells are where the offset and the layout have them, and kept at the next tick of the display
///   link. Read between passes (a run loop observer did, first), the offset was the new one and the
///   cells the old ones: a page landing read as a 4,146 pt shift that no frame showed. A pass that
///   another follows before the display's tick is not a frame (`chat.shift.subFramePt` counts what
///   such a pass moved and the next took back: it shows if the refresh falls between the two).
/// - The reader's row is the first row that started under the header in the frame before. Its move
///   on screen from one frame to the next is `m`.
/// - What explains a move: at rest, nothing; under a finger, the finger's own move since the frame
///   before (less past either end, where the rubber band resists); in a glide, what the glide did the
///   frame before, a little less each frame, or a stop; past an end, the bounce.
/// - What is left over is a shift: counted (`chat.shift.frames`, `chat.shift.pt`) and, with the
///   frames that follow it, sent as one `chat.shift` event with its size and what the list did in
///   those frames (`cause`: the reload, the row that changed height, the inset that moved).
/// - Rows on screen that moved by another amount than the reader's row were pushed apart by one
///   that changed height (`in=`, `rs=`; `chat.shift.inFrames`, `chat.shift.inPt`): the same event,
///   a following chat's too (the rows above a row that grows there leave by as much), or
///   `chat.shift.streamPt` alone for the running answer's growth.
/// - A move the transcript controller makes on purpose (the follow's rise, a disclosure's spring, the
///   keyboard) counts only as a snap of more than ``snap`` in one frame; a jump the reader asked
///   for never does. A move drawn as an animation is `chat.shift.anim`, with its largest drawn step.
///
/// It runs only while something listens (`isWanted`): the performance dashboard's sampler, the
/// performance monitor, or the scroll bench. Otherwise no observer, no display link, and every
/// hook below returns at once. On, each layout pass of the list reads the frames of the cells on
/// screen; the display link is asked for only while rows move.
///
/// The events go the way every `ChatPerfSignal.event` goes: the dashboard's sampler
/// (`PerfDashboardSampler`) posts them to the Mac's collector with the second they happened in.
@MainActor
final class ChatShiftRecorder {
    /// What the recorder reads of the transcript it watches (`ChatTranscriptController`).
    struct Port {
        weak var scrollView: ChatTranscriptCollectionView?
        weak var list: ChatTranscriptList?
        weak var surface: AgentChatSurface?
        /// The header's bottom and the composer stack's top, in the scroll view's frame.
        var headerBottom: () -> CGFloat
        var stackTop: () -> CGFloat
        /// The controller is moving the transcript on purpose this frame (`jump`, `top`, `chase`,
        /// `fold`); nil: it is not.
        var moving: () -> String?
    }

    /// A move of this much in one frame is a snap, whoever made it.
    static let snap: CGFloat = 40
    /// A move under this is the pixel grid, not a shift.
    static let least: CGFloat = 1
    /// Events a second at most; the rest are counted (`chat.shift.dropped`).
    static let eventsPerSecond = 6
    /// A run of shift frames is sent once it is this long, without waiting for its end.
    static let runFrames = 8
    /// An event's detail, as long as the dashboard keeps (`PerfDashboardCore`, the Mac's collector).
    static let detailLength = 200

    /// `CMUX_MOBILE_CHAT_SHIFTS=0` or `1` says it for one launch; otherwise on while the dashboard's
    /// sampler, the performance monitor or the scroll bench runs.
    static var isWanted: Bool {
        let environment = ProcessInfo.processInfo.environment
        if let asked = environment["CMUX_MOBILE_CHAT_SHIFTS"] { return asked != "0" }
        if ChatScrollBench.isRequested { return true }
        if let host = environment["CMUX_MOBILE_PERF_DASHBOARD"], !host.isEmpty { return true }
        return DevSwitch.perfDashboard.current() == "on" || PerfTools.enabled()
    }

    private static weak var current: ChatShiftRecorder?

    /// Starts one for `port`'s transcript when something listens.
    static func startIfWanted(_ port: Port) -> ChatShiftRecorder? {
        guard isWanted else { return nil }
        let recorder = ChatShiftRecorder(port: port)
        recorder.start()
        return recorder
    }

    /// Something the list or its controller did that can move rows: kept for a moment and sent with
    /// a shift that follows. `readerAsked`: a jump, a seek, a find, which is not a shift.
    static func cause(_ text: @autoclosure () -> String, readerAsked: Bool = false) {
        guard let current else { return }
        current.note(text(), readerAsked: readerAsked)
    }

    /// What was noted in the last half second, newest first (the scroll bench's report of a move it saw).
    static func recentCauses() -> String {
        guard let current else { return "" }
        let now = CACurrentMediaTime()
        return current.causes.reversed().filter { now - $0.time < 0.5 }.map(\.text).joined(separator: ",")
    }

    /// A finger began to drag the page (`scrollViewWillBeginDragging`): its travel is counted from there,
    /// not from where the drag before it ended.
    static func dragBegan() {
        guard let current else { return }
        current.pan += 1
        current.panSteps = 0
    }

    /// `CMUX_MOBILE_CHAT_DRAG_PLANT=<pt>`: the fifth step of each drag moves the page by this much more
    /// than the finger did (the recorder's own check: it must report a shift of that size).
    static let dragPlant: CGFloat? = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_DRAG_PLANT"]
        .flatMap(Double.init).map { CGFloat($0) }

    /// A step of the page under a finger (`scrollViewDidScroll`).
    static func dragStep(_ scroll: UIScrollView) {
        guard let plant = dragPlant, let current, scroll.isTracking else { return }
        current.panSteps += 1
        guard current.panSteps == 5 else { return }
        cause(String(format: "plant %.0f", Double(plant)))
        UIView.performWithoutAnimation { scroll.contentOffset.y += plant }
    }

    /// `CMUX_MOBILE_CHAT_DRAG_LOG=1`: every frame compared while the rows move, one line each, in
    /// `Documents/chat-drag-frames.log` (what the recorder read and what it made of it).
    private static let frameLog: FileHandle? = {
        guard ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_DRAG_LOG"] == "1",
              let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
        let url = documents.appendingPathComponent("chat-drag-frames.log")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try? FileHandle(forWritingTo: url)
        let defaults = UserDefaults.standard
        let stored = defaults.dictionaryRepresentation().filter { $0.key.hasPrefix("devswitch.") }
            .map { "\($0.key.dropFirst(10))=\($0.value)" }.sorted().joined(separator: ",")
        let applied = (defaults.stringArray(forKey: "cmuxMobile.zeroTrial.applied") ?? []).count
        let head = "HEAD fixes=\(ZeroTrial.fixesOn()) applied=\(applied) plant=\(dragPlant.map { "\($0)" } ?? "-") stored=[\(stored)]\n"
        handle?.write(Data(head.utf8))
        return handle
    }()

    private static func logFrame(_ text: @autoclosure () -> String) {
        guard let frameLog else { return }
        frameLog.write(Data((text() + "\n").utf8))
    }

    /// The scroll bench is about to move the offset by `delta`, as a finger or a fling would have.
    static func driven(by delta: CGFloat) {
        guard let current else { return }
        current.drivenDelta = (current.drivenDelta ?? 0) + delta
    }

    // MARK: Frames

    private struct Row {
        var id: String
        /// In the content's coordinates.
        var top: CGFloat
        var height: CGFloat
    }

    private struct Frame {
        var time: CFTimeInterval
        var offset: CGFloat
        var rows: [Row]
        var bandTop: CGFloat
        var bandBottom: CGFloat
        var contentHeight: CGFloat
        var roomBefore: CGFloat
        var insetTop: CGFloat
        var insetBottom: CGFloat
        /// The lowest and highest offset in range.
        var lowest: CGFloat
        var highest: CGFloat
        /// The pan's travel so far, while a finger drags the page, and which drag it is (`dragBegan`).
        var finger: CGFloat?
        var pan = 0
        var dragging: Bool
        var tracking: Bool
        var decelerating: Bool
        var following: Bool
        /// The controller moves the transcript on purpose (`Port.moving`), or the reader asked for a jump.
        var mode: String?
        /// What the bench meant to move the offset by since the frame before.
        var driven: CGFloat?
        /// The offset, or these rows' places, are in an animation.
        var scrollAnimates: Bool
        var animated: Set<String>
    }

    private struct Run {
        var began: CFTimeInterval
        /// When its last frame was taken.
        var ended: CFTimeInterval = 0
        var state: String
        var row: String
        var y: CGFloat
        var frames = 0
        var pt: CGFloat = 0
        var worst: CGFloat = 0
        var within: CGFloat = 0
        var offsetDelta: CGFloat = 0
        var topDelta: CGFloat = 0
        var heightDelta: CGFloat = 0
        var roomDelta: CGFloat = 0
        var insetDelta: CGFloat = 0
        var over: CGFloat = 0
        var resized: String?
        /// Rows on screen that had no cell the frame before: `<kind><height>@<y under the header>`.
        var inserted: String?
        var cut = false
    }

    /// A move drawn as an animation (the model moved at once): followed by what is drawn.
    private struct Drawn {
        var row: String
        var began: CFTimeInterval
        var pt: CGFloat
        var state: String
        var y: CGFloat?
        var worst: CGFloat = 0
        var frames = 0
    }

    private let port: Port
    private var running = false
    private var token: FrameClock.Token?
    /// The frame the display last took, and the list as laid out since (the next one, unless a later
    /// pass of the run loop changes it before the display's next tick).
    private var shown: Frame?
    private var pending: Frame?
    private var idleTicks = 0
    /// The rows' explained speed on screen in the frame before (points a second), while they moved.
    private var velocity: CGFloat?
    private var drivenDelta: CGFloat?
    /// The drags so far, and the steps of the one under way (`dragBegan`, `dragStep`).
    private var pan = 0
    private var panSteps = 0
    /// Ticks of the display that found nothing laid out before the frame now (30: the link was let go):
    /// the page stood still that long, where no tick at all means the main thread was busy.
    private var idleBefore = 0
    /// Within one display frame: the unexplained moves of each layout pass, summed, and their sizes summed.
    private var passSum: CGFloat = 0
    private var passSize: CGFloat = 0
    /// How far apart each layout pass of the frame pushed rows on screen, summed, and how far apart
    /// the frame the display took has them (`compare`).
    private var passSpread: CGFloat = 0
    private var frameSpread: CGFloat = 0
    private var run: Run?
    private var drawn: Drawn?
    private var causes: [(time: CFTimeInterval, text: String)] = []
    private var askedUntil: CFTimeInterval = 0
    private var checked = 0.0
    private var sentSecond = 0
    private var sentCount = 0
    private let benched = ChatScrollBench.isRequested

    private init(port: Port) {
        self.port = port
    }

    private func start() {
        guard !running else { return }
        running = true
        Self.current = self
        port.scrollView?.laidOut = { [weak self] in self?.laidOut() }
    }

    func stop() {
        running = false
        port.scrollView?.laidOut = nil
        finishDrawn()
        unsubscribe()
        flush()
        postChecked()
        if Self.current === self { Self.current = nil }
    }

    private func note(_ text: String, readerAsked: Bool) {
        let now = CACurrentMediaTime()
        if readerAsked { askedUntil = now + 0.6 }
        causes.append((now, String(text.prefix(48))))
        if causes.count > 16 { causes.removeFirst(causes.count - 16) }
    }

    /// A layout pass ended: what it leaves is the next frame, unless another pass follows first.
    private func laidOut() {
        // Rows held undrawn (the opening rows, `chat.openLand`) are not seen either.
        guard let scroll = port.scrollView, let list = port.list, scroll.window != nil, scroll.bounds.height > 0,
              scroll.alpha > 0.01 else { return offScreen() }
        // The transcript on screen is the one the list's and the controller's notes are about.
        Self.current = self
        var frame = snapshot(scroll, list)
        let driven = drivenDelta
        drivenDelta = nil
        if let before = pending ?? shown { notePass(before, frame, driven: driven) }
        if let pending {
            // The same display frame: what the bench drove and what the controller did in it add up.
            if driven != nil || pending.driven != nil { frame.driven = (pending.driven ?? 0) + (driven ?? 0) }
            if frame.mode == nil { frame.mode = pending.mode }
        } else {
            frame.driven = driven
        }
        pending = frame
        if idleTicks > 0 || token == nil { idleBefore = token == nil ? 99 : idleTicks }
        idleTicks = 0
        if token == nil { token = FrameClock.shared.subscribe { [weak self] tick in self?.displayed(tick) } }
    }

    /// Off screen: the next frame seen starts fresh.
    private func offScreen() {
        shown = nil
        pending = nil
        velocity = nil
        drivenDelta = nil
        passSum = 0
        passSize = 0
        passSpread = 0
        finishDrawn()
        flush()
    }

    /// The display's tick: what was laid out since the last one is the frame it takes.
    private func displayed(_ tick: FrameClock.Tick) {
        if port.scrollView?.window == nil {
            offScreen()
            return unsubscribe()
        }
        if var frame = pending {
            pending = nil
            frame.time = tick.timestamp
            if let before = shown, let list = port.list {
                frameSpread = 0
                compare(before, frame, list: list)
                // What a later pass of the same frame took back (a move of the reader's row, or rows
                // pushed apart and put back): not drawn, unless the display's refresh fell between the two.
                let undone = (passSize - abs(passSum)) / 2 + max(0, passSpread - frameSpread) / 2
                if undone > Self.least { ChatPerfSignal.count("chat.shift.subFramePt", Double(undone)) }
            }
            passSum = 0
            passSize = 0
            passSpread = 0
            shown = frame
        } else {
            idleTicks += 1
            if idleTicks == 3 {
                // The rows stand still.
                flush()
                postChecked()
                if let scroll = port.scrollView, !scroll.isDecelerating, !scroll.isTracking { velocity = nil }
            }
        }
        if drawn != nil { drawnFrame() }
        if idleTicks > 30, drawn == nil { unsubscribe() }
    }

    private func unsubscribe() {
        if let token { FrameClock.shared.unsubscribe(token) }
        token = nil
    }

    /// One layout pass inside a display frame: how far apart it pushed rows on screen, and, where
    /// nothing but the list moved the rows (at rest, or under the bench, whose own move is known),
    /// how far the reader's row went.
    private func notePass(_ before: Frame, _ frame: Frame, driven: CGFloat?) {
        guard let reader = readerRow(before, frame) else { return }
        let move = (reader.now.top - frame.offset) - (reader.was.top - before.offset)
        var now: [String: Row] = [:]
        for row in frame.rows { now[row.id] = row }
        var spread: CGFloat = 0
        for other in reader.seen {
            guard let then = now[other.id] else { continue }
            spread = max(spread, abs((then.top - frame.offset) - (other.top - before.offset) - move))
        }
        passSpread += spread
        guard frame.mode == nil, !frame.following, benched || (!frame.tracking && !frame.decelerating) else { return }
        let low = min(0, -(driven ?? 0)) - 0.5, high = max(0, -(driven ?? 0)) + 0.5
        let left = move - min(max(move, low), high)
        passSum += left
        passSize += abs(left)
    }

    /// The reader's row in `before` (the first that started under the header and is in `frame` too, else
    /// the nearest above it), and how far it moved on screen.
    private func readerRow(_ before: Frame, _ frame: Frame) -> (was: Row, now: Row, seen: [Row], under: Int)? {
        let seen = before.rows.filter { $0.top - before.offset < before.bandBottom && $0.top + $0.height - before.offset > before.bandTop }
        let under = seen.firstIndex { $0.top - before.offset >= before.bandTop - 0.5 } ?? 0
        for was in Array(seen[under...]) + seen[..<under].reversed() {
            if let now = frame.rows.first(where: { $0.id == was.id }) { return (was, now, seen, under) }
        }
        return nil
    }

    private func snapshot(_ scroll: ChatTranscriptCollectionView, _ list: ChatTranscriptList) -> Frame {
        func moves(_ layer: CALayer) -> Bool {
            layer.animationKeys()?.contains { $0.hasPrefix("bounds") || $0.hasPrefix("position") } ?? false
        }
        var rows: [Row] = []
        var animated: Set<String> = []
        for id in list.visibleRowIDs {
            guard let cell = list.cell(for: id), !cell.isHidden else { continue }
            rows.append(Row(id: id, top: cell.frame.minY, height: cell.frame.height))
            if moves(cell.layer) { animated.insert(id) }
        }
        let pan = scroll.panGestureRecognizer
        let finger: CGFloat? = pan.state == .began || pan.state == .changed ? pan.translation(in: scroll.window).y : nil
        let lowest = -scroll.contentInset.top
        return Frame(time: CACurrentMediaTime(), offset: scroll.contentOffset.y, rows: rows,
                     bandTop: port.headerBottom() - scroll.frame.minY, bandBottom: port.stackTop() - scroll.frame.minY,
                     contentHeight: list.layout.contentHeight, roomBefore: list.layout.room.before,
                     insetTop: scroll.contentInset.top, insetBottom: scroll.contentInset.bottom,
                     lowest: lowest, highest: max(lowest, scroll.contentSize.height + scroll.contentInset.bottom - scroll.bounds.height),
                     finger: finger, pan: self.pan, dragging: scroll.isDragging, tracking: scroll.isTracking, decelerating: scroll.isDecelerating,
                     following: port.surface?.following ?? false,
                     mode: CACurrentMediaTime() < askedUntil ? "jump" : port.moving(), driven: nil,
                     scrollAnimates: moves(scroll.layer), animated: animated)
    }

    // MARK: A frame against the one before

    private func compare(_ before: Frame, _ frame: Frame, list: ChatTranscriptList) {
        checked += 1
        if checked >= 60 { postChecked() }
        let dt = CGFloat(min(max(frame.time - before.time, 1.0 / 240), 0.25))
        var now: [String: Row] = [:]
        for row in frame.rows { now[row.id] = row }
        var mode = frame.mode
        if mode == nil, abs(frame.insetBottom - before.insetBottom) > 0.5 || abs(frame.insetTop - before.insetTop) > 0.5 { mode = "inset" }
        let following = frame.following
        let driven = frame.driven
        guard let reader = readerRow(before, frame) else {
            // No row of the frame before is left: the page was cut to another place.
            velocity = nil
            let seen = before.rows.filter { $0.top - before.offset < before.bandBottom && $0.top + $0.height - before.offset > before.bandTop }
            guard let first = seen.first(where: { $0.top - before.offset >= before.bandTop - 0.5 }) ?? seen.first, !frame.rows.isEmpty,
                  mode == nil, !following, driven == nil, !frame.tracking, !frame.decelerating else { return flush() }
            flush()
            run = Run(began: before.time, ended: frame.time, state: "rest", row: String(first.id.prefix(2)),
                      y: first.top - before.offset - before.bandTop, frames: 1, offsetDelta: frame.offset - before.offset,
                      heightDelta: frame.contentHeight - before.contentHeight, roomDelta: frame.roomBefore - before.roomBefore, cut: true)
            ChatPerfSignal.count("chat.shift.frames")
            flush()
            return
        }
        let (was, row, seen) = (reader.was, reader.now, reader.seen)
        let wasY = was.top - before.offset
        let move = (row.top - frame.offset) - wasY
        let offsetDelta = frame.offset - before.offset
        let topDelta = row.top - was.top
        let over = max(0, before.lowest - before.offset, before.offset - before.highest, frame.lowest - frame.offset, frame.offset - frame.highest)

        // What the finger or the glide explains: any move from `low` to `high`, or none (`stops`).
        var staleFinger: CGFloat?
        var state = "rest"
        var low: CGFloat = 0, high: CGFloat = 0
        var stops = true
        func span(_ a: CGFloat, _ b: CGFloat, slack: CGFloat) {
            low = min(a, b) - slack
            high = max(a, b) + slack
        }
        if benched {
            // The bench moves the offset itself: what it meant to move explains a move, nothing else does.
            state = frame.tracking ? "drag" : (frame.decelerating ? "glide" : "rest")
            span(0, -(driven ?? 0), slack: 0.5)
        } else if frame.tracking {
            if let from = before.finger, let to = frame.finger {
                state = "drag"
                // Another drag than the frame before's: the page stood still between the two (a drag let go
                // at rest lays nothing out), and this one's travel is counted from where it began. Taken from
                // the last drag's end, a 400 pt swipe after another read as a shift of its whole length.
                let sameDrag = before.pan == frame.pan
                let finger = sameDrag ? to - from : to
                staleFinger = sameDrag ? nil : to - from
                // In range a row goes where the finger goes; past an end, and as the drag starts, less far.
                if sameDrag, over < 0.5, before.dragging, frame.dragging { span(finger, finger, slack: 1.5) } else { span(0, finger, slack: 1.5) }
                stops = over >= 0.5 || !before.dragging || !sameDrag
            } else {
                // A finger on the scroll indicator, or one not moving the page yet: the reader's own.
                state = "scrub"
                span(move, move, slack: 0)
            }
        } else if frame.decelerating {
            let step = velocity.map { $0 * dt }
            if over >= 0.5 {
                // Past an end the bounce slows, turns and comes back, faster the further out it is.
                state = "bounce"
                let most = abs(step ?? 0) + max(8, 0.2 * over)
                span(-most, most, slack: 0)
            } else if before.tracking {
                // The finger just let go: the glide starts at the finger's speed over its last touches,
                // which one frame's travel under it only hints at. Up to a fast flick, the finger's way.
                state = "glide"
                let most = max(abs(step ?? 0) * 1.35 + 3, 9600 * dt)
                if let step, abs(step) > 0.5 { span(0, step > 0 ? most : -most, slack: 0) } else { span(-most, most, slack: 0) }
            } else if let step {
                state = "glide"
                // A glide does a little less each frame. Rows that went in above leave it as it was.
                if abs(topDelta) > 0.5 { span(step * 0.7, step * 1.35, slack: 3) } else { span(0, step * 1.35, slack: 3) }
            } else {
                state = "glide"
                span(move, move, slack: 0)
            }
        }
        let explained = stops && abs(move) < Self.least ? 0 : min(max(move, low), high)
        var shift = move - explained
        velocity = state == "rest" || state == "scrub" ? nil : explained / dt
        if Self.frameLog != nil, frame.tracking || before.tracking || frame.decelerating || abs(move) > 0.05 {
            func text(_ value: CGFloat?) -> String { value.map { String(format: "%.1f", Double($0)) } ?? "-" }
            // What the comparison read as a shift before drags were told apart (lane W's proof of the difference).
            var old: CGFloat?
            if let stale = staleFinger { old = move - min(max(move, stale - 1.5), stale + 1.5) }
            var shownOffset: CGFloat?
            if frame.scrollAnimates { shownOffset = port.scrollView?.layer.presentation()?.bounds.minY }
            let head: String = String(format: "F t=%.1f st=%@ pan=%d/%d f=%@ pf=%@ off=%.1f dOff=%.1f", frame.time * 1000, state,
                                      before.pan, frame.pan, text(frame.finger), text(before.finger), Double(frame.offset), Double(offsetDelta))
            let rowID: String = String(row.id.prefix(14))
            let middle: String = String(format: " row=%@ y=%.1f mv=%.2f lo=%.1f hi=%.1f sh=%.2f old=%@ dTop=%.1f", rowID,
                                        Double(wasY - before.bandTop), Double(move), Double(low), Double(high), Double(shift), text(old), Double(topDelta))
            let heightDelta: CGFloat = frame.contentHeight - before.contentHeight
            let tail: String = String(format: " h=%.0f dH=%.1f room=%.0f over=%.1f mode=%@ anim=%@ fol=%d dt=%.1f why=", Double(frame.contentHeight),
                                      Double(heightDelta), Double(frame.roomBefore), Double(over), mode ?? "-", text(shownOffset),
                                      following ? 1 : 0, Double(dt * 1000))
            let gap: String = String(format: " gap=%.0f idle=%d dec=%d", (frame.time - before.time) * 1000, idleBefore, before.decelerating ? 1 : 0)
            idleBefore = 0
            Self.logFrame(head + middle + gap + tail + Self.recentCauses())
        }

        // Rows on screen that moved by another amount than the reader's row: one between them changed height.
        var within: CGFloat = 0
        var resized: (id: String, by: CGFloat, y: CGFloat)?
        for other in seen {
            guard let then = now[other.id] else { continue }
            let apart = (then.top - frame.offset) - (other.top - before.offset) - move
            if abs(apart) > abs(within) { within = apart }
            let grew = then.height - other.height
            if abs(grew) > 0.5, abs(grew) > abs(resized?.by ?? 0) { resized = (other.id, grew, other.top - before.offset - before.bandTop) }
        }
        frameSpread = abs(within)
        // What may have pushed them apart: rows on screen now that had no cell the frame before (a row that
        // went in between them; with the page still, nothing else gets a cell there).
        var inserted: String?
        if abs(within) > Self.least {
            let had = Set(before.rows.map(\.id))
            let fresh = frame.rows.filter {
                !had.contains($0.id) && $0.top - frame.offset < frame.bandBottom && $0.top + $0.height - frame.offset > frame.bandTop
            }
            if !fresh.isEmpty {
                inserted = fresh.prefix(3).map {
                    String(format: "%@%.0f@%.0f", String($0.id.prefix(2)), Double($0.height), Double($0.top - frame.offset - frame.bandTop))
                }.joined(separator: ",")
            }
        }
        // The running answer growing under a reader is the answer, not a shift.
        let store = list.store
        let streams = store.isRunning && resized.flatMap { list.row($0.id)?.turnID } == store.turns.last?.id
        if abs(within) > Self.least, streams { ChatPerfSignal.count("chat.shift.streamPt", Double(abs(within))) }

        // The controller's own motion: only a snap counts, by the newest row when it follows it.
        let lowestSeen = seen.last { now[$0.id] != nil }
        let ours = mode != nil || (state == "rest" && following)
        if ours {
            var by = move
            if following, let end = lowestSeen, let then = now[end.id] {
                by = (then.top - frame.offset) - (end.top - before.offset)
            }
            // Less what a finger or the bench moved in the same frame.
            by -= min(max(by, low), high)
            shift = mode == "jump" || mode == "top" || abs(by) <= Self.snap ? 0 : by
            state = mode ?? "follow"
            // Rows pushed apart count here too (a row that changes height above the newest one of a
            // following chat sends every row above it away), a jump's own frames aside.
            if mode == "jump" || mode == "top" { within = 0 }
        }
        if streams { within = 0 }
        guard abs(shift) > Self.least || abs(within) > Self.least else { return flush() }

        // Drawn as an animation (a spring to the new place): not a jump on screen.
        if frame.scrollAnimates || seen.contains(where: { frame.animated.contains($0.id) }) {
            ChatPerfSignal.count("chat.shift.animPt", Double(max(abs(shift), abs(within))))
            if drawn == nil, abs(shift) >= Self.snap { drawn = Drawn(row: row.id, began: before.time, pt: shift, state: state, y: wasY) }
            return flush()
        }

        if abs(shift) > Self.least {
            ChatPerfSignal.count("chat.shift.frames")
            ChatPerfSignal.count("chat.shift.pt", Double(abs(shift)))
        }
        if abs(within) > Self.least {
            ChatPerfSignal.count("chat.shift.inFrames")
            ChatPerfSignal.count("chat.shift.inPt", Double(abs(within)))
        }
        if let run, run.state != state { flush() }
        var open = run ?? Run(began: before.time, state: state, row: String(row.id.prefix(2)), y: wasY - before.bandTop)
        open.frames += 1
        open.ended = frame.time
        open.pt += shift
        if abs(shift) > abs(open.worst) { open.worst = shift }
        if abs(within) > abs(open.within) { open.within = within }
        open.offsetDelta += offsetDelta
        open.topDelta += topDelta
        open.heightDelta += frame.contentHeight - before.contentHeight
        open.roomDelta += frame.roomBefore - before.roomBefore
        open.insetDelta += frame.insetBottom - before.insetBottom
        open.over = max(open.over, over)
        if let inserted, open.inserted == nil { open.inserted = inserted }
        if let resized, open.resized == nil {
            open.resized = String(format: "%@%+.0f@%.0f", String(resized.id.prefix(2)), Double(resized.by), Double(resized.y))
        }
        run = open
        if open.frames >= Self.runFrames { flush() }
    }

    /// A move drawn as an animation: each display frame until it ends, how far the row went on screen.
    private func drawnFrame() {
        func moves(_ layer: CALayer) -> Bool {
            layer.animationKeys()?.contains { $0.hasPrefix("bounds") || $0.hasPrefix("position") } ?? false
        }
        guard var following = drawn, let scroll = port.scrollView, let cell = port.list?.cell(for: following.row),
              moves(scroll.layer) || moves(cell.layer), following.frames < 240 else { return finishDrawn() }
        following.frames += 1
        // Both as the display has them. A cell made in this pass (a page landed in the spring) has no
        // drawn place yet, and its place in the layout against the offset as drawn is not a place on
        // screen: read so, a page's 1,010 pt read as a step of the spring.
        if let shownCell = cell.layer.presentation(), let shownScroll = scroll.layer.presentation() {
            let y = shownCell.frame.minY - shownScroll.bounds.minY
            if let before = following.y { following.worst = max(following.worst, abs(y - before)) }
            following.y = y
        } else {
            following.y = nil
        }
        drawn = following
    }

    private func finishDrawn() {
        guard let done = drawn else { return }
        drawn = nil
        let text = String(format: "pt=%.0f n=%d step=%.0f st=%@ row=%@", Double(done.pt), done.frames, Double(done.worst),
                          done.state, String(done.row.prefix(2)))
        send("chat.shift.anim", text + why(from: done.began, to: CACurrentMediaTime(), room: Self.detailLength - text.count))
    }

    // MARK: Events

    /// Sends the run of shift frames that just ended, if one is open.
    private func flush() {
        guard let done = run else { return }
        run = nil
        var text = String(format: "pt=%.0f n=%d worst=%.0f st=%@ row=%@ y=%.0f dOff=%.0f dTop=%.0f", Double(done.pt), done.frames,
                          Double(done.worst), done.state, done.row, Double(done.y), Double(done.offsetDelta), Double(done.topDelta))
        if done.cut { text += " cut=1" }
        if abs(done.within) > Self.least { text += String(format: " in=%.0f", Double(done.within)) }
        if let resized = done.resized { text += " rs=" + resized }
        if let inserted = done.inserted { text += " new=" + inserted }
        if abs(done.heightDelta) > 0.5 { text += String(format: " h=%.0f", Double(done.heightDelta)) }
        if abs(done.roomDelta) > 0.5 { text += String(format: " room=%.0f", Double(done.roomDelta)) }
        if abs(done.insetDelta) > 0.5 { text += String(format: " ins=%.0f", Double(done.insetDelta)) }
        if done.over > 0.5 { text += String(format: " over=%.0f", Double(done.over)) }
        send("chat.shift", text + why(from: done.began, to: done.ended, room: Self.detailLength - text.count))
    }

    /// What the list and the controller did in the frames from `from` to `to`, newest first, as many
    /// as fit in `room` characters (the dashboard keeps ``detailLength`` of an event's detail).
    private func why(from: CFTimeInterval, to: CFTimeInterval, room: Int) -> String {
        var out = " why="
        var seen: Set<String> = []
        for cause in causes.reversed() where cause.time >= from - 0.05 && cause.time <= to + 0.002 && seen.insert(cause.text).inserted {
            let next = (seen.count == 1 ? "" : ",") + cause.text
            guard out.count + next.count <= room else { break }
            out += next
        }
        return seen.isEmpty || out.count <= 5 ? "" : out
    }

    private func send(_ name: String, _ detail: String) {
        let second = Int(CACurrentMediaTime())
        if second != sentSecond {
            sentSecond = second
            sentCount = 0
        }
        sentCount += 1
        Self.logFrame("E " + name + " " + detail)
        guard sentCount <= Self.eventsPerSecond else { return ChatPerfSignal.count("chat.shift.dropped") }
        ChatPerfSignal.event(name, detail)
    }

    /// Frames compared, a second's worth at a time: the samples say the recorder ran.
    private func postChecked() {
        guard checked > 0 else { return }
        ChatPerfSignal.count("chat.shift.checked", checked)
        checked = 0
    }
}
#endif
