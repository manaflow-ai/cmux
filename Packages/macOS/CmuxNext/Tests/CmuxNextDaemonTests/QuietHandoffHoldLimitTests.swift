import Foundation
import Testing
@testable import CmuxNextDaemon

/// A quiet handoff waits for the requests in flight to end, but it holds new requests behind them
/// only briefly. On 2026-12-06 a nightly's daemon handoff waited 14 minutes for a request that had
/// no deadline and held every new request meanwhile: no setting changed from the Settings page
/// (its writes are `settings.edit` on this connection), while `cmux settings set` still did.
@Suite(.timeLimit(.minutes(1)))
struct QuietHandoffHoldLimitTests {
    private struct Unanswered: DaemonRequest {
        typealias Response = EmptyResponse
        static let command = "test-unanswered"
    }

    @Test func aSettingsWriteIsNotHeldBehindARequestThatNeverEnds() async throws {
        let connection = DaemonConnection(
            endpoint: DaemonEndpoint(socketPath: "/tmp/cmux-quiet-hold-\(UUID().uuidString).sock",
                                     bridge: DaemonBridge.fakePython(["-c", Self.script])),
            configuration: .init(requiredCapabilities: [], terminalEnvironment: nil))
        try await connection.start()
        defer { Task { await connection.close() } }

        // A request in flight the daemon never answers (a terminal start, an app run on a dead relay).
        let stuck = Task { try? await connection.request(Unanswered(), timeout: nil) }
        #expect(await Self.eventually { await connection.inFlight == 1 })

        // A version handoff starts: it waits for quiet, so it does not run yet.
        let ran = HandoffRan()
        let handoff = Task { await connection.quietHandoff { await ran.mark(); return false } }
        #expect(await Self.eventually { await connection.handoffHold != nil })

        // The Settings page's write still reaches the running daemon, after at most the hold limit.
        let started = ContinuousClock.now
        let applied = try await SettingsFileClient(connection: connection)
            .edit([.object(["op": .string("set"), "path": .array([.string("appearance"), .string("accent")]), "value": .string("blue")])], file: "/tmp/cmux-next.json",
                  idempotencyKey: UUID().uuidString)
        #expect(applied == [0])
        #expect(ContinuousClock.now - started < DaemonConnection.handoffQuietHoldLimit + .seconds(10))
        #expect(await ran.value == false, "the handoff ran with a request still in flight")

        stuck.cancel()
        handoff.cancel()
    }

    private actor HandoffRan {
        var value = false
        func mark() { value = true }
    }

    private static func eventually(_ check: @Sendable () async -> Bool) async -> Bool {
        for _ in 0..<200 {
            if await check() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    private static let script = #"""
    import json, sys
    print('{"ok":true}', file=sys.stderr, flush=True)
    for line in sys.stdin:
        frame = json.loads(line)
        if frame.get('protocol') == 'cmux.protocol/2':
            if frame.get('operation') == 'settings.edit':
                print(json.dumps({'id': frame['id'], 'ok': True, 'result': {'value': {'applied': [0]}}}), flush=True)
            continue
        command = frame.get('cmd')
        if command == 'test-unanswered':
            continue
        result = {}
        if command == 'identify':
            result = {'app': 'cmux-tui', 'protocol': 12, 'generation': 'test-boot', 'capabilities': []}
        print(json.dumps({'id': frame.get('id'), 'ok': True, 'data': result}), flush=True)
    """#
}
