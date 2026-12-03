import CmuxDesignSystem
import Foundation
import Observation
import SwiftUI

/// Jittered exponential backoff for ``AutoRetry``: retry `n` (0-based) waits
/// `min(cap, first * 2^n)`, drawn uniformly from its upper half so phones that
/// failed together do not retry together.
struct AutoRetryBackoff: Sendable, Equatable {
    var first: Duration
    var cap: Duration

    init(first: Duration, cap: Duration) {
        self.first = first
        self.cap = cap
    }

    /// 1 s, 2 s, 4 s ... up to 30 s between attempts.
    static let standard = AutoRetryBackoff(first: .seconds(1), cap: .seconds(30))

    /// The wait before retry `n`; `unit` is a random draw in 0...1.
    func delay(beforeRetry n: Int, unit: Double) -> Duration {
        let full = min(cap, first * (1 << min(max(n, 0), 20)))
        let draw = min(max(unit, 0), 1)
        return full * (0.5 + 0.5 * draw)
    }
}

/// Retries a failed load on its own, so a fetch, a reconnect or a list reload comes back
/// without the person asking. The failure it shows after the quiet bound still offers Retry
/// (``retryNow()``): a person who knows the network is back does not wait for the backoff.
///
/// - While the screen is visible and the app is in the foreground, a failure is
///   retried with ``AutoRetryBackoff`` (1 s, 2 s, 4 s ... 30 s, jittered).
/// - Coming back to the foreground (or the screen appearing again) retries once
///   at once.
/// - Nothing shows at first. Once the failure has lasted ``QuietStatusGate/threshold``
///   (the shared quiet bound), ``isQuietLineShown`` turns on: the screen shows the failure
///   and its Retry. It stays on through the attempts that follow, until one succeeds.
///
/// `perform` must return when its attempt has answered (succeeded or failed):
/// the failure in between (a "loading" phase) does not count as recovered.
@MainActor
@Observable
final class AutoRetry {
    /// The failure has lasted past the quiet bound: show it, with its Retry.
    var isQuietLineShown: Bool { gate.isShown }
    /// The person's Retry (``retryNow()``) has not answered yet: its button spins.
    private(set) var isRetryingNow = false
    /// Attempts made since the last success (tests and diagnostics).
    private(set) var attempts = 0

    @ObservationIgnored private let gate: QuietStatusGate
    @ObservationIgnored private let backoff: AutoRetryBackoff
    @ObservationIgnored private let clock: any Clock<Duration>
    @ObservationIgnored private let draw: () -> Double
    @ObservationIgnored private var perform: (@MainActor () async -> Void)?
    @ObservationIgnored private var failing = false
    @ObservationIgnored private var inFlight = false
    @ObservationIgnored private var visible = true
    @ObservationIgnored private var foreground = true
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var attemptTask: Task<Void, Never>?
    @ObservationIgnored private var attemptGeneration = 0
    @ObservationIgnored private var verdict: Task<Void, Never>?

    /// How long after an attempt returns the screen may still say it failed. A screen tells of
    /// the answer on its next update, a moment after the attempt's call returns; taking the
    /// loading phase in between for a success restarted the quiet bound on every attempt, so a
    /// failure showed only once the backoff had grown past the bound, and blinked out again.
    nonisolated static let answerGrace: Duration = .milliseconds(250)

    init(backoff: AutoRetryBackoff = .standard,
                quiet: Duration = QuietStatusGate.threshold,
                clock: any Clock<Duration> = ContinuousClock(),
                draw: @escaping () -> Double = { Double.random(in: 0...1) }) {
        self.backoff = backoff
        self.gate = QuietStatusGate(delay: quiet, clock: clock)
        self.clock = clock
        self.draw = draw
    }

    /// The attempt to run on each retry (the latest one wins).
    func setAttempt(_ perform: @escaping @MainActor () async -> Void) {
        self.perform = perform
    }

    /// The screen's load failed (true) or is fine or loading (false).
    func update(failing: Bool) {
        let was = self.failing
        self.failing = failing
        if failing {
            verdict?.cancel()
            verdict = nil
            gate.update(down: true)
            schedule(immediately: false)
        } else if !inFlight, was || verdict == nil {
            // The screen says so itself: fine or loading, with no attempt of this object running.
            recovered()
        }
    }

    /// The app is in the foreground (`scenePhase == .active`) or not.
    func update(foreground: Bool) {
        let returned = foreground && !self.foreground
        self.foreground = foreground
        if !foreground { stopLoop(cancelAttempt: true) } else if returned { schedule(immediately: true) }
    }

    /// The screen is on screen or not.
    func update(visible: Bool) {
        let returned = visible && !self.visible
        self.visible = visible
        if !visible { stopLoop(cancelAttempt: true) } else if returned { schedule(immediately: true) }
    }

    /// An attempt is running now (a return to the screen meanwhile starts none of its own).
    var isAttemptInFlight: Bool { inFlight }

    /// The person's Retry: one attempt now, whatever the backoff says. ``isRetryingNow`` is on
    /// until it answers. The attempt is this object's own, so the loading phase in between does
    /// not count as recovered and the failure on screen stays (its button spins).
    func retryNow() {
        guard failing, visible, foreground, !isRetryingNow else { return }
        isRetryingNow = true
        // An attempt already running is the one the person waits for.
        if !inFlight { schedule(immediately: true) }
    }

    private var canRun: Bool { failing && visible && foreground && !inFlight }

    private func schedule(immediately: Bool) {
        guard canRun, immediately || loop == nil else { return }
        loop?.cancel()
        let delay: Duration = immediately ? .zero : backoff.delay(beforeRetry: attempts, unit: draw())
        let clock = clock
        // An intentional, bounded backoff on the injected clock; leaving the screen or the
        // foreground cancels it.
        loop = Task { [weak self] in
            if delay > .zero {
                do { try await clock.sleep(for: delay) } catch { return }
            }
            guard let self, !Task.isCancelled, self.canRun else { return }
            await self.runAttempt()
        }
    }

    private func runAttempt() async {
        guard let perform else { return }
        inFlight = true
        attempts += 1
        attemptGeneration += 1
        let generation = attemptGeneration
        // Keep a handle so leaving the screen or backgrounding can cancel the read. The
        // generation guard below ignores a late answer from a non-cooperative backend.
        let task = Task { @MainActor in await perform() }
        attemptTask = task
        await task.value
        guard generation == attemptGeneration else { return }
        inFlight = false
        isRetryingNow = false
        attemptTask = nil
        loop = nil
        if failing { schedule(immediately: false) } else { awaitVerdict() }
    }

    /// The attempt returned while the screen still reads "loading": recovered, unless the screen
    /// says within ``answerGrace`` that it failed.
    private func awaitVerdict() {
        verdict?.cancel()
        let clock = clock
        verdict = Task { [weak self] in
            do { try await clock.sleep(for: Self.answerGrace) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.verdict = nil
            if !self.failing, !self.inFlight { self.recovered() }
        }
    }

    private func stopLoop(cancelAttempt: Bool = false) {
        loop?.cancel()
        loop = nil
        guard cancelAttempt else { return }
        attemptGeneration += 1
        attemptTask?.cancel()
        attemptTask = nil
        inFlight = false
        isRetryingNow = false
    }

    private func recovered() {
        stopLoop()
        verdict?.cancel()
        verdict = nil
        attempts = 0
        isRetryingNow = false
        gate.update(down: false)
    }
}

private struct AutoRetryModifier: ViewModifier {
    let retry: AutoRetry
    let failing: Bool
    let perform: @MainActor () async -> Void
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .onAppear {
                retry.setAttempt(perform)
                retry.update(visible: true)
            }
            .onDisappear { retry.update(visible: false) }
            .onChange(of: failing, initial: true) { _, now in
                retry.setAttempt(perform)
                retry.update(failing: now)
            }
            .onChange(of: scenePhase, initial: true) { _, phase in
                retry.update(foreground: phase == .active)
            }
    }
}

extension View {
    /// Retries `perform` on its own while `failing` (see ``AutoRetry``). Read
    /// ``AutoRetry/isQuietLineShown`` to show the failure after the quiet bound, with a Retry
    /// that calls ``AutoRetry/retryNow()``.
    func autoRetry(_ retry: AutoRetry, failing: Bool, perform: @escaping @MainActor () async -> Void) -> some View {
        modifier(AutoRetryModifier(retry: retry, failing: failing, perform: perform))
    }
}
