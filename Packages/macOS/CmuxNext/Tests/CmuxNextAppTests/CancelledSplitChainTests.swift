import CmuxNextCompat
import CmuxNextControl
@testable import CmuxNextDaemon
@testable import CmuxNextDaemonService
import Foundation
import Testing

/// Regression test for rapid chained optimistic splits cancelled before the daemon replies
/// (Split×3 -> Cmd+W×3): cancelled children must exit with `PaneSplitCancelled` without sending
/// doomed split RPCs or throwing `PendingPaneNotCreated`, while a genuine non-cancelled parent
/// failure must still surface `PendingPaneNotCreated`.
@MainActor @Suite(.serialized, .timeLimit(.minutes(2)))
struct CancelledSplitChainTests {
    private struct RecordedSplits: DaemonRequest {
        typealias Response = JSONValue
        static let command = "test-splits"
    }

    private struct WaitForSplit: DaemonRequest {
        typealias Response = JSONValue
        static let command = "test-wait-for-split"
    }

    private struct ReleaseHeld: DaemonRequest {
        typealias Response = JSONValue
        static let command = "test-release"
    }

    private static let script = #"""
    import json, sys
    mode = sys.argv[1]
    print('{"ok":true}', file=sys.stderr, flush=True)
    splits, held, waiters = [], [], []
    caps = ['terminal-placement-env-v1', 'terminal-env-v1', 'split-client-keys-v1', 'split-before-v1', 'batch-close-v1', 'close-reason-v1']
    def reply(frame, data):
        print(json.dumps({'id': frame.get('id'), 'ok': True, 'data': data}), flush=True)
    def fail(frame, msg):
        print(json.dumps({'id': frame.get('id'), 'ok': False, 'error': msg}), flush=True)
    for line in sys.stdin:
        frame = json.loads(line)
        cmd = frame.get('cmd')
        if cmd == 'identify':
            reply(frame, {'app': 'cmux-tui', 'protocol': 12, 'generation': 'cancel-split-chain', 'capabilities': caps})
        elif cmd == 'list-workspaces':
            reply(frame, {
                'workspace_revision': 1,
                'workspaces': [{
                    'id': 1, 'key': '00000000-0000-4000-8000-000000000001', 'name': 'W1',
                    'screens': [{
                        'id': 2, 'name': 'Main', 'active': True, 'active_pane': 3,
                        'layout': {'type': 'leaf', 'pane': 3},
                        'panes': [{'id': 3, 'active_tab': 4, 'tabs': [{'surface': 4, 'kind': 'pty', 'title': 'zsh'}]}]
                    }]
                }]
            })
        elif cmd == 'split':
            splits.append(frame)
            for waiter in waiters:
                reply(waiter, {'count': len(splits)})
            waiters.clear()
            if mode == 'hold_first' and len(splits) == 1:
                held.append(frame)
                continue
            if mode == 'fail_first' and len(splits) == 1:
                fail(frame, 'simulated split failure')
                continue
            reply(frame, {'surface': 10 + len(splits), 'pane_id': frame.get('pane_id'), 'terminal_id': frame.get('terminal_id')})
        elif cmd == 'test-wait-for-split':
            if splits:
                reply(frame, {'count': len(splits)})
            else:
                waiters.append(frame)
        elif cmd == 'test-release':
            for earlier in held:
                reply(earlier, {'surface': 10, 'pane_id': earlier.get('pane_id'), 'terminal_id': earlier.get('terminal_id')})
            held.clear()
            reply(frame, {'released': True})
        elif cmd == 'test-splits':
            reply(frame, {'count': len(splits), 'splits': splits})
        else:
            reply(frame, {})
    """#

    private func makeService(mode: String) async throws -> DaemonService {
        let bridge = DaemonBridge.fakePython(["-c", Self.script, mode])
        let connection = DaemonConnection(
            endpoint: .init(socketPath: "/tmp/cmux-cancel-split-\(UUID().uuidString).sock", bridge: bridge),
            configuration: .init(requiredCapabilities: [], terminalEnvironment: nil))
        let identity = try await connection.start()
        let service = DaemonService()
        service.start(first: { .success((connection, identity)) }, makeConnection: { connection })
        try await ControlDeadline.shared.run(method: "cancel split initial snapshot", deadline: .now + .seconds(10)) { @MainActor in
            for await ready in ObservationStream({
                service.connection != nil && service.store.isLoaded && service.store.pane(PaneID(rawValue: 3)) != nil
            }) where ready { return }
            throw CancellationError()
        }
        return service
    }

    @Test func rapidSplitChainCancelledBeforeReplyProducesNoFalseFailureAndNoDoomedSplits() async throws {
        let daemon = try await makeService(mode: "hold_first")
        defer { daemon.shutdownConnection() }

        let rootPane = PaneID(rawValue: 3)
        let p1 = ProvisionalPane()
        let p2 = ProvisionalPane()
        let p3 = ProvisionalPane()

        // Split×3 in a single synchronous turn: P1 on root, P2 on P1, P3 on P2.
        let send1 = PaneSplitCommand(pane: rootPane, direction: .down, options: SpawnOptions(), swapTowards: nil)
            .intendNow(on: daemon, provisional: p1)
        let send2 = PaneSplitCommand(pane: p1.handle, direction: .down, options: SpawnOptions(), swapTowards: nil)
            .intendNow(on: daemon, provisional: p2)
        let send3 = PaneSplitCommand(pane: p2.handle, direction: .down, options: SpawnOptions(), swapTowards: nil)
            .intendNow(on: daemon, provisional: p3)

        let t1 = Task { @MainActor in try await send1() }
        let t2 = Task { @MainActor in try await send2() }
        let t3 = Task { @MainActor in try await send3() }

        // Wait deterministically on the wire until P1's split RPC has reached the fake daemon and is held.
        let arrived = try await daemon.connection?.request(WaitForSplit())
        #expect(arrived?["count"]?.doubleValue == 1, "first split RPC did not reach fake daemon before cancel")

        // User immediately presses Cmd+W×3 to cancel P3, P2, P1 before P1's daemon reply returns.
        #expect(daemon.cancelCreation(pane: p3.handle))
        #expect(daemon.cancelCreation(pane: p2.handle))
        #expect(daemon.cancelCreation(pane: p1.handle))

        // Unblock P1's held RPC on the fake daemon so all three tasks can finish.
        _ = try await daemon.connection?.request(ReleaseHeld())

        for (label, task) in [("split1", t1), ("split2", t2), ("split3", t3)] {
            do {
                _ = try await task.value
                Issue.record("\(label) unexpectedly succeeded after cancellation")
            } catch is PaneSplitCancelled {
                // Expected: silent cancellation, never PendingPaneNotCreated.
            } catch {
                Issue.record("\(label) threw \(type(of: error)): \(error) instead of PaneSplitCancelled")
            }
        }

        let recorded = try await daemon.connection?.request(RecordedSplits())
        #expect(recorded?["count"]?.doubleValue == 1, "cancelled child splits P2/P3 must never send doomed split RPCs")
        #expect(daemon.store.mirrorViolations.isEmpty)
    }

    @Test func uncancelledChildStillSurfacesPendingPaneNotCreatedWhenParentFails() async throws {
        let daemon = try await makeService(mode: "fail_first")
        defer { daemon.shutdownConnection() }

        let rootPane = PaneID(rawValue: 3)
        let p1 = ProvisionalPane()
        let p2 = ProvisionalPane()

        let send1 = PaneSplitCommand(pane: rootPane, direction: .down, options: SpawnOptions(), swapTowards: nil)
            .intendNow(on: daemon, provisional: p1)
        let send2 = PaneSplitCommand(pane: p1.handle, direction: .down, options: SpawnOptions(), swapTowards: nil)
            .intendNow(on: daemon, provisional: p2)

        let t1 = Task { @MainActor in try await send1() }
        let t2 = Task { @MainActor in try await send2() }

        // Parent fails with daemon refusal.
        await #expect(throws: (any Error).self) { _ = try await t1.value }

        // Uncancelled child P2 must still surface PendingPaneNotCreated (never silently swallowed).
        do {
            _ = try await t2.value
            Issue.record("child split unexpectedly succeeded when parent failed")
        } catch is PendingPaneNotCreated {
            // Expected genuine refusal error.
        } catch {
            Issue.record("expected PendingPaneNotCreated, got \(type(of: error)): \(error)")
        }
    }
}
