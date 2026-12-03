import Foundation
import Testing
@testable import CmuxNextDaemon

/// cmux20-bench idle trace, 2026-12-02: with nothing to do, the app asked its cmux-tui daemon `identify`
/// every ~10.3 s (the main connection's 15 s heartbeat, run up to 5 s early on another wake). Each ask woke the
/// app's reader thread and the daemon's `mux-conn` and `mux-line-out` threads. A local daemon that exits closes
/// its socket (EOF ends the connection), so the ask matters only while a request waits on a reply (an owner that
/// is stopped or wedged): an idle local connection asks nothing, and a request in flight is watched.
@Suite(.timeLimit(.minutes(1))) struct HeartbeatIdleTests {
    @Test func anIdleLocalConnectionAsksNothing() async throws {
        let daemon = try SlowDaemon()
        defer { daemon.stop() }
        daemon.answerEverything()
        let transport = try LineTransport(path: daemon.path)
        defer { transport.close() }
        transport.start(onEvent: { _, _, _ in }, onClose: { _ in })
        let heartbeat = ConnectionHeartbeat()
        heartbeat.start(transport, every: .milliseconds(40), misses: 2)
        defer { heartbeat.stop() }

        // 15 intervals with nothing to do.
        try await Task.sleep(for: .milliseconds(600))
        #expect(daemon.identifyAskCount == 0, "an idle local connection asked `identify` \(daemon.identifyAskCount) times in 15 intervals")

        // One answered request; after it the connection is idle again and asks nothing more (the ask that its
        // wait armed may still go out once).
        _ = try await transport.request(cmd: "list-workspaces", timeout: nil) { id in
            Data(#"{"id":\#(id),"cmd":"list-workspaces"}"#.utf8)
        }
        try await Task.sleep(for: .milliseconds(200))
        let settled = daemon.identifyAskCount
        try await Task.sleep(for: .milliseconds(600))
        #expect(daemon.identifyAskCount == settled, "the connection kept asking after its request was answered (\(settled) → \(daemon.identifyAskCount))")
        #expect(heartbeat.answering)
    }

    /// A request in flight to a daemon that answers nothing: the heartbeat asks while it waits and says the daemon
    /// does not answer, as before.
    @Test func aRequestInFlightIsWatched() async throws {
        let daemon = try SlowDaemon()
        defer { daemon.stop() }
        let transport = try LineTransport(path: daemon.path)
        defer { transport.close() }
        transport.start(onEvent: { _, _, _ in }, onClose: { _ in })
        let heartbeat = ConnectionHeartbeat()
        heartbeat.start(transport, every: .milliseconds(40), misses: 2)
        defer { heartbeat.stop() }

        let create = Task {
            try await transport.request(cmd: "create-workspace", timeout: nil) { id in
                Data(#"{"id":\#(id),"cmd":"create-workspace"}"#.utf8)
            }
        }
        #expect(await daemon.waitForAsks(3) == .asked, "a request in flight to a silent daemon was not watched")
        #expect(!heartbeat.answering)
        daemon.answerEverything()
        _ = await create.result
    }
}
