import CmuxNextCompat
import CmuxNextWakeups

/// A terminal whose pane moves in a split, a close, a zoom or an unzoom takes no new output until the move ends.
///
/// The terminal shows its new size from the move's first frame: Ghostty's reflow at the final grid, with its bounds, in
/// the commit that shows the change (``TerminalFramePresenter``). Its grid goes to the program in that turn, and a
/// program that answers a new grid by erasing its screen and drawing it again later (Claude Code:
/// `ESC [2J ESC [3J ESC [H`, then its transcript) would show the pane empty in the move (Aziz, 2026-12-01: "the terminal
/// disappears briefly towards the end of the full screen transition ... should keep terminal alive until the very end
/// of the transition"). cmux#72678 kept the last picture at the old size to the move's end instead, for every
/// terminal, so a shell's reflow came only at the end and its old picture sat on a guessed edge until then (Aziz,
/// 2026-12-07: "make it atomic with the pane resizing ... terminal change should be instant"). Here the picture of the
/// new size shows at once and the output waits: the session's event loop (``TerminalSession`` `consume`) parks before
/// its next event while the pause is on, off the main thread, so the erase and the repaint are parsed together after
/// the move.
///
/// Bounds, each kept by this type alone:
/// - A pause ends at the move's end (``end()``) or ``limit`` after its begin, whichever is first. The deadline is a
///   timer of its own, not a frame tick: a main thread that stalls cannot keep a terminal quiet.
/// - A begin while paused changes nothing: moves that overlap (seven splits in 1.5 s) share the first one's deadline.
/// - After a pause the terminal takes output for as long as the pause lasted before it can pause again, so a terminal
///   that streams is quiet for at most half of any stretch and never longer than ``limit`` at once. A move that begins
///   inside that stretch does not pause (``begin()`` returns false): its terminal shows its output as it comes.
/// - Nothing is dropped or reordered: the loop reads its next event only after the pause, so events wait where they
///   already wait for a slow parse (the attachment's bounded step queue and the daemon's per-view buffer; a view that
///   falls 8 MiB behind is reattached for a fresh replay, as it is today).
/// - ``close()`` ends a pause for good (the session closed): no later begin pauses.
nonisolated final class TerminalOutputPause: Sendable {
    /// The backstop for a move that never reports its end. A pause ends when its move ends (``end()``), or at the first
    /// key typed into its terminal (``endForInput()``); this is only how long a lost end can keep the output. It is the
    /// bound cmux#72678's hold had (36 refreshes: 600 ms at 60 Hz), so no motion's own length is assumed: a limit
    /// shorter than a zoom's motion ended the pause in the zoom's last frames, which then showed the erased screen (the
    /// report of 2026-12-01 itself).
    static let limit: Duration = .milliseconds(600)

    /// What the pause did, cumulative (diagnostics and tests).
    struct Stats: Equatable, Sendable {
        /// Pauses that began.
        var pauses = 0
        /// Begins that did not pause: the terminal had not taken output for as long as its last pause.
        var refused = 0
        /// Pauses that ended at ``limit``, not at their move's end.
        var expired = 0
        /// Pauses that ended at a key typed into the terminal.
        var typed = 0
        /// Events that waited for a pause's end.
        var waited = 0
        /// The longest pause.
        var longest: Duration = .zero
    }

    private struct State {
        var generation: UInt64 = 0
        /// When the pause in force began; nil: not paused.
        var began: ContinuousClock.Instant?
        /// No pause begins before this (the output's share after the last pause).
        var notBefore: ContinuousClock.Instant?
        var waiters: [CheckedContinuation<Void, Never>] = []
        var closed = false
        var stats = Stats()
    }

    private let limit: Duration
    private let paused = Atomic<Bool>(false)
    private let state = Mutex(State())
    private let deadline = DemandTimer(owner: "TerminalOutputPause.limit")

    init(limit: Duration = TerminalOutputPause.limit) {
        self.limit = limit
    }

    /// Whether the terminal takes no output now. One atomic load: the event loop reads it before every event.
    var isPaused: Bool { paused.load(ordering: .acquiring) } // perf-hot: 0.2us terminal-key (every event of every terminal)

    /// What the pause did so far.
    var stats: Stats { state.withLock { $0.stats } }

    /// Pauses the output until ``end()``, at most ``limit``. Returns whether the terminal is paused after the call:
    /// false when it closed, or when it has not taken output for as long as its last pause lasted.
    @discardableResult
    func begin(now: ContinuousClock.Instant = .now) -> Bool {
        let begun = state.withLock { state -> UInt64? in
            guard !state.closed, state.began == nil else { return nil }
            if let notBefore = state.notBefore, now < notBefore {
                state.stats.refused += 1
                return nil
            }
            state.generation &+= 1
            state.began = now
            state.stats.pauses += 1
            paused.store(true, ordering: .releasing)
            return state.generation
        }
        guard let begun else { return isPaused }
        deadline.schedule(after: limit, reason: "a pane's move did not end") { [weak self] in
            self?.finish(generation: begun, expired: true)
        }
        return true
    }

    /// The move ended: the output goes on.
    func end(now: ContinuousClock.Instant = .now) {
        finish(generation: nil, expired: false, now: now)
    }

    /// The user typed into the terminal: its output goes on now, so a key's echo never waits for a pane's move. The
    /// typing path calls it only when ``isPaused`` (one atomic load per key at rest).
    func endForInput(now: ContinuousClock.Instant = .now) {
        finish(generation: nil, expired: false, typed: true, now: now)
    }

    /// The session closed: a pause ends, and none begins again.
    func close() {
        state.withLock { $0.closed = true }
        finish(generation: nil, expired: false)
    }

    /// Returns once no pause is on. The event loop awaits it before an event when ``isPaused``.
    func passed() async {
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            let parked = state.withLock { state -> Bool in
                guard state.began != nil else { return false }
                state.stats.waited += 1
                state.waiters.append(waiter)
                return true
            }
            if !parked { waiter.resume() }
        }
    }

    /// Ends the pause in force (`generation`: only that one, a deadline's own) and lets the waiting events go.
    private func finish(generation: UInt64?, expired: Bool, typed: Bool = false, now: ContinuousClock.Instant = .now) {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            guard let began = state.began, generation == nil || generation == state.generation else { return [] }
            let lasted = began.duration(to: now)
            state.began = nil
            state.notBefore = now.advanced(by: lasted)
            state.stats.longest = max(state.stats.longest, lasted)
            if expired { state.stats.expired += 1 }
            if typed { state.stats.typed += 1 }
            paused.store(false, ordering: .releasing)
            defer { state.waiters = [] }
            return state.waiters
        }
        if !expired { deadline.cancel() }
        waiters.forEach { $0.resume() }
    }
}
