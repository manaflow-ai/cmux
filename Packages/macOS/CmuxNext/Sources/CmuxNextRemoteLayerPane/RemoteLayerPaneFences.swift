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
        /// Commits cmux let go itself because a fence was still out the hold after it (``RemoteLayerPaneFences/hold``).
        var invalidated = 0
        /// When the channel read each of the newest answers (uptime nanoseconds), and whether the helper let it go: the
        /// DEV trace (``RemoteLayerPaneFences/trace``).
        var times: [UInt64: Time] = [:]
    }

    /// When the channel read an answer, and whether it was the helper letting the fence go.
    struct Time: Sendable, Equatable {
        var at: UInt64
        var released: Bool
    }

    private let answers = OSAllocatedUnfairLock(initialState: Answers())

    /// The newest fence answered.
    var latest: UInt64 { answers.withLock { $0.newest } }
    /// How many answers were the helper letting fences go.
    var released: Int { answers.withLock { $0.released } }
    /// How many times cmux let its commit go with this helper's fence still out (``RemoteLayerPaneFences/hold``).
    var invalidated: Int { answers.withLock { $0.invalidated } }
    func invalidatedByHost() { answers.withLock { $0.invalidated += 1 } }

    /// When the channel read the answer to fence `number` (one of the newest few hundred), if it did.
    func time(of number: UInt64) -> Time? { answers.withLock { $0.times[number] } }

    func isAnswered(_ number: UInt64) -> Bool {
        answers.withLock { number <= $0.through || $0.above.contains(number) }
    }

    /// The channel read an answer to fence `number`: a commit that carried it, or the helper letting it go (`released`).
    func answered(_ number: UInt64, released: Bool = false) {
        let now = DispatchTime.now().uptimeNanoseconds
        answers.withLock { answers in
            answers.times[number] = Time(at: now, released: released)
            if answers.times.count > 1_024 {
                let cut = max(answers.newest, number) &- 512
                answers.times = answers.times.filter { $0.key > cut }
            }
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
    /// ``invalidateFences()`` for any thread (nil: none): a deadline after cmux's commit runs off the main thread.
    var anyThreadInvalidation: (@Sendable () -> Void)? { get }
}

extension RemoteLayerFenceSource {
    var anyThreadInvalidation: (@Sendable () -> Void)? { nil }
}

extension RemoteLayerCoreAnimationContext: RemoteLayerFenceSource {
    var anyThreadInvalidation: (@Sendable () -> Void)? { invalidatorForAnyThread() }
}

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
    /// Fences made, and the main thread's time making them and sending them (nanoseconds), for `remoteLayer.state`.
    private(set) var made = 0
    private(set) var makeNanos: UInt64 = 0
    private(set) var sendNanos: UInt64 = 0
    /// The newest ``traced`` fences sent, with their timing, while `tracing` (`debug.remote_layer resize {trace: true}` in
    /// DEV builds): a frame-by-frame look at where a fence's time goes.
    var tracing = false
    private(set) var trace: [RemoteLayerFenceTrace] = []
    static let traced = 600
    /// How long after cmux's commit a fence may still hold it before cmux lets the commit go itself (off the main
    /// thread: `-[CAContext invalidateFences]`), so the next frame's drawing, which waits on the main thread for a held
    /// commit, never waits longer (`debug.remote_layer resize {hold_ms}` in DEV builds; nil: only the helper's deadline).
    var hold: Duration?
    /// The first fence of cmux's commit under way that a hold covers (its after-commit handler is set): one hold per
    /// commit, whichever number of resize steps it carries.
    private var holdFirst: UInt64?
    private let clock: any Clock<Duration>
    private let afterCommit: @MainActor (@escaping @MainActor () -> Void) -> Bool

    /// `afterCommit` runs a block right after the current transaction commits (``RemoteLayerSharedFences/afterCommit(_:)``).
    init(sink: any RemoteLayerFenceSink, answers: RemoteLayerFenceAnswers, limit: Duration = RemoteLayerPaneFences.limit,
         clock: any Clock<Duration> = ContinuousClock(),
         afterCommit: @escaping @MainActor (@escaping @MainActor () -> Void) -> Bool = RemoteLayerSharedFences.afterCommit) {
        self.sink = sink
        self.answers = answers
        self.limit = limit
        self.clock = clock
        self.afterCommit = afterCommit
        deadline = DemandTimer(owner: "remote-layer.fence-deadline", clock: clock)
        quiet = DemandTimer(owner: "remote-layer.fence-settle", clock: clock)
    }

    /// A fence for the commit about to show a new pane size, sent to the helper; its number goes in the `geometry`.
    /// Nil when this size goes without one (the helper missed one, or the window has no context).
    /// `stamp` says when the size was known and which vsync the deadline was taken from (the DEV trace); `shared` makes
    /// one fence per commit of the window for every pane in it (a DEV comparison, ``RemoteLayerSharedFences``).
    /// `hostMargin` (seconds): cmux lets its commit go itself at the vsync that commit makes, less this margin for the
    /// window server to composite it, when this fence still holds it then (``RemoteLayerPaneResizing/hostMargin``).
    func fence(from source: any RemoteLayerFenceSource, deadline: UInt64, stamp: RemoteLayerFenceStamp = .init(),
               shared: RemoteLayerSharedFences? = nil, hostMargin: Double? = nil) -> UInt64? {
        if let missed {
            guard settled, answers.isAnswered(missed) else {
                waitForQuiet()
                return nil
            }
            self.missed = nil
        }
        // The pane moved to another window with a fence out: the old window's frame held on it shows now.
        if let old = self.source, old.identity != source.identity, hasPending { old.invalidateFences() }
        let start = DispatchTime.now().uptimeNanoseconds
        let port = shared.map { $0.port(for: source) } ?? source.createFencePort()
        guard port != 0 else { return nil }
        let number = sent + 1
        let now = DispatchTime.now().uptimeNanoseconds
        // The sink releases the port when it cannot send it, so the window's commit is not held for nothing.
        guard sink.send(port, number: number, deadline: deadline) else { return nil }
        let after = DispatchTime.now().uptimeNanoseconds
        made += 1
        makeNanos += now &- start
        sendNanos += after &- now
        if tracing {
            trace.append(RemoteLayerFenceTrace(number: number, asked: stamp.asked, sent: after, deadline: deadline, vsync: stamp.vsync,
                                               period: stamp.period, make: now &- start, live: stamp.live))
            if trace.count > Self.traced { trace.removeFirst(trace.count - Self.traced) }
            _ = afterCommit { [weak self] in
                guard let self, let index = self.trace.lastIndex(where: { $0.number == number }) else { return }
                self.trace[index].cmuxCommitted = DispatchTime.now().uptimeNanoseconds
            }
        }
        sent = number
        if holdFirst == nil, let invalidate = source.anyThreadInvalidation {
            if let hostMargin, stamp.period > 0 {
                let (vsync, period) = (stamp.vsync, stamp.period)
                holdAfterCommit(from: number, invalidate: invalidate) { committed in
                    .nanoseconds(Int64(Self.vsyncAfterCommit(committed, vsync: vsync, period: period, margin: hostMargin) - committed))
                }
            } else if let hold {
                holdAfterCommit(from: number, invalidate: invalidate) { _ in hold }
            }
        }
        // Answered ones go, but the newest few stay for ``resized(_:)``'s timing of the one a commit carried.
        if sentAt.count > 64 { sentAt = sentAt.filter { !answers.isAnswered($0.key) || $0.key + 8 > number } }
        sentAt[number] = now
        self.source = source
        if timed == nil { time(number) }
        return number
    }

    /// Once cmux's commit that waits on fences `first` through the newest made before it is out, they may hold it
    /// `holdFor(commit time)` more; one still unanswered then and cmux lets the commit go itself, from off the main
    /// thread (`-[CAContext invalidateFences]`). A hold of zero lets it go right after it went, on the main thread (a fence
    /// then makes the helper's picture atomic with cmux's only when the helper's commit reached the window server first).
    private func holdAfterCommit(from first: UInt64, invalidate: @escaping @Sendable () -> Void,
                                 holdFor: @escaping @MainActor (UInt64) -> Duration) {
        let answers = answers, clock = clock
        let armed = afterCommit { [weak self] in
            guard let self else { return }
            self.holdFirst = nil
            let numbers = first...self.sent
            let hold = holdFor(DispatchTime.now().uptimeNanoseconds)
            guard hold > .zero else {
                guard numbers.contains(where: { !answers.isAnswered($0) }) else { return }
                invalidate()
                answers.invalidatedByHost()
                return
            }
            Task.detached {
                // wakeup-allow: one-shot deadline of one resize commit of the pane, within a frame
                do { try await clock.sleep(for: hold, tolerance: .microseconds(100)) } catch { return }
                guard numbers.contains(where: { !answers.isAnswered($0) }) else { return }
                invalidate()
                answers.invalidatedByHost()
            }
        }
        if armed { holdFirst = first }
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

    /// For a commit of cmux's that went at `committed` (uptime nanoseconds): the next vsync, less `margin` seconds for
    /// the window server to composite the frame, on the grid of vsyncs `period` apart from `vsync` (nanoseconds); a
    /// commit within the margin of that vsync gets `committed` itself, let go at once: holding it to the vsync after
    /// would cost the frame it might still make without a fence.
    nonisolated static func vsyncAfterCommit(_ committed: UInt64, vsync: UInt64, period: UInt64, margin: Double) -> UInt64 {
        let margin = UInt64(max(margin, 0) * 1e9)
        guard period > 0 else { return committed }
        var next = vsync
        if committed >= next { next += ((committed - next) / period + 1) * period }
        return max(committed, next - min(margin, next))
    }

    /// The deadline for a fence sent at `now` (uptime nanoseconds): the first vsync of the pane's screen that cmux's
    /// frame can still make, less an eighth of a frame (at least 2 ms) for the window server to composite it (measured at
    /// 60 Hz: 1 ms made cmux miss 5 to 12 vsyncs in 350 frames, 2 ms 1 or 2, a fifth of a frame 0 or 1 but let go of
    /// more fences of a helper 4 ms slower: 280 against 140 of 350). The vsyncs
    /// are `period` seconds apart from `last` (`NSScreen.lastDisplayUpdateTimestamp`, host time, the clock `now` is
    /// on); cmux's frame needs at least 1 ms to commit after sending. A helper that commits by then shows in the same
    /// frame as cmux; holding cmux's frame any later would make it miss that vsync.
    nonisolated static func vsyncDeadline(now: UInt64, last: Double, period: Double, margin: Double? = nil) -> UInt64 {
        let period = period > 0.002 ? period : 1.0 / 60
        // `margin`: a DEV comparison (`debug.remote_layer resize {margin_ms}`).
        let margin = margin ?? max(period / 8, 0.002)
        let seconds = Double(now) / 1e9
        var vsync = last + period * max(0, ((seconds - last) / period).rounded(.up))
        while vsync - margin < seconds + 0.001 { vsync += period }
        return UInt64((vsync - margin) * 1e9)
    }

    /// The helper drew a size: with the fence it carried, how long after cmux sent that fence its commit went out.
    func resized(_ resized: RemoteLayerMessage.Resized) {
        guard let fence = resized.fence else { return }
        carried += 1
        if tracing, let committed = resized.committed, let index = trace.lastIndex(where: { $0.number == fence }) {
            trace[index].committed = committed
        }
        if let sentAt = sentAt[fence], let committed = resized.committed, committed >= sentAt {
            helperLag.append(committed - sentAt)
            if helperLag.count > Self.timings { helperLag.removeFirst(helperLag.count - Self.timings) }
        }
        sentAt = sentAt.filter { $0.key > fence }
    }

    /// The trace's rows for `remoteLayer.state`: `number, asked, sent, deadline, vsync, period, make, live, committed,
    /// answered, released, cmux_committed` (uptime nanoseconds; 0: none; `released` 1 when the helper let it go, 0 when
    /// a commit or a newer fence's commit answered it, -1 not answered yet).
    var traceRows: [[Int]] {
        trace.map { row in
            let answer = answers.time(of: row.number)
            let answered = answers.isAnswered(row.number)
            return [row.number, row.asked, row.sent, row.deadline, row.vsync, row.period, row.make].map { Int(truncatingIfNeeded: $0) }
                + [row.live ? 1 : 0, Int(truncatingIfNeeded: row.committed), Int(truncatingIfNeeded: answer?.at ?? 0),
                   answer.map { $0.released ? 1 : 0 } ?? (answered ? 0 : -1), Int(truncatingIfNeeded: row.cmuxCommitted)]
        }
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
