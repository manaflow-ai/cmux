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

    private static func makeConnection() -> DaemonConnection {
        DaemonConnection(
            endpoint: DaemonEndpoint(socketPath: "/tmp/cmux-quiet-hold-\(UUID().uuidString).sock",
                                     bridge: DaemonBridge.fakePython(["-c", Self.script])),
            configuration: .init(requiredCapabilities: [], terminalEnvironment: nil))
    }

    @Test func syncReadsTheSubscribedTransportWhileAnUpdateHandoffIsSuspended() async throws {
        let connection = Self.makeConnection()
        try await connection.start()
        let expected = await connection.eventSequence()
        let (gate, release) = AsyncStream<Void>.makeStream()
        let entered = HandoffRan()
        let handoff = Task {
            await connection.quietHandoff {
                await entered.mark()
                for await _ in gate { break }
                return false
            }
        }
        #expect(await Self.eventually { await entered.value })
        let answered = HandoffRan()
        let barrier = Task {
            let sequence = try await connection.syncBarrierSequence()
            await answered.mark()
            return sequence
        }
        let beforeRelease = await Self.eventually { await answered.value }
        release.finish()
        _ = await handoff.value
        #expect(beforeRelease, "sync queued behind the updater's unresolved handoff")
        #expect(try await barrier.value == expected)
        #expect(expected != nil)
        await connection.close()
    }

    @Test func aStaleGenerationCannotHoldTheSuccessorsConnection() async throws {
        let connection = Self.makeConnection()
        var old = try await connection.start()
        old.generation = "prior-boot"
        let launcher = DaemonLauncher(configuration: .init(binary: URL(fileURLWithPath: "/unused"),
                                                          session: old.session, binaryIsBundled: true), environment: { [:] })
        #expect(await launcher.handOffForUpdate(identity: old, using: connection) == false)
        #expect(launcher.handoff.exiting == nil)
        #expect(await connection.handoffHold == nil)
        #expect(try await connection.syncBarrierSequence() != nil)
        await connection.close()
    }

    @Test func aSecondCopyCannotReplaceTheRunningDaemon() async throws {
        let connection = Self.makeConnection()
        let owner = try await connection.start()
        var configuration = DaemonLauncher.Configuration(binary: URL(fileURLWithPath: "/unused"),
                                                         session: owner.session, binaryIsBundled: true)
        configuration.attachOnly = true
        let launcher = DaemonLauncher(configuration: configuration, environment: { [:] })
        #expect(!launcher.handoff.reserve(bundled: "other-build"))
        #expect(await launcher.handOffForUpdate(identity: owner, using: connection) == false)
        await #expect(throws: DaemonLauncher.ReplaceRefusal.self) { try await launcher.replaceUnresponsive() }
        #expect(launcher.handoff.exiting == nil)
        #expect(try await connection.syncBarrierSequence() != nil)
        await connection.close()
    }

    @Test func aSettingsWriteIsNotHeldBehindARequestThatNeverEnds() async throws {
        let connection = Self.makeConnection()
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
