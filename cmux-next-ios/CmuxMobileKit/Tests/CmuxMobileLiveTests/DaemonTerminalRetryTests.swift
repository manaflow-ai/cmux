import CmuxMobileTerminal
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// Aziz, 2026-12-04: "why can't I connect to a terminal from my build rn". His tab said
/// "Connecting to <Mac>… · Retry" and a tap on Retry changed nothing. The link under it had
/// roamed to TURN and stopped carrying data: the attach's requests waited for replies that never
/// came (each until its 15 s deadline), and `reconnect()`, what Retry called, is a no-op while an
/// attach is in flight. Retry now drops the waiting attach, attaches at once and asks the link to
/// prove itself.
@MainActor @Suite struct DaemonTerminalRetryTests {
    /// Channels in the order the session opened them: the first on a link that answers nothing.
    final class Opens: @unchecked Sendable {
        private let lock = NSLock()
        private var opened = 0
        func next() -> Int { lock.withLock { opened += 1; return opened } }
        var count: Int { lock.withLock { opened } }
    }

    @Test(.timeLimit(.minutes(3))) func retryWhileTheAttachWaitsOnASilentLinkAttachesAtOnce() async throws {
        let daemon = FakeTerminalDaemon()
        let silent = MockMacLink { _, _ in [] }
        let live = MockMacLink { service, line in daemon.respond(service, line) }
        let opens = Opens()
        let session = DaemonTerminalSession.patient(surface: 7) {
            let link = opens.next() == 1 ? silent : live
            return DaemonClient(channel: try await link.openChannel(service: "daemon", args: [:]))
        }
        defer { session.stop() }
        // No retries after a failed attach: a Retry that did nothing would leave the silent link's
        // attach to its 15 s deadline, and that attach then fails for good (`.failed`) instead of
        // attaching after a backoff. "At once" is said by what happened, not by the wall clock,
        // which a loaded runner stretched past a 5 s bound (6.1 s on the kit's shared process).
        session.reattachBackoff = []
        var suspected = 0
        session.onLinkSuspect = { suspected += 1 }
        var states: [TerminalConnectionState] = []
        session.start { event in if case .connection(let state) = event { states.append(state) } }
        try await waitUntil { opens.count == 1 }
        // The attach waits on the silent link: no reply, no failure.
        try await Task.sleep(for: .milliseconds(300)) // test: a window for a reply or failure that must not come on a silent link; load only shortens it
        #expect(!session.isAttached)
        #expect(states.last == .connecting(mac: nil))

        session.retryNow()
        try await waitUntil("an attach or its failure") {
            if session.isAttached { return true }
            if case .failed = session.connectionState { return true }
            return false
        }
        #expect(session.isAttached, "Retry attached at once, on a link that answers, not after the silent link's 15 s deadline")
        #expect(!states.contains { if case .failed = $0 { true } else { false } }, "the silent link's attach was dropped by Retry, never timed out")
        #expect(opens.count == 2, "one new attach, on a channel of its own")
        #expect(suspected >= 1, "the link was asked to prove itself")
        #expect(daemon.recorded.filter { $0["cmd"] as? String == "attach-surface" }.count == 1)
        #expect(states.last == .attached)
    }

    /// Retry on an attached tab, or one whose attach already failed, keeps what it did before: nothing
    /// while attached, and a fresh attach after a failure.
    @Test(.timeLimit(.minutes(3))) func retryOnAnAttachedOrFailedTabKeepsItsBehaviour() async throws {
        let daemon = FakeTerminalDaemon()
        let link = MockMacLink { service, line in daemon.respond(service, line) }
        let opens = Opens()
        let session = DaemonTerminalSession.patient(surface: 7) {
            _ = opens.next()
            return DaemonClient(channel: try await link.openChannel(service: "daemon", args: [:]))
        }
        defer { session.stop() }
        session.reattachBackoff = []
        daemon.failNextAttaches = 1
        session.start { _ in }
        try await waitUntil { if case .failed = session.connectionState { true } else { false } }
        session.retryNow()
        try await waitUntil { session.isAttached }
        #expect(session.isAttached)
        let attached = opens.count
        session.retryNow()
        try await Task.sleep(for: .milliseconds(200)) // test: a window for a request that must not come; load only shortens it
        #expect(opens.count == attached, "an attached tab opens nothing on Retry")
    }
}
