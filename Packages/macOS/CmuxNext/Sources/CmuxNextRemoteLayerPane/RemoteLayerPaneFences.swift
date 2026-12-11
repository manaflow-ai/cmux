import CmuxNextWakeups
import CmuxRemoteLayerWire
import Darwin
import os

/// The fences a helper has answered (`resized` with a fence), as the pane's channel reads them, off the main thread: a
/// deadline that runs while the channel's message for an answer still waits for the main thread sees the answer.
nonisolated final class RemoteLayerFenceAnswers: Sendable {
    private let newest = OSAllocatedUnfairLock(initialState: UInt64(0))

    /// The newest fence answered.
    var latest: UInt64 { newest.withLock { $0 } }

    /// The channel read an answer to fence `number`.
    func answered(_ number: UInt64) {
        newest.withLock { $0 = max($0, number) }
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
    func send(_ fence: mach_port_t, number: UInt64) -> Bool
}

extension RemoteLayerFenceOutbox: RemoteLayerFenceSink {}

/// Resizing a pane in step with its helper (PROTOCOL.md, "Resizing in step"). For each new size, cmux makes a fence
/// for its window's next commit, sends it to the helper, and names it in the `geometry`; the window server shows that
/// commit only together with the helper's commit that carries the fence, so the pane's frame and the helper's picture
/// change size in the same frame on screen, never one before the other.
///
/// cmux never waits for the helper. A helper slower than cmux's frames gets several fences before it draws again; it
/// draws only the newest size and releases the older fences after that commit, so the window server shows cmux's frames
/// held on them together with it: the helper paces what reaches the screen, and nothing on screen goes out of step.
/// A helper that answers late must not hold cmux's window (a fence holds the whole window, not only the pane), so:
/// - Each fence is answered within ``limit`` of the deadline that covers it (the oldest unanswered fence's, then, once
///   that one is answered, the newest's), at most twice ``limit`` after it was sent.
/// - A fence still unanswered then is invalidated, which shows every frame cmux holds, and no fence is sent until the
///   helper answered it and the pane's size held still for ``settle`` (the resize ended): a helper slower than the limit
///   holds cmux's window once per resize, never again and again while it catches up. The pane meanwhile resizes without
///   waiting, as without fences.
@MainActor
final class RemoteLayerPaneFences {
    /// How long the helper has to answer the fence a deadline covers.
    static let limit: Duration = .milliseconds(100)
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
    func fence(from source: any RemoteLayerFenceSource) -> UInt64? {
        if let missed {
            guard settled, answers.latest >= missed else {
                waitForQuiet()
                return nil
            }
            self.missed = nil
        }
        // The pane moved to another window with a fence out: the old window's frame held on it shows now.
        if let old = self.source, old.identity != source.identity, sent > answers.latest { old.invalidateFences() }
        let port = source.createFencePort()
        guard port != 0 else { return nil }
        let number = sent + 1
        // The sink releases the port when it cannot send it, so the window's commit is not held for nothing.
        guard sink.send(port, number: number) else { return nil }
        sent = number
        self.source = source
        if timed == nil { time(number) }
        return number
    }

    private func time(_ number: UInt64) {
        timed = number
        deadline.schedule(after: limit) { @MainActor [weak self] in self?.check(number) }
    }

    /// The deadline for fence `number` came. Unanswered: every frame cmux holds is shown and fences stop until the helper
    /// answers it. Answered, with newer fences out: the newest gets its own deadline.
    private func check(_ number: UInt64) {
        timed = nil
        guard missed == nil else { return }
        if answers.latest < number {
            miss(number)
        } else if sent > answers.latest {
            time(sent)
        }
    }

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

    /// The helper is gone: nothing may stay held for it.
    func end() {
        deadline.cancel()
        quiet.cancel()
        timed = nil
        if sent > answers.latest { source?.invalidateFences() }
        source = nil
    }
}

/// A pane's resizing in step, across its helper's runs: the running helper's fence answers, read by its channel, and
/// its fences once it names a fence service.
@MainActor
final class RemoteLayerPaneResizing {
    /// Off only for a comparison (`debug.remote_layer {op: "resize"}` in DEV builds): new sizes go without fences.
    var inStep = true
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
        let answers = RemoteLayerFenceAnswers()
        self.answers = answers
        return { message in
            if case .resized(let resized) = message, let fence = resized.fence { answers.answered(fence) }
        }
    }

    /// The helper is up and named its fence service, or none.
    func ready(fenceService: String?) {
        fences?.end()
        fences = fenceService.flatMap(RemoteLayerFenceOutbox.init(service:)).map {
            RemoteLayerPaneFences(sink: $0, answers: answers, clock: clock)
        }
    }

    /// The fence for a new pane size, made from `source` (the pane's window context); nil when it goes without one.
    func fence(from source: @autoclosure () -> (any RemoteLayerFenceSource)?) -> UInt64? {
        guard inStep, let fences, let source = source() else { return nil }
        return fences.fence(from: source)
    }

    /// The helper is gone, or its connection: nothing stays held for it.
    func end() {
        fences?.end()
        fences = nil
    }

    var report: [String: Any] {
        ["fences": fences != nil, "fences_sent": Int(truncatingIfNeeded: fences?.sent ?? 0),
         "fences_answered": Int(truncatingIfNeeded: answers.latest), "fence_missed": fences?.missed != nil,
         "resizes_in_step": inStep]
    }
}
