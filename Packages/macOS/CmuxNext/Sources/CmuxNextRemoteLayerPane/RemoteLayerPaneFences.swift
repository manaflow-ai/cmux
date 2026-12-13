import CmuxNextWakeups
import CmuxRemoteLayerWire
import Darwin
import Dispatch
import os

/// The fences a helper has answered, as the pane's channel reads them, off the main thread: a deadline that runs while
/// the channel's message for an answer still waits for the main thread sees the answer. A commit that carried a fence
/// (`resized`) answers it and every older one (the helper releases those with that commit); the helper letting a fence
/// go (`fenceReleased`: it could not draw it in time) answers that one only, which may come before older ones it still
/// holds.
nonisolated final class RemoteLayerFenceAnswers: Sendable {
    private struct Answers {
        /// Every fence through this one is answered.
        var through: UInt64 = 0
        /// Fences after `through` the helper let go.
        var above: Set<UInt64> = []
        var newest: UInt64 = 0
        var released = 0
    }

    private let answers = OSAllocatedUnfairLock(initialState: Answers())

    /// The newest fence answered.
    var latest: UInt64 { answers.withLock { $0.newest } }
    /// How many answers were the helper letting fences go.
    var released: Int { answers.withLock { $0.released } }

    func isAnswered(_ number: UInt64) -> Bool {
        answers.withLock { number <= $0.through || $0.above.contains(number) }
    }

    /// The channel read an answer to fence `number`: a commit that carried it, or the helper letting it go (`released`).
    func answered(_ number: UInt64, released: Bool = false) {
        answers.withLock { answers in
            answers.newest = max(answers.newest, number)
            if released {
                answers.released += 1
                if number > answers.through { answers.above.insert(number) }
            } else {
                answers.through = max(answers.through, number)
            }
            while answers.above.remove(answers.through + 1) != nil { answers.through += 1 }
            answers.above = answers.above.filter { $0 > answers.through }
        }
    }

    /// What the channel calls with each message, off the main thread.
    var peek: @Sendable (RemoteLayerMessage) -> Void {
        { [self] message in
            switch message {
            case .resized(let resized): if let fence = resized.fence { answered(fence) }
            case .fenceReleased(let released): answered(released.fence, released: true)
            default: break
            }
        }
    }
}

/// What makes and drops cmux's side of a fence: the pane's window context (``RemoteLayerCoreAnimationContext``).
@MainActor
protocol RemoteLayerFenceSource {
    /// A fence the window's next commit waits on; 0 when there is none.
    func createFencePort() -> mach_port_t
    /// Stops holding the window's commits on its fences.
    func invalidateFences()
    /// Which window context this is: a pane that moves to another window makes its fences from another one.
    var identity: ObjectIdentifier { get }
}

extension RemoteLayerCoreAnimationContext: RemoteLayerFenceSource {}

/// Where fences go: the helper's fence inbox (``RemoteLayerFenceOutbox``).
@MainActor
protocol RemoteLayerFenceSink: AnyObject {
    /// Moves `fence` to the helper, to be committed or let go by `deadline` (`DispatchTime` uptime nanoseconds).
    func send(_ fence: mach_port_t, number: UInt64, deadline: UInt64) -> Bool
}

extension RemoteLayerFenceOutbox: RemoteLayerFenceSink {}

/// Resizing a pane in step with its helper (PROTOCOL.md, "Resizing in step"). For each new size, cmux makes a fence
/// for its window's next commit, sends it to the helper, and names it in the `geometry`; the window server shows that
/// commit only together with the helper's commit that carries the fence, so the pane's frame and the helper's picture
/// change size in the same frame on screen, never one before the other.
///
/// cmux never waits for the helper, and a fence never makes cmux's frame miss its vsync: each fence goes with a
/// deadline, the screen's next vsync less the window server's time to composite (``vsyncDeadline(now:last:period:)``),
/// sent mid-frame, before cmux's commit. The helper's fence thread lets a fence go at its deadline when the helper has
/// not drawn it, and at once when it cannot draw it in time (it is still drawing an older size, or fell behind), without
/// waiting for the helper's main thread. A helper that draws in time shows each size in the same frame as cmux; one that
/// cannot shows its picture a frame or more after the pane's size, at the pane's top left with the canvas's background
/// beyond it, and holds nothing.
///
/// A helper that keeps a fence anyway (a stopped process, a helper without the SDK's fence thread) must not hold cmux's
/// window (a fence holds the whole window, not only the pane), so cmux has its own backstop:
/// - Each fence is answered within ``limit`` of the deadline that covers it (the oldest unanswered fence's, then, once
///   that one is answered, the oldest one still unanswered), at most twice ``limit`` after it was sent.
/// - A fence still unanswered then is invalidated, which shows every frame cmux holds, and no fence is sent until the
///   helper answered it and the pane's size held still for ``settle`` (the resize ended): a helper slower than the limit
///   holds cmux's window once per resize, never again and again while it catches up. The pane meanwhile resizes without
///   waiting, as without fences.
@MainActor
final class RemoteLayerPaneFences {
    /// How long the helper has to answer the fence cmux's backstop covers (the helper's own deadline is a frame).
    static let limit: Duration = .milliseconds(50)
    /// How many timings ``helperLag`` keeps.
    static let timings = 240
    /// After a miss, how long the pane's size holds still before fences resume.
    static let settle: Duration = .milliseconds(300)

    let answers: RemoteLayerFenceAnswers
    private let sink: any RemoteLayerFenceSink
    private let limit: Duration
    private let deadline: DemandTimer
    private let quiet: DemandTimer
    /// After a miss: true once the pane's size held still for ``settle``.
    private(set) var settled = false
    private var quietGeneration = 0
    /// The newest fence sent.
    private(set) var sent: UInt64 = 0
    /// A fence the helper did not answer in time: none is sent until it answers it.
    private(set) var missed: UInt64?
    /// The fence the running deadline covers.
    private var timed: UInt64?
    /// The context the fences were made from, to release them when the helper misses one.
    private var source: (any RemoteLayerFenceSource)?
    /// When each fence still unanswered, and each of the newest few, was sent (uptime nanoseconds).
    private var sentAt: [UInt64: UInt64] = [:]
    /// For the newest fences the helper's commits carried: how long after cmux sent each one the helper's commit went
    /// out (nanoseconds). cmux's own commit follows its send by the rest of its frame, so this bounds the hold.
    private(set) var helperLag: [UInt64] = []
    private(set) var carried = 0

    init(sink: any RemoteLayerFenceSink, answers: RemoteLayerFenceAnswers, limit: Duration = RemoteLayerPaneFences.limit,
         clock: any Clock<Duration> = ContinuousClock()) {
        self.sink = sink
        self.answers = answers
        self.limit = limit
        deadline = DemandTimer(owner: "remote-layer.fence-deadline", clock: clock)
        quiet = DemandTimer(owner: "remote-layer.fence-settle", clock: clock)
    }

    /// A fence for the commit about to show a new pane size, sent to the helper; its number goes in the `geometry`.
    /// Nil when this size goes without one (the helper missed one, or the window has no context).
    func fence(from source: any RemoteLayerFenceSource, deadline: UInt64) -> UInt64? {
        if let missed {
            guard settled, answers.isAnswered(missed) else {
                waitForQuiet()
                return nil
            }
            self.missed = nil
        }
        // The pane moved to another window with a fence out: the old window's frame held on it shows now.
        if let old = self.source, old.identity != source.identity, hasPending { old.invalidateFences() }
        let port = source.createFencePort()
        guard port != 0 else { return nil }
        let number = sent + 1
        let now = DispatchTime.now().uptimeNanoseconds
        // The sink releases the port when it cannot send it, so the window's commit is not held for nothing.
        guard sink.send(port, number: number, deadline: deadline) else { return nil }
        sent = number
        // Answered ones go, but the newest few stay for ``resized(_:)``'s timing of the one a commit carried.
        if sentAt.count > 64 { sentAt = sentAt.filter { !answers.isAnswered($0.key) || $0.key + 8 > number } }
        sentAt[number] = now
        self.source = source
        if timed == nil { time(number) }
        return number
    }

    private func time(_ number: UInt64) {
        timed = number
        deadline.schedule(after: limit) { @MainActor [weak self] in self?.check(number) }
    }

    /// The deadline for fence `number` came. Unanswered: every frame cmux holds is shown and fences stop until the helper
    /// answers it. Answered, with newer fences out: the oldest of them still unanswered gets its own deadline.
    private func check(_ number: UInt64) {
        timed = nil
        guard missed == nil else { return }
        if !answers.isAnswered(number) {
            miss(number)
        } else if let next = sentAt.keys.filter({ $0 > number && !answers.isAnswered($0) }).min() {
            time(next)
        }
    }

    /// A fence sent and not answered yet.
    private var hasPending: Bool { sentAt.keys.contains { !answers.isAnswered($0) } }

    private func miss(_ number: UInt64) {
        missed = number
        timed = nil
        deadline.cancel()
        source?.invalidateFences()
        waitForQuiet()
    }

    /// Fences resume only after the pane's size holds still for ``settle``: each new size restarts the wait.
    private func waitForQuiet() {
        settled = false
        quietGeneration += 1
        let generation = quietGeneration
        quiet.schedule(after: Self.settle) { @MainActor [weak self] in
            // A deadline claimed before a reset still runs: only the newest counts.
            guard let self, self.quietGeneration == generation else { return }
            self.settled = true
        }
    }

    /// The deadline for a fence sent at `now` (uptime nanoseconds): the first vsync of the pane's screen that cmux's
    /// frame can still make, less an eighth of a frame (at least 2 ms) for the window server to composite it (measured at
    /// 60 Hz: 1 ms made cmux miss 5 to 12 vsyncs in 350 frames, 2 ms 1 or 2, a fifth of a frame 0 or 1 but let go of
    /// more fences of a helper 4 ms slower: 280 against 140 of 350). The vsyncs
    /// are `period` seconds apart from `last` (`NSScreen.lastDisplayUpdateTimestamp`, host time, the clock `now` is
    /// on); cmux's frame needs at least 1 ms to commit after sending. A helper that commits by then shows in the same
    /// frame as cmux; holding cmux's frame any later would make it miss that vsync.
    nonisolated static func vsyncDeadline(now: UInt64, last: Double, period: Double) -> UInt64 {
        let period = period > 0.002 ? period : 1.0 / 60
        let margin = max(period / 8, 0.002)
        let seconds = Double(now) / 1e9
        var vsync = last + period * max(0, ((seconds - last) / period).rounded(.up))
        while vsync - margin < seconds + 0.001 { vsync += period }
        return UInt64((vsync - margin) * 1e9)
    }

    /// The helper drew a size: with the fence it carried, how long after cmux sent that fence its commit went out.
    func resized(_ resized: RemoteLayerMessage.Resized) {
        guard let fence = resized.fence else { return }
        carried += 1
        if let sentAt = sentAt[fence], let committed = resized.committed, committed >= sentAt {
            helperLag.append(committed - sentAt)
            if helperLag.count > Self.timings { helperLag.removeFirst(helperLag.count - Self.timings) }
        }
        sentAt = sentAt.filter { $0.key > fence }
    }

    /// The helper is gone: nothing may stay held for it.
    func end() {
        deadline.cancel()
        quiet.cancel()
        timed = nil
        if hasPending { source?.invalidateFences() }
        source = nil
    }
}

/// A pane's resizing in step, across its helper's runs: the running helper's fence answers, read by its channel, and
/// its fences once it names a fence service.
@MainActor
final class RemoteLayerPaneResizing {
    /// Off only for a comparison (`debug.remote_layer {op: "resize"}` in DEV builds): new sizes go without fences.
    var inStep = true
    /// A window live resize (the person dragging the window's edge) goes without fences: each of the window's frames
    /// would wait for every helper pane's commit, the slowest of them: with eight panes (and no frame nudges) the drag
    /// missed 31% of its frames with fences, 16% without, 7% with the helpers stopped (2026-12-13, cmux21). A
    /// helper's picture then follows the pane's size by a frame, its top left in place, the canvas's background beyond
    /// it. True only for a comparison (`debug.remote_layer {op: "resize", live_fences}` in DEV builds).
    var fencesInLiveResize = false
    /// New sizes sent without a fence because the window was in a live resize (`remoteLayer.state`).
    private(set) var liveResizeSizes = 0
    private var answers = RemoteLayerFenceAnswers()
    private var fences: RemoteLayerPaneFences?
    private let clock: any Clock<Duration>

    init(clock: any Clock<Duration>) {
        self.clock = clock
    }

    /// A new helper run: what its channel calls with each message, off the main thread, so a fence deadline sees an
    /// answer the main thread has not handled yet.
    func started() -> @Sendable (RemoteLayerMessage) -> Void {
        end()
        answers = RemoteLayerFenceAnswers()
        return answers.peek
    }

    /// The helper is up and named its fence inbox, or none. `peer` is the pid on the other end of its socket, as the
    /// kernel reports it: only an inbox named for that pid gets fences (``RemoteLayerFenceOutbox``), so a helper cannot
    /// have cmux send them to another process.
    func ready(fenceInbox: String?, peer: pid_t?) {
        fences?.end()
        fences = fenceInbox.flatMap { name in peer.flatMap { RemoteLayerFenceOutbox(service: name, peer: $0) } }.map {
            RemoteLayerPaneFences(sink: $0, answers: answers, clock: clock)
        }
    }

    /// Instead of the screen's next vsync, a fixed time from sending for the helper to draw each size in step
    /// (`debug.remote_layer {op: "resize", budget_ms}` in DEV builds, to compare).
    var budget: Duration?

    /// Whether a new size goes with a fence, when the pane's window is in a live resize (`liveResize`) or not.
    func sendsFences(liveResize: Bool) -> Bool {
        inStep && (!liveResize || fencesInLiveResize)
    }

    /// The fence for a new pane size, made from `source` (the pane's window context), for the helper to draw by
    /// `deadline` (``RemoteLayerPaneFences/vsyncDeadline(now:last:period:)``); nil when it goes without one, as in a
    /// live resize of the window (`liveResize`).
    func fence(from source: @autoclosure () -> (any RemoteLayerFenceSource)?, deadline: UInt64, liveResize: Bool = false) -> UInt64? {
        guard let fences else { return nil }
        guard sendsFences(liveResize: liveResize) else {
            if inStep { liveResizeSizes += 1 }
            return nil
        }
        guard let source = source() else { return nil }
        var deadline = deadline
        if let budget {
            let (seconds, attoseconds) = budget.components
            deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(seconds, 0)) * 1_000_000_000 + UInt64(max(attoseconds, 0) / 1_000_000_000)
        }
        return fences.fence(from: source, deadline: deadline)
    }

    func resized(_ resized: RemoteLayerMessage.Resized) {
        fences?.resized(resized)
    }

    /// The helper is gone, or its connection: nothing stays held for it.
    func end() {
        fences?.end()
        fences = nil
    }

    var report: [String: Any] {
        let lag = (fences?.helperLag ?? []).sorted()
        func percentile(_ p: Double) -> Double {
            lag.isEmpty ? 0 : Double(lag[min(lag.count - 1, Int(Double(lag.count) * p))]) / 1_000_000
        }
        return ["fences": fences != nil, "fences_sent": Int(truncatingIfNeeded: fences?.sent ?? 0),
                "fences_answered": Int(truncatingIfNeeded: answers.latest), "fences_carried": fences?.carried ?? 0,
                "fences_released": answers.released, "fence_missed": fences?.missed != nil, "resizes_in_step": inStep,
                "fences_in_live_resize": fencesInLiveResize, "live_resize_sizes": liveResizeSizes,
                // 0: the screen's next vsync.
                "fence_budget_ms": budget.map { Double($0.components.seconds) * 1000 + Double($0.components.attoseconds) / 1e15 } ?? 0,
                "helper_lag_ms": ["p50": percentile(0.5), "p95": percentile(0.95), "max": percentile(1), "count": lag.count]]
    }
}
