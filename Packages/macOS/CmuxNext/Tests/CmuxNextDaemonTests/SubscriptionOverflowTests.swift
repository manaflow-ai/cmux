import Foundation
import Testing
@testable import CmuxNextDaemon

/// NIGHTLY 1.0.0-nightly.4774391154401: with ~1,450 workspaces the daemon ended the app's event
/// subscription at launch (`overflow`: the client fell behind its 4,096-event mailbox) and kept the
/// socket open. The app resynced once and never subscribed again, so it heard no event for the rest
/// of the session while every request still answered: workspaces the daemon closed stayed in their
/// windows, deleting them did nothing, and splits and new tabs on them failed with "did not apply".
///
/// The connection subscribes again when the daemon ends the subscription, before the store hears of
/// the `overflow` (whose resync then reads a tree the new stream already follows).
@Suite(.timeLimit(.minutes(1))) struct SubscriptionOverflowTests {
    private struct TriggerOverflow: DaemonRequest {
        typealias Response = JSONValue
        static let command = "test-overflow"
    }

    private struct Subscribes: DaemonRequest {
        typealias Response = JSONValue
        static let command = "test-subscribes"
    }

    /// Serves the handshake. `test-overflow` ends the subscription as the daemon does (an `overflow`
    /// line, then no event until the next `subscribe`); a later `subscribe` gets a `tree-changed`.
    private static let script = #"""
    import json, sys
    print('{"ok":true}', file=sys.stderr, flush=True)  # the bridge's dial answer
    subscribes = 0
    subscribed = False
    def say(value):
        print(json.dumps(value), flush=True)
    for line in sys.stdin:
        frame = json.loads(line)
        cmd = frame.get('cmd')
        if cmd == 'identify':
            say({'id': frame.get('id'), 'ok': True,
                 'data': {'app': 'cmux-tui', 'protocol': 12, 'generation': 'overflow-test', 'capabilities': []}})
        elif cmd == 'subscribe':
            subscribes += 1
            say({'id': frame.get('id'), 'ok': True, 'data': {}})
            if subscribed is False and subscribes > 1:
                say({'event': 'tree-changed'})
            subscribed = True
        elif cmd == 'test-overflow':
            subscribed = False
            say({'event': 'overflow', 'error': 'subscriber fell behind; resubscribe to continue receiving events'})
            say({'id': frame.get('id'), 'ok': True, 'data': {}})
        elif cmd == 'test-subscribes':
            say({'id': frame.get('id'), 'ok': True, 'data': subscribes})
        else:
            say({'id': frame.get('id'), 'ok': True, 'data': {}})
    """#

    @Test func theConnectionSubscribesAgainWhenTheDaemonEndsTheSubscription() async throws {
        let bridge = DaemonBridge(executable: "/usr/bin/python3", arguments: ["-u", "-c", Self.script])
        let connection = DaemonConnection(
            endpoint: .init(socketPath: "/tmp/cmux-overflow-\(UUID().uuidString.prefix(8)).sock", bridge: bridge),
            configuration: .init(requiredCapabilities: [], requestTimeout: .seconds(5), spawnTimeout: .seconds(5),
                                 terminalEnvironment: nil))
        do {
            _ = try await connection.start()
            _ = try await connection.request(TriggerOverflow())
            // The overflow marker, then the first event of the new subscription; nil after 10 s.
            let seen = try await withThrowingTaskGroup(of: [String]?.self) { group in
                group.addTask {
                    var names: [String] = []
                    for try await envelope in connection.events {
                        switch envelope.event {
                        case .overflow: names.append("overflow")
                        case .treeChanged: names.append("tree-changed"); return names
                        default: continue
                        }
                    }
                    return names
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(10))
                    return nil
                }
                let first = try await group.next() ?? nil
                group.cancelAll()
                return first
            }
            #expect(seen == ["overflow", "tree-changed"],
                    "no event reached the app after the daemon ended its subscription (saw \(String(describing: seen)))")
            let subscribes = try await connection.request(Subscribes())
            #expect(subscribes == .number(2), "the connection did not subscribe again after overflow (\(subscribes))")
            await connection.close()
        } catch {
            await connection.close()
            throw error
        }
    }
}
