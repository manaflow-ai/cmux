import CmuxNextCompat
import Foundation
import Testing
@testable import CmuxNextDaemon

/// A connect's resync reads the tree, then the agents (`list-agents`). The store reset its retry backoff once the tree
/// landed, before the agents read (887b84df, Lawrence Chen, 2026-09-30), so a daemon whose `list-agents` failed got a
/// new resync (three requests) every ~100 ms for as long as the connection lasted. Since a request's deadline is silence
/// on its connection (ce8b05d5, Leo, 2026-11-24, #55009) that storm also kept a stuck request from ever timing out
/// (PlacementWriteOrderTests' unanswered placement). A failed agents read is a failed resync: its retries back off.
@Suite(.timeLimit(.minutes(1))) struct ResyncAgentsBackoffTests {
    /// Serves the handshake and an empty tree; refuses `list-agents`.
    private static let script = #"""
    import json, sys
    print('{"ok":true}', file=sys.stderr, flush=True)  # the bridge's dial answer
    for line in sys.stdin:
        frame = json.loads(line)
        cmd, data = frame.get('cmd'), {}
        if cmd == 'identify':
            data = {'app': 'cmux-tui', 'protocol': 12, 'generation': 'resync-agents-test', 'capabilities': []}
        elif cmd == 'list-workspaces':
            data = {'workspace_revision': 1, 'workspaces': [{'id': 1, 'key': 'w1', 'name': 'one', 'screens': []}]}
        elif cmd == 'list-agents':
            print(json.dumps({'id': frame.get('id'), 'ok': False, 'error': 'agents unavailable'}), flush=True)
            continue
        print(json.dumps({'id': frame.get('id'), 'ok': True, 'data': data}), flush=True)
    """#

    /// A clock whose sleeps return at once; each sleep's length goes to ``waits``.
    final class RecordingClock: Clock, @unchecked Sendable {
        struct Instant: InstantProtocol {
            var offset: Duration
            func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
            func duration(to other: Instant) -> Duration { other.offset - offset }
            static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
        }

        private let elapsed = Mutex<Duration>(.zero)
        let (waits, recorder) = AsyncStream<Duration>.makeStream()
        var now: Instant { Instant(offset: elapsed.withLock { $0 }) }
        var minimumResolution: Duration { .zero }

        func sleep(until deadline: Instant, tolerance: Duration?) async throws {
            let wait = elapsed.withLock { elapsed -> Duration in
                let wait = deadline.offset - elapsed
                elapsed += max(wait, .zero)
                return wait
            }
            recorder.yield(wait)
            try Task.checkCancellation()
        }
    }

    @MainActor @Test func aFailingAgentsReadBacksOffItsResyncs() async throws {
        let bridge = DaemonBridge(executable: "/usr/bin/python3", arguments: ["-u", "-c", Self.script])
        let connection = DaemonConnection(
            endpoint: .init(socketPath: "/tmp/cmux-resync-agents-\(UUID().uuidString.prefix(8)).sock", bridge: bridge),
            configuration: .init(requiredCapabilities: [], requestTimeout: .seconds(5), spawnTimeout: .seconds(5), terminalEnvironment: nil))
        let store = DaemonStore()
        let clock = RecordingClock()
        store.resyncClock = clock
        _ = try await connection.start()
        let run = Task { await store.run(connection: connection) }
        defer { run.cancel() }
        // The first three retry waits, or what came within ten seconds.
        let waits = await withTaskGroup(of: [Duration]?.self) { group in
            group.addTask {
                var seen: [Duration] = []
                for await wait in clock.waits {
                    seen.append(wait)
                    if seen.count == 3 { break }
                }
                return seen
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(10))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? []
        }
        await connection.close()

        #expect(waits.count == 3, "the failed agents read was not retried: \(waits)")
        // The resync policy's backoff: 100 ms, then doubling, each within 20 % jitter.
        #expect((waits.last ?? .zero) > .milliseconds(250), "a failed agents read retried at once each time: \(waits)")
    }
}
