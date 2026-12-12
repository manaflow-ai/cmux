import CmuxNextCompat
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
/// the `overflow` (whose resync then reads a tree the new stream already follows); repeats are spaced
/// (``ResubscribePolicy``), and a refused subscribe drops the socket so the reconnect subscribes.
@Suite(.timeLimit(.minutes(1))) struct SubscriptionOverflowTests {
    private struct TriggerOverflow: DaemonRequest {
        typealias Response = JSONValue
        static let command = "test-overflow"
    }

    private struct Subscribes: DaemonRequest {
        typealias Response = JSONValue
        static let command = "test-subscribes"
    }

    private struct ProcessID: DaemonRequest {
        typealias Response = JSONValue
        static let command = "test-pid"
    }

    /// Serves the handshake, one process per connection. `test-overflow` ends the subscription as the
    /// daemon does (an `overflow` line, then no event until the next `subscribe`); a later `subscribe`
    /// gets a `tree-changed`. With `refuse`, a `subscribe` after the handshake's is refused.
    private static let script = #"""
    import json, os, sys
    print('{"ok":true}', file=sys.stderr, flush=True)  # the bridge's dial answer
    refuse = sys.argv[1] == 'refuse'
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
            if refuse and subscribes > 1:
                say({'id': frame.get('id'), 'ok': False, 'error': 'refused for the test'})
                continue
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
        elif cmd == 'test-pid':
            say({'id': frame.get('id'), 'ok': True, 'data': os.getpid()})
        else:
            say({'id': frame.get('id'), 'ok': True, 'data': {}})
    """#

    /// The connection's events by name, with when they came, read in the background.
    private final class EventLog: Sendable {
        private final class Seen: Sendable {
            let events = Mutex<[(name: String, at: ContinuousClock.Instant)]>([])
        }

        private let box = Seen()
        private let reader: Task<Void, Never>

        init(_ connection: DaemonConnection) {
            let box = box
            reader = Task {
                do {
                    for try await envelope in connection.events {
                        let name: String? = switch envelope.event {
                        case .overflow: "overflow"
                        case .treeChanged: "tree-changed"
                        case .connected: "connected"
                        case .disconnected: "disconnected"
                        default: nil
                        }
                        if let name { box.events.withLock { $0.append((name, .now)) } }
                    }
                } catch {}
            }
        }

        deinit { reader.cancel() }

        var names: [String] { box.events.withLock { $0.map(\.name) } }

        /// Waits (at most 10 s) until `count` events named `name` came; the last one's time, nil if they did not.
        func wait(for name: String, count: Int) async -> ContinuousClock.Instant? {
            let deadline = ContinuousClock.now + .seconds(10)
            while ContinuousClock.now < deadline {
                let matches = box.events.withLock { $0.filter { $0.name == name } }
                if matches.count >= count { return matches[count - 1].at }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return nil
        }
    }

    private static func connection(_ mode: String, resubscribe: ResubscribePolicy = .standard) -> DaemonConnection {
        let bridge = DaemonBridge(executable: "/usr/bin/python3", arguments: ["-u", "-c", script, mode])
        var configuration = DaemonConnectionConfiguration(requiredCapabilities: [], requestTimeout: .seconds(5),
                                                          spawnTimeout: .seconds(5), terminalEnvironment: nil)
        configuration.resubscribe = resubscribe
        return DaemonConnection(endpoint: .init(socketPath: "/tmp/cmux-overflow-\(UUID().uuidString.prefix(8)).sock", bridge: bridge),
                                configuration: configuration)
    }

    @Test func theConnectionSubscribesAgainWhenTheDaemonEndsTheSubscription() async throws {
        let connection = Self.connection("accept")
        let log = EventLog(connection)
        do {
            _ = try await connection.start()
            _ = try await connection.request(TriggerOverflow())
            let changed = await log.wait(for: "tree-changed", count: 1)
            #expect(changed != nil, "no event reached the app after the daemon ended its subscription (saw \(log.names))")
            #expect(log.names.filter { $0 != "connected" } == ["overflow", "tree-changed"],
                    "the overflow marker must reach the store before the new subscription's events (saw \(log.names))")
            #expect(try await connection.request(Subscribes()) == .number(2), "the connection did not subscribe again after overflow")
            await connection.close()
        } catch {
            await connection.close()
            throw error
        }
    }

    /// A subscribe is followed by a full resync, which can make a slow app fall behind again: repeats
    /// wait `initial`, then double, so a persistently slow app is a little stale, never a storm.
    @Test func repeatedOverflowsSpaceTheirSubscribes() async throws {
        let policy = ResubscribePolicy(initial: .milliseconds(400), maximum: .milliseconds(800), quiet: .seconds(60))
        let connection = Self.connection("accept", resubscribe: policy)
        let log = EventLog(connection)
        do {
            _ = try await connection.start()
            var waits: [Duration] = []
            for round in 1...3 {
                let asked = ContinuousClock.now
                _ = try await connection.request(TriggerOverflow())
                let changed = try #require(await log.wait(for: "tree-changed", count: round), "round \(round): no event after overflow")
                waits.append(changed - asked)
            }
            #expect(waits[1] >= .milliseconds(400), "the second overflow in a row subscribed again without waiting (\(waits))")
            #expect(waits[2] >= .milliseconds(800), "the spacing did not grow (\(waits))")
            #expect(try await connection.request(Subscribes()) == .number(4), "one subscribe per overflow, plus the handshake's")
            await connection.close()
        } catch {
            await connection.close()
            throw error
        }
    }

    @Test func thePacerWaitsOnlyForOverflowsInARow() {
        var pacer = ResubscribePacer(ResubscribePolicy(initial: .seconds(1), maximum: .seconds(4), quiet: .seconds(60)))
        let start = ContinuousClock.now
        let waits = [0, 5, 10, 20, 30, 200, 205].map { pacer.next(at: start + .seconds($0)) }
        #expect(waits == [.zero, .seconds(1), .seconds(2), .seconds(4), .seconds(4), .zero, .seconds(1)])
    }

    /// A subscribe the daemon refuses (or that times out) on a socket it keeps open left the app deaf:
    /// the connection drops the socket instead, and the reconnect subscribes in its handshake.
    @Test func aRefusedSubscribeReconnects() async throws {
        let connection = Self.connection("refuse")
        let log = EventLog(connection)
        do {
            _ = try await connection.start()
            let first = try await connection.request(ProcessID())
            _ = try await connection.request(TriggerOverflow())
            #expect(await log.wait(for: "connected", count: 2) != nil, "the connection stayed on a socket with no subscription (saw \(log.names))")
            let second = try await connection.request(ProcessID())
            #expect(second != first, "the requests still went to the deaf connection")
            #expect(try await connection.request(Subscribes()) == .number(1), "the new connection subscribed in its handshake")
            #expect(!log.names.contains("overflow"), "the refused connection's overflow reached the store after its reconnect")
            await connection.close()
        } catch {
            await connection.close()
            throw error
        }
    }
}
