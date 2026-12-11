// DEBUG and Demo builds only (compiled out of Release): what moved the chat transcript under the reader.
#if DEBUG && os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import QuartzCore
import UIKit

/// The chat transcript's truth recorder: each frame the app hands the display, where the rows the
/// reader sees are on screen, and every move of them that neither the reader's finger nor the list's
/// own glide explains.
///
/// The scroll bench (`ChatScrollBench`) asks the same question, but it moves the offset itself, on a
/// fixture, and reads 0 where a phone shifts. This reads the real list under real touches:
///
/// - A frame is the rows and the offset as the main run loop leaves them when it goes idle, after
///   Core Animation's commit has laid the list out: what is drawn next, never a state between a
///   write to the offset and the layout pass that goes with it.
/// - The reader's row is the first row that started under the header in the frame before. Its move
///   on screen from one frame to the next is `m`.
/// - What explains a move: at rest, nothing; under a finger, the finger's own move since the frame
///   before (less past either end, where the rubber band resists); in a glide, what the glide did the
///   frame before, a little less each frame, or a stop; past an end, the bounce.
/// - What is left over is a shift: counted (`chat.shift.frames`, `chat.shift.pt`) and, with the
///   frames that follow it, sent as one `chat.shift` event with its size and what the list did in
///   those frames (`cause`: the reload, the row that changed height, the inset that moved).
/// - Rows under the reader's row that moved by another amount changed height on screen
///   (`in=`, `rs=`): the same event, or `chat.shift.streamPt` alone for the running answer's growth.
/// - A move the transcript controller makes on purpose (the follow's rise, a disclosure's spring, the
///   keyboard) counts only as a snap of more than ``snap`` in one frame; a jump the reader asked
///   for never does. A move drawn as an animation is `chat.shift.anim`, with its largest drawn step.
///
/// It runs only while something listens (`isWanted`): the performance dashboard's sampler, the
/// performance monitor, or the scroll bench. Otherwise no observer, no display link, and every
/// hook below returns at once. On, a pass of the run loop in which nothing was laid out costs two
/// compares; the display link runs only while a move drawn as an animation is followed.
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
        /// The pan's travel so far, while a finger drags the page.
        var finger: CGFloat?
        var dragging: Bool
    }

    private struct Run {
        var began: CFTimeInterval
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
    private var observer: CFRunLoopObserver?
    private var token: FrameClock.Token?
    private var last: Frame?
    private var seenPasses = -1
    /// The rows' explained speed on screen in the frame before (points a second), while they moved.
    private var velocity: CGFloat?
    private var drivenDelta: CGFloat?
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
        guard observer == nil else { return }
        Self.current = self
        // After Core Animation's commit (order 2,000,000) and UIKit's own pass after it: the list is laid out.
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 2_500_000) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.committed() }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        self.observer = observer
    }

    func stop() {
        if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        observer = nil
        finishDrawn()
        flush()
        postChecked()
        if Self.current === self { Self.current = nil }
    }

    private func note(_ text: String, readerAsked: Bool) {
        let now = CACurrentMediaTime()
        if readerAsked { askedUntil = now + 0.6 }
        causes.append((now, String(text.prefix(40))))
        if causes.count > 12 { causes.removeFirst(causes.count - 12) }
    }

    /// The run loop goes idle: what it leaves is the next frame.
    private func committed() {
        guard let scroll = port.scrollView, let list = port.list, scroll.window != nil, scroll.bounds.height > 0 else {
            // Off screen: the next frame seen starts fresh.
            last = nil
            velocity = nil
            drivenDelta = nil
            finishDrawn()
            flush()
            return
        }
        // The transcript on screen is the one the list's and the controller's notes are about.
        Self.current = self
        let offset = scroll.contentOffset.y
        if let last, scroll.layoutPasses == seenPasses, offset == last.offset, drivenDelta == nil {
            // Nothing was laid out and the offset is where it was: the frame before, again.
            if run != nil || checked > 0, CACurrentMediaTime() - last.time > 0.05 {
                flush()
                postChecked()
            }
            if !scroll.isDecelerating, !scroll.isTracking { velocity = nil }
            return
        }
        seenPasses = scroll.layoutPasses
        let frame = snapshot(scroll, list, time: CACurrentMediaTime())
        let driven = drivenDelta
        drivenDelta = nil
        defer { last = frame }
        guard let before = last else { return }
        compare(before, frame, driven: driven, scroll: scroll, list: list)
    }

    private func snapshot(_ scroll: ChatTranscriptCollectionView, _ list: ChatTranscriptList, time: CFTimeInterval) -> Frame {
        var rows: [Row] = []
        for id in list.visibleRowIDs {
            guard let cell = list.cell(for: id), !cell.isHidden else { continue }
            rows.append(Row(id: id, top: cell.frame.minY, height: cell.frame.height))
        }
        let pan = scroll.panGestureRecognizer
        let finger: CGFloat? = pan.state == .began || pan.state == .changed ? pan.translation(in: scroll.window).y : nil
        return Frame(time: time, offset: scroll.contentOffset.y, rows: rows,
                     bandTop: port.headerBottom() - scroll.frame.minY, bandBottom: port.stackTop() - scroll.frame.minY,
                     contentHeight: list.layout.contentHeight, roomBefore: list.layout.room.before,
                     insetTop: scroll.contentInset.top, insetBottom: scroll.contentInset.bottom,
                     finger: finger, dragging: scroll.isDragging)
    }

    // MARK: A frame against the one before

    private func compare(_ before: Frame, _ frame: Frame, driven: CGFloat?, scroll: ChatTranscriptCollectionView, list: ChatTranscriptList) {
        checked += 1
        if checked >= 60 { postChecked() }
        let dt = CGFloat(max(frame.time - before.time, 1.0 / 240))
        var now: [String: Row] = [:]
        for row in frame.rows { now[row.id] = row }
        // Rows of the frame before that were on screen, top first.
        let seen = before.rows.filter { $0.top - before.offset < before.bandBottom && $0.top + $0.height - before.offset > before.bandTop }
        // The reader's row: the first that started under the header and is still there, else the
        // nearest one above it that is.
        let under = seen.firstIndex { $0.top - before.offset >= before.bandTop - 0.5 } ?? 0
        let order = Array(seen[under...]) + seen[..<under].reversed()
        let asked = CACurrentMediaTime() < askedUntil
        var mode = asked ? "jump" : port.moving()
        if mode == nil, abs(frame.insetBottom - before.insetBottom) > 0.5 || abs(frame.insetTop - before.insetTop) > 0.5 { mode = "inset" }
        let following = port.surface?.following ?? false
        guard let was = order.first(where: { now[$0.id] != nil }), let row = now[was.id] else {
            // No row of the frame before is left: the page was cut to another place.
            velocity = nil
            guard !seen.isEmpty, !frame.rows.isEmpty, mode == nil, !following, driven == nil, !scroll.isTracking, !scroll.isDecelerating else {
                return flush()
            }
            flush()
            run = Run(began: before.time, state: "rest", row: String(seen[under].id.prefix(2)), y: seen[under].top - before.offset - before.bandTop,
                      frames: 1, offsetDelta: frame.offset - before.offset, heightDelta: frame.contentHeight - before.contentHeight,
                      roomDelta: frame.roomBefore - before.roomBefore, cut: true)
            ChatPerfSignal.count("chat.shift.frames")
            flush()
            return
        }
        let wasY = was.top - before.offset
        let move = (row.top - frame.offset) - wasY
        let offsetDelta = frame.offset - before.offset
        let topDelta = row.top - was.top
        let lowest = -frame.insetTop
        let highest = max(lowest, scroll.contentSize.height + frame.insetBottom - scroll.bounds.height)
        let over = max(0, lowest - before.offset, before.offset - highest, lowest - frame.offset, frame.offset - highest)

        // What the finger or the glide explains: any move from `low` to `high`, or none (`stops`).
        var state = "rest"
        var low: CGFloat = 0, high: CGFloat = 0
        var stops = true
        func span(_ a: CGFloat, _ b: CGFloat, slack: CGFloat) {
            low = min(a, b) - slack
            high = max(a, b) + slack
        }
        if benched {
            // The bench moves the offset itself: what it meant to move explains a move, nothing else does.
            state = scroll.isTracking ? "drag" : (scroll.isDecelerating ? "glide" : "rest")
            span(0, -(driven ?? 0), slack: 0.5)
        } else if scroll.isTracking {
            if let from = before.finger, let to = frame.finger {
                state = "drag"
                let finger = to - from
                // In range a row goes where the finger goes; past an end, and as the drag starts, less far.
                if over < 0.5, before.dragging, frame.dragging { span(finger, finger, slack: 1.5) } else { span(0, finger, slack: 1.5) }
                stops = over >= 0.5 || !before.dragging
            } else {
                // A finger on the scroll indicator, or one not moving the page yet: the reader's own.
                state = "scrub"
                span(move, move, slack: 0)
            }
        } else if scroll.isDecelerating {
            let step = velocity.map { $0 * dt }
            if over >= 0.5 {
                // Past an end the bounce slows, turns and comes back, faster the further out it is.
                state = "bounce"
                let most = abs(step ?? 0) + max(8, 0.2 * over)
                span(-most, most, slack: 0)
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
        // The running answer growing under a reader is the answer, not a shift.
        let store = list.store
        let streams = store.isRunning && resized.flatMap { list.row($0.id)?.turnID } == store.turns.last?.id
        if abs(within) > Self.least, streams { ChatPerfSignal.count("chat.shift.streamPt", Double(abs(within))) }

        // The controller's own motion: only a snap counts, by the newest row when it follows it.
        let ours = mode != nil || (state == "rest" && following)
        if ours {
            var by = move
            if following, let end = seen.last(where: { now[$0.id] != nil }), let then = now[end.id] {
                by = (then.top - frame.offset) - (end.top - before.offset)
            }
            shift = mode == "jump" || mode == "top" || abs(by) <= Self.snap ? 0 : by
            state = mode ?? "follow"
            within = 0
        } else if streams {
            within = 0
        }
        guard abs(shift) > Self.least || abs(within) > Self.least else { return flush() }

        // Drawn as an animation (a spring to the new place): not a jump on screen.
        if animates(scroll, list, [row.id, seen.last { now[$0.id] != nil }?.id ?? row.id]) {
            ChatPerfSignal.count("chat.shift.animPt", Double(max(abs(shift), abs(within))))
            if drawn == nil, abs(shift) >= Self.snap { followDrawn(Drawn(row: row.id, began: before.time, pt: shift, state: state)) }
            return flush()
        }

        if abs(shift) > Self.least {
            ChatPerfSignal.count("chat.shift.frames")
            ChatPerfSignal.count("chat.shift.pt", Double(abs(shift)))
        }
        if abs(within) > Self.least { ChatPerfSignal.count("chat.shift.inPt", Double(abs(within))) }
        if let run, run.state != state { flush() }
        var open = run ?? Run(began: before.time, state: state, row: String(row.id.prefix(2)), y: wasY - before.bandTop)
        open.frames += 1
        open.pt += shift
        if abs(shift) > abs(open.worst) { open.worst = shift }
        if abs(within) > abs(open.within) { open.within = within }
        open.offsetDelta += offsetDelta
        open.topDelta += topDelta
        open.heightDelta += frame.contentHeight - before.contentHeight
        open.roomDelta += frame.roomBefore - before.roomBefore
        open.insetDelta += frame.insetBottom - before.insetBottom
        open.over = max(open.over, over)
        if let resized, open.resized == nil {
            open.resized = String(format: "%@%+.0f@%.0f", String(resized.id.prefix(2)), Double(resized.by), Double(resized.y))
        }
        run = open
        if open.frames >= Self.runFrames { flush() }
    }

    /// The offset, or the place of one of the rows `ids`, is in an animation (UIKit's keys for one:
    /// `bounds.origin`, `position`, ...).
    private func animates(_ scroll: ChatTranscriptCollectionView, _ list: ChatTranscriptList, _ ids: [String]) -> Bool {
        func moves(_ layer: CALayer?) -> Bool {
            layer?.animationKeys()?.contains { $0.hasPrefix("bounds") || $0.hasPrefix("position") } ?? false
        }
        return moves(scroll.layer) || ids.contains { moves(list.cell(for: $0)?.layer) }
    }

    /// A move drawn as an animation: each display frame until it ends, how far the row went on screen.
    private func followDrawn(_ move: Drawn) {
        drawn = move
        guard token == nil else { return }
        token = FrameClock.shared.subscribe { [weak self] _ in self?.drawnFrame() }
    }

    private func drawnFrame() {
        guard var following = drawn, let scroll = port.scrollView, let list = port.list, let cell = list.cell(for: following.row),
              animates(scroll, list, [following.row]), following.frames < 240 else { return finishDrawn() }
        let y = (cell.layer.presentation() ?? cell.layer).frame.minY - (scroll.layer.presentation() ?? scroll.layer).bounds.minY
        if let before = following.y { following.worst = max(following.worst, abs(y - before)) }
        following.y = y
        following.frames += 1
        drawn = following
    }

    private func finishDrawn() {
        if let token { FrameClock.shared.unsubscribe(token) }
        token = nil
        guard let done = drawn else { return }
        drawn = nil
        send("chat.shift.anim", String(format: "pt=%.0f n=%d step=%.0f st=%@ row=%@", Double(done.pt), done.frames, Double(done.worst),
                                       done.state, String(done.row.prefix(2))) + why(since: done.began))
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
        if abs(done.heightDelta) > 0.5 { text += String(format: " h=%.0f", Double(done.heightDelta)) }
        if abs(done.roomDelta) > 0.5 { text += String(format: " room=%.0f", Double(done.roomDelta)) }
        if abs(done.insetDelta) > 0.5 { text += String(format: " ins=%.0f", Double(done.insetDelta)) }
        if done.over > 0.5 { text += String(format: " over=%.0f", Double(done.over)) }
        send("chat.shift", text + why(since: done.began))
    }

    /// What the list did from just before `time` on, oldest first.
    private func why(since time: CFTimeInterval) -> String {
        let recent = causes.filter { $0.time >= time - 0.05 }.map(\.text)
        guard !recent.isEmpty else { return "" }
        var seen: Set<String> = []
        return " why=" + recent.filter { seen.insert($0).inserted }.suffix(4).joined(separator: ",")
    }

    private func send(_ name: String, _ detail: String) {
        let second = Int(CACurrentMediaTime())
        if second != sentSecond {
            sentSecond = second
            sentCount = 0
        }
        sentCount += 1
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
