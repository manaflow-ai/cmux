import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextAppCore
@testable import CmuxNextDaemon
import CmuxNextDesign
@testable import CmuxNextSidebar
import Foundation
import Testing

/// A closed workspace's row came back, unselected, a moment after it had left at the press, and then left again.
///
/// The close hides the row in the turn of the press (`ClosingWorkspaces`) and lifts the hide when the daemon has
/// answered and the store has applied the events the app had read by then (`DaemonService.appliedThroughReply`). The
/// daemon writes a command's reply and that command's events on one socket from different threads, in no fixed order.
/// When the reply is read first, the store still lists the workspace at the lift, and the rows pass draws its row again
/// until `workspace-closed` is applied. `ClosingWorkspaces.end` states the rule the lift has to keep: a close ends when
/// the daemon refused it or "the store applied its result (the row is gone from the store)".
///
/// The app runs on a same-tree cmux-tui through a proxy.
/// - First test: from the moment the proxy sends a `close-workspace` on, it holds every event and stream line of the
///   daemon and lets replies pass, until the test removes a file. The close's reply reaches the app before its events.
///   The row must stay out of the sidebar the whole time, and nothing of the close may stay once the events came.
/// - Second test: the proxy answers the `close-workspace` itself, `ok` at the store's own workspace revision, and sends
///   nothing to the daemon: a close that was answered and did not happen. The store is at the reply's revision and
///   still lists the workspace, so the close did not take: its row is listed again and the person is told, as for a
///   close the daemon refuses.
///
/// `ClosingWorkspaces.shared` is one set for the whole test process: each test ends its close when it ends.
@MainActor @Suite(.serialized, .timeLimit(.minutes(5)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct ClosedRowReplyOrderTests {
    nonisolated static let proxy = #"""
    import json, os, socket, sys, threading, time
    path, late, log = sys.argv[1], sys.argv[2], sys.argv[3]
    fake = late + '.fake'
    daemon = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    daemon.connect(path)
    print('{"ok":true}', file=sys.stderr, flush=True)
    out, state = threading.Lock(), threading.Lock()
    closes, parked, hold = [], [], {'on': False}
    def to_app(line):
        with out:
            sys.stdout.buffer.write(line)
            sys.stdout.buffer.flush()
    def note(text):
        with open(log, 'a') as file:
            file.write(text + '\n')
    def to_daemon():
        for line in sys.stdin.buffer:
            try:
                frame = json.loads(line)
            except ValueError:
                frame = {}
            if isinstance(frame, dict) and frame.get('cmd') == 'close-workspace':
                if os.path.exists(fake):
                    with open(fake) as file:
                        reply = json.load(file)
                    reply['id'] = frame.get('id')
                    reply['ok'] = True
                    to_app((json.dumps(reply) + '\n').encode())
                    note('answered')
                    continue
                if os.path.exists(late):
                    with state:
                        closes.append(frame.get('id'))
                        hold['on'] = True
                    note('holding')
            daemon.sendall(line)
        daemon.shutdown(socket.SHUT_WR)
    def release():
        while True:
            time.sleep(0.02)
            with state:
                if hold['on'] and not os.path.exists(late):
                    for line in parked:
                        to_app(line)
                    del parked[:]
                    hold['on'] = False
                    note('events released')
    threading.Thread(target=to_daemon, daemon=True).start()
    threading.Thread(target=release, daemon=True).start()
    for line in daemon.makefile('rb'):
        with state:
            if hold['on']:
                try:
                    frame = json.loads(line)
                except ValueError:
                    frame = {}
                if isinstance(frame, dict) and ('event' in frame or frame.get('type') in ('stream_item', 'stream_end')):
                    parked.append(line)
                    continue
                if isinstance(frame, dict) and frame.get('id') in closes:
                    note('replied')
            to_app(line)
    """#

    /// The files of one test: `late` (while it exists the proxy holds the daemon's events from a `close-workspace` on),
    /// `fake` (the reply the proxy gives a `close-workspace` instead of sending it on) and `log`.
    struct Files: Sendable {
        let late: URL
        let fake: URL
        let log: URL

        init() {
            let name = "cn-close-reply-\(UUID().uuidString.prefix(8))"
            late = FileManager.default.temporaryDirectory.appendingPathComponent("\(name).late")
            fake = FileManager.default.temporaryDirectory.appendingPathComponent("\(name).late.fake")
            log = FileManager.default.temporaryDirectory.appendingPathComponent("\(name).log")
        }

        /// The bridge that puts the proxy on the daemon's socket.
        var bridge: @Sendable (String) -> DaemonBridge {
            let script = ClosedRowReplyOrderTests.proxy, late = late.path, log = log.path
            return { path in DaemonBridge(executable: "/usr/bin/python3", arguments: ["-u", "-c", script, path, late, log]) }
        }

        /// Each line of the proxy's log: `holding` (a close went on, its events wait), `replied` (its reply passed
        /// while they wait), `events released`, `answered` (the proxy answered a close itself).
        var logged: [String] {
            (try? String(contentsOf: log, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
        }

        func holdEvents() {
            FileManager.default.createFile(atPath: late.path, contents: nil)
        }

        func releaseEvents() {
            try? FileManager.default.removeItem(at: late)
        }

        /// The proxy sets the reply's `id` and `ok`; the result goes under `data`, as the daemon's replies carry it
        /// (`ResponseEnvelope`). Without `data` the app reads a malformed reply and takes the refusal path, whatever it does.
        func answer(workspace: UInt64, key: String, revision: UInt64) throws {
            let result: [String: Any] = ["workspace": workspace, "key": key, "workspace_revision": revision, "changed": true, "replayed": false]
            try JSONSerialization.data(withJSONObject: ["data": result]).write(to: fake)
        }

        func remove() {
            try? FileManager.default.removeItem(at: late)
            try? FileManager.default.removeItem(at: fake)
            try? FileManager.default.removeItem(at: log)
        }
    }

    /// Waits up to `limit` for `condition`, recording nothing when it does not come: a wait that is expected to run out
    /// under the fix (`PinnedPageTests.until` records an issue at its bound, which `try?` does not undo).
    private static func settle(_ condition: () -> Bool, within limit: Duration) async {
        let deadline = ContinuousClock.now + limit
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
    }

    /// Whether the window's sidebar lists a row for `id`.
    private static func lists(_ id: String, _ controller: WindowController) -> Bool {
        controller.sidebar.sameTurn.syncNow(rows: true)
        return controller.sidebar.model.allWorkspaces.contains { $0.id.rawValue == id }
    }

    /// A second workspace in the active window, once its store and its sidebar list it.
    private static func make(_ name: String, _ services: AppServices, in controller: WindowController) async throws -> String {
        let id = try await services.windows.createWorkspace(WorkspaceSpawn(name: name, command: nil), into: controller.state.id)
        try await PinnedPageTests.until({ services.workspace(id: id) != nil && lists(id, controller) }, within: .seconds(60),
                                        report: { "waiting for the new workspace's row" })
        return id
    }

    @Test func aCloseAnsweredBeforeItsEventsKeepsItsRowOutOfTheSidebar() async throws {
        let files = Files()
        defer { files.remove() }
        try await PinnedPageTests.withApp(bridge: files.bridge) { services, connection in
            let controller = try #require(services.windows.active)
            let id = try await Self.make("reply-first", services, in: controller)
            defer { ClosingWorkspaces.shared.end(id, refused: false, in: nil) }
            files.holdEvents()
            #expect(services.registry.perform("closeWorkspace", invocation: ActionInvocation(closingRow: id)))
            // The hide: in the turn of the press, or after its terminal's answer where the shell reports no prompt.
            try await PinnedPageTests.until({ ClosingWorkspaces.shared.ids.contains(id) }, within: .seconds(30),
                                            report: { "waiting for the close to hide its row: \(files.logged)" })
            let listedAtTheHide = Self.lists(id, controller)
            #expect(!listedAtTheHide, "the row is still listed after its close hid it")

            // The close's reply passes the proxy while the daemon's events wait.
            try await PinnedPageTests.until({ files.logged.contains("replied") }, within: .seconds(60),
                                            report: { "waiting for the close's reply: \(files.logged)" })
            // A later request's reply: the app read the close's reply before this one.
            _ = try await connection.listPersonal()
            // What the app does at the reply. Before the mend it lifts the hide here; after it the hide stays, and this wait ends at its bound.
            await Self.settle({ !ClosingWorkspaces.shared.ids.contains(id) }, within: .seconds(5))
            let stillInTheStore = services.workspace(id: id) != nil
            try #require(stillInTheStore, "the store let the workspace go while the proxy held its events: this run proves nothing (\(files.logged))")
            let listedAfterTheReply = Self.lists(id, controller)
            #expect(!listedAfterTheReply,
                    "the closed workspace is listed again after its reply and before its events: the hide was lifted while the store still lists it")

            // The events come: the store lets the workspace go, and nothing of the close stays.
            files.releaseEvents()
            try await PinnedPageTests.until({ services.workspace(id: id) == nil }, within: .seconds(60),
                                            report: { "waiting for the store to let the closed workspace go: \(files.logged)" })
            try await PinnedPageTests.until({ !ClosingWorkspaces.shared.ids.contains(id) }, within: .seconds(20),
                                            report: { "the closed workspace stayed hidden as a closing one after the store let it go" })
            let listedAtTheEnd = Self.lists(id, controller)
            #expect(!listedAtTheEnd, "the closed workspace is listed after the store let it go")
        }
    }

    @Test func aCloseAnsweredAtTheStoresRevisionThatDidNotCloseListsItsRowAgainAndSaysSo() async throws {
        let files = Files()
        defer { files.remove() }
        try await PinnedPageTests.withApp(bridge: files.bridge) { services, _ in
            let controller = try #require(services.windows.active)
            let window = try #require(controller.window)
            let id = try await Self.make("not-closed", services, in: controller)
            defer { ClosingWorkspaces.shared.end(id, refused: false, in: nil) }
            let workspace = try #require(services.workspace(id: id))
            let key = try #require(workspace.key)
            try files.answer(workspace: workspace.handle.rawValue, key: key.rawValue, revision: services.daemon.store.workspaceRevision)
            #expect(services.registry.perform("closeWorkspace", invocation: ActionInvocation(closingRow: id)))
            try await PinnedPageTests.until({ ClosingWorkspaces.shared.ids.contains(id) || files.logged.contains("answered") }, within: .seconds(30),
                                            report: { "waiting for the close to hide its row: \(files.logged)" })
            try await PinnedPageTests.until({ files.logged.contains("answered") }, within: .seconds(60),
                                            report: { "waiting for the proxy's answer to the close: \(files.logged)" })
            // The store is at the reply's revision and still lists the workspace: the close ends, as one that did not close.
            try await PinnedPageTests.until({ !ClosingWorkspaces.shared.ids.contains(id) }, within: .seconds(20),
                                            report: { "the workspace stayed hidden after a close that did not close it" })
            try #require(services.workspace(id: id) != nil, "fixture: the workspace is gone though the daemon never got its close")
            let listedAgain = Self.lists(id, controller)
            #expect(listedAgain, "the workspace that was not closed is not listed again")
            await Self.settle({ CmuxToastCenter.shared.toasts(in: window).contains { $0.id == CmuxToast.refusalID } }, within: .seconds(5))
            let notices = CmuxToastCenter.shared.toasts(in: window).filter { $0.id == CmuxToast.refusalID }.map(\.message)
            #expect(!notices.isEmpty, "the row came back with no notice that its workspace was not closed")
        }
    }
}
