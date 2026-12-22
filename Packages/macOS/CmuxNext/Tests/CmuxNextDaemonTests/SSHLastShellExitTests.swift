import Foundation
import Testing
@testable import CmuxNextDaemon

/// Feedback ssh-last-exit (cmux Next 2.0.0, 2026-12-21): `exit` in the only shell of an SSH
/// workspace left the Mac a workspace that took no input, could not be closed, and whose
/// Restart failed every time; the machine's daemon had no tab and no workspace left. A machine's
/// daemon has no home workspace, so its last shell's exit empties it: it closes the workspace and
/// says `tree-changed`, then `empty`, and its event mailbox dropped every pending event but the
/// exit on `empty` (cmux-tui-core `event_bus.rs`). The Mac read `empty` as an unknown event, so
/// all it saw was `surface-exited`: it kept the workspace with a dead tab, and each command for it
/// failed on "unknown surface" / "unknown workspace" with nothing to bring the mirror up to date.
///
/// Socket boundary: a scripted daemon on the real JSON-lines transport that sends the stream the
/// daemon sent (`surface-exited` then `empty`, no `tree-changed`), and answers the commands that
/// name the closed workspace and tab the way cmux-tui does.
@MainActor @Suite(.timeLimit(.minutes(1)))
struct SSHLastShellExitTests {
    private struct Exit: DaemonRequest {
        typealias Response = EmptyResponse
        static let command = "test-exit"
    }

    /// The daemon loses the tab's runtime but keeps the tab in its tree: Restart is refused with
    /// "unknown surface" for a tab the tree still lists.
    private struct LoseRuntime: DaemonRequest {
        typealias Response = EmptyResponse
        static let command = "test-lose-runtime"
    }

    private struct Reads: DaemonRequest {
        typealias Response = JSONValue
        static let command = "test-reads"
    }

    /// argv: the workspace key, its tab's surface, and what the stream says after the exit:
    /// `empty` (the daemon before the fix: no `tree-changed`), or `lost` (only `surface-exited`
    /// came: every later word of the close was missed).
    private static let script = #"""
    import json, sys, threading
    print('{"ok":true}', file=sys.stderr, flush=True)
    key, surface, after = sys.argv[1], int(sys.argv[2]), sys.argv[3]
    lock = threading.Lock()
    exited = False
    runtime_lost = False
    reads = 0
    def write(value):
        with lock:
            print(json.dumps(value), flush=True)
    def reply(frame, data):
        write({'id': frame.get('id'), 'ok': True, 'data': data})
    def refuse(frame, error):
        write({'id': frame.get('id'), 'ok': False, 'error': error})
    def tree():
        if exited:
            return {'workspace_revision': 2, 'workspaces': []}
        return {'workspace_revision': 1, 'workspaces': [{
            'id': 1, 'key': key, 'name': 'ssh',
            'screens': [{'id': 2, 'active': True, 'active_pane': 3, 'layout': {'type': 'leaf', 'pane': 3},
                         'panes': [{'id': 3, 'tabs': [{'surface': surface, 'title': 'sh'}]}]}]}]}
    for line in sys.stdin:
        frame = json.loads(line)
        command = frame.get('cmd')
        if command == 'identify':
            reply(frame, {'app': 'cmux-tui', 'protocol': 12, 'generation': 'ssh-last-exit', 'session': 'ssh-machine',
                          'capabilities': ['tab-restart-v1']})
        elif command == 'list-workspaces':
            reads += 1
            reply(frame, tree())
        elif command == 'test-reads':
            reply(frame, {'reads': reads})
        elif command == 'test-lose-runtime':
            runtime_lost = True
            reply(frame, {})
        elif runtime_lost and command == 'restart-tab':
            refuse(frame, f'unknown surface {surface}')
        elif command == 'list-agents':
            reply(frame, {'agents': []})
        elif command == 'test-exit':
            exited = True
            reply(frame, {})
            write({'event': 'surface-exited', 'surface': surface,
                   'end': {'kind': 'process_ended', 'outcome': {'kind': 'exit', 'code': 0}}})
            if after == 'empty':
                write({'event': 'empty'})
        elif exited and command == 'restart-tab':
            # A tab ref, as cmux-tui answers it: the tab went with its workspace.
            refuse(frame, f"unknown tab {frame.get('surface', frame.get('tab'))}")
        elif exited and frame.get('surface') == surface:
            # close-surface: the tab went with its workspace.
            refuse(frame, f'unknown surface {surface}')
        elif exited and command == 'close-workspace':
            refuse(frame, f'unknown workspace {key}')
        else:
            reply(frame, {})
    """#

    private static func connection(key: String, surface: Int, after: String) -> DaemonConnection {
        let bridge = DaemonBridge.fakePython(["-c", Self.script, key, String(surface), after])
        return DaemonConnection(
            endpoint: .init(socketPath: "/tmp/cmux-ssh-last-exit-\(UUID().uuidString).sock", bridge: bridge),
            configuration: .init(requiredCapabilities: [], terminalEnvironment: nil))
    }

    /// Runs `store` on a new scripted daemon whose one workspace is `key` until `body` returns.
    private static func connected(_ store: DaemonStore, key: String, surface: Int, after: String,
                                  _ body: (DaemonConnection) async throws -> Void) async throws {
        let connection = connection(key: key, surface: surface, after: after)
        let running = Task { await store.run(connection: connection) }
        do {
            try await connection.start()
            try await store.waitUntil("the workspace is listed") { store.workspace(id: key)?.allTabs.count == 1 }
            try await body(connection)
        } catch {
            await connection.closeAndWait()
            await running.value
            throw error
        }
        await connection.closeAndWait()
        await running.value
    }

    private static let first = "00000000-0000-4000-8000-00000000a001"
    private static let second = "00000000-0000-4000-8000-00000000a002"

    @Test func theLastShellsExitDropsItsWorkspace() async throws {
        let store = DaemonStore()
        try await Self.connected(store, key: Self.first, surface: 7, after: "empty") { connection in
            _ = try await connection.request(Exit())
            try await store.waitUntil("the emptied daemon's workspace goes") { store.workspaces.isEmpty }
        }
    }

    /// After a reconnect: the dead workspace the first connection left goes with the next tree, and
    /// the next last-shell exit drops its workspace too (a reconnect does not bring the bug back).
    @Test func anExitThenAReconnectKeepsNoDeadWorkspace() async throws {
        let store = DaemonStore()
        try await Self.connected(store, key: Self.first, surface: 7, after: "lost") { connection in
            _ = try await connection.request(Exit())
            try await store.waitUntil("the exit is applied") { store.tab(surface: SurfaceID(rawValue: 7))?.dead == true }
        }
        try await Self.connected(store, key: Self.second, surface: 9, after: "empty") { connection in
            #expect(store.workspace(id: Self.first) == nil, "the reconnect kept the workspace the daemon closed")
            _ = try await connection.request(Exit())
            try await store.waitUntil("the reconnected daemon's emptied workspace goes") { store.workspaces.isEmpty }
        }
    }

    /// Restart and Close on a workspace the mirror still lists after the daemon closed it: the
    /// daemon's "unknown surface" / "unknown workspace" reads the tree again, so the dead
    /// workspace goes instead of failing on every try.
    @Test(arguments: ["restart", "close-tab", "close-workspace"])
    func aCommandForTheClosedWorkspaceDropsIt(_ command: String) async throws {
        let store = DaemonStore()
        try await Self.connected(store, key: Self.first, surface: 7, after: "lost") { connection in
            _ = try await connection.request(Exit())
            try await store.waitUntil("the exit is applied") { store.tab(surface: SurfaceID(rawValue: 7))?.dead == true }
            #expect(store.workspace(id: Self.first) != nil, "the scripted stream lost the close")
            do {
                switch command {
                case "restart": _ = try await connection.request(RestartTabRequest(surface: SurfaceID(rawValue: 7)))
                case "close-tab": try await connection.closeTab(SurfaceID(rawValue: 7))
                default: _ = try await connection.closeWorkspace(WorkspaceKey(rawValue: Self.first))
                }
                Issue.record("the daemon accepted \(command) for a closed workspace")
            } catch {
                #expect(GoneTargetResync.note(error, in: store), "\(command)'s refusal does not name a gone target: \(error)")
            }
            try await store.waitUntil("the closed workspace goes") { store.workspaces.isEmpty }
        }
    }

    /// A tab the tree still lists after the read (the daemon lost its runtime, not the tab): its
    /// refusals read the tree once, not once per try.
    @Test func refusalsForATabTheTreeStillListsReadTheTreeOnce() async throws {
        let store = DaemonStore()
        try await Self.connected(store, key: Self.first, surface: 7, after: "lost") { connection in
            _ = try await connection.request(LoseRuntime())
            let before = try #require(try await connection.request(Reads())["reads"]?.doubleValue)
            for _ in 0..<5 {
                do {
                    _ = try await connection.request(RestartTabRequest(surface: SurfaceID(rawValue: 7)))
                    Issue.record("the daemon restarted a tab whose runtime it lost")
                } catch {
                    #expect(GoneTargetResync.note(error, in: store))
                }
                await store.refresh() // the read the first refusal asked for has landed; nothing moved since
            }
            let after = try #require(try await connection.request(Reads())["reads"]?.doubleValue)
            // Each `refresh()` here reads once. The refusals add one read, or two when the first read moved the
            // store's point; one read per refusal would add five.
            let added = after - before - 5
            #expect(added >= 1 && added <= 2, "five refusals of a listed tab read the tree \(added) more times")
            #expect(store.workspace(id: Self.first)?.allTabs.count == 1, "the tab the daemon still lists stays")
        }
    }

    @Test func aRefusalForAnotherReasonIsNoGoneTarget() {
        #expect(!GoneTargetResync.names(DaemonError.command(cmd: "restart-tab", message: "tab is not dead", code: nil)))
        #expect(!GoneTargetResync.names(DaemonError.command(cmd: "close-workspace", message: "unknown workspace x",
                                                                 code: "workspace_not_empty")))
        #expect(!GoneTargetResync.names(DaemonError.notConnected))
    }
}
