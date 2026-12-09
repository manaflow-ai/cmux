import Foundation
import Testing
@testable import CmuxNextDaemon

/// A window record the daemon refuses for its size is put once: the mirror keeps the refused
/// record and puts the window again only when its record changes. Over the app's real connection,
/// against a scripted daemon that counts the puts it gets and answers as cmux-tui does
/// (`state/window_records.rs`; the daemon's side is `state/window_record_limit_tests.rs`).
///
/// test-category: guard why=a window of 1,451 workspaces had a record past the daemon's limit and
/// the app put the same refused record again on every save (6 of 12 puts in ten minutes, 2026-12-06).
struct WindowRecordMirrorRefusalTests {
    private struct Puts: DaemonRequest {
        typealias Response = JSONValue
        static let command = "test-window-record-puts"
    }

    /// The daemon's refusal: this build's typed one, and the `validation.invalid` of a daemon from before it.
    enum Refusal: String, CaseIterable {
        case recordTooLarge = "typed"
        case validationInvalid = "legacy"
    }

    /// A daemon that stores window records of at most `limit` bytes and refuses a larger one whole; the first
    /// put of window `win-flaky` fails with an error that says to try again.
    private static let script = #"""
    import json, sys
    legacy, limit = sys.argv[1] == 'legacy', int(sys.argv[2])
    puts, stored, flaked = [], {}, False
    print('{"ok":true}', file=sys.stderr, flush=True)
    for line in sys.stdin:
        frame = json.loads(line)
        operation, params = frame.get('operation'), frame.get('params') or {}
        if operation == 'window_record.put':
            window, record = params['window_id'], params['record']
            size = len(json.dumps(record, separators=(',', ':')))
            puts.append(window)
            error = None
            if window == 'win-flaky' and not flaked:
                flaked = True
                error = {'code': 'transport.closed', 'message': 'try again', 'details': {'reason': 'test'}, 'retryable': True}
            elif size > limit and legacy:
                reason = 'record exceeds %d bytes' % limit
                error = {'code': 'validation.invalid', 'message': reason, 'details': {'reason': reason}, 'retryable': False}
            elif size > limit:
                reason = 'the window record has %d bytes; the limit is %d' % (size, limit)
                error = {'code': 'operation.failed', 'message': reason, 'retryable': False, 'details': {
                    'operation': operation, 'reason': reason,
                    'extra': {'reason_code': 'record_too_large', 'bytes': size, 'limit': limit}}}
            if error:
                print(json.dumps({'id': frame['id'], 'ok': False, 'error': error}), flush=True)
                continue
            stored[window] = record
            print(json.dumps({'id': frame['id'], 'ok': True, 'result': {'value': {'record': record}}}), flush=True)
        elif operation == 'window_record.list':
            rows = [{'install_id': params.get('install_id', 'install-test'), 'window_id': window, 'record': record}
                    for window, record in stored.items()]
            print(json.dumps({'id': frame['id'], 'ok': True, 'result': rows}), flush=True)
        elif frame.get('cmd') == 'identify':
            print(json.dumps({'id': frame.get('id'), 'ok': True, 'data': {
                'app': 'cmux-tui', 'protocol': 12, 'generation': 'window-record-boot',
                'capabilities': ['window-records-v1']}}), flush=True)
        elif frame.get('cmd') == 'test-window-record-puts':
            print(json.dumps({'id': frame.get('id'), 'ok': True, 'data': {'puts': puts, 'stored': stored}}), flush=True)
        else:
            print(json.dumps({'id': frame.get('id'), 'ok': True, 'data': {}}), flush=True)
    """#

    private static let install = "install-test"
    /// The scripted daemon's limit. The mirror knows no limit: it learns of one from the refusal.
    private static let limit = 4096

    private static func window(_ id: String, workspaces: Int, focusedPane: String? = nil) -> WindowRecord {
        let keys = (0..<workspaces).map { WorkspaceKey(rawValue: String(format: "00000000-0000-4000-8000-%012ld", $0)) }
        var record = WindowRecord(id: id, workspaceKey: keys.first, workspaceKeys: keys)
        record.focusedPane = focusedPane
        return record
    }

    @Test(arguments: Refusal.allCases)
    func aRefusedRecordIsPutOnceAndAgainOnlyWhenItChanges(refusal: Refusal) async throws {
        let bridge = DaemonBridge(executable: "/usr/bin/python3",
                                  arguments: ["-u", "-c", Self.script, refusal.rawValue, String(Self.limit)])
        let endpoint = DaemonEndpoint(socketPath: "/tmp/cmux-window-record-test-\(UUID().uuidString).sock", bridge: bridge)
        let connection = DaemonConnection(endpoint: endpoint, configuration: .init(requiredCapabilities: [], terminalEnvironment: nil))
        do {
            try await connection.start()
            let mirror = WindowRecordMirror()
            var logged: [String] = []
            func sync(_ records: [WindowRecord]) async throws -> (puts: [String], stored: Set<String>) {
                await mirror.sync(records, installID: Self.install, client: connection.state) { logged.append($0) }
                let state = try await connection.request(Puts())
                let puts = try #require(state["puts"]?.arrayValue).compactMap(\.stringValue)
                guard case .object(let stored)? = state["stored"] else { throw DaemonError.malformedResponse("no stored records") }
                return (puts, Set(stored.keys))
            }
            func count(_ window: String, in puts: [String]) -> Int { puts.filter { $0 == window }.count }

            // 400 workspaces are past the scripted limit (39 bytes each); 20 fit.
            let large = Self.window("win-large", workspaces: 400)
            var state = try await sync([large])
            #expect(count("win-large", in: state.puts) == 1)
            #expect(state.stored.isEmpty)
            #expect(logged.count == 1, "the refusal is logged: \(logged)")
            #expect(logged.first?.contains("window_record.put refused") == true, "\(logged)")

            // The same record again, with another window beside it: the refused one is not sent.
            let small = Self.window("win-small", workspaces: 20)
            for _ in 0..<3 { state = try await sync([large, small]) }
            #expect(count("win-large", in: state.puts) == 1, "a refused record was put again unchanged: \(state.puts)")
            #expect(count("win-small", in: state.puts) == 1)
            #expect(state.stored == ["win-small"])
            #expect(logged.count == 1, "\(logged)")

            // The record changed and is still too large: one more put, one more line.
            let moved = Self.window("win-large", workspaces: 400, focusedPane: "pane_1")
            for _ in 0..<2 { state = try await sync([moved, small]) }
            #expect(count("win-large", in: state.puts) == 2, "\(state.puts)")
            #expect(logged.count == 2, "\(logged)")

            // The window fits again: its record is stored, once.
            let fits = Self.window("win-large", workspaces: 20, focusedPane: "pane_1")
            for _ in 0..<2 { state = try await sync([fits, small]) }
            #expect(count("win-large", in: state.puts) == 3, "\(state.puts)")
            #expect(state.stored == ["win-large", "win-small"])
            #expect(logged.count == 2, "\(logged)")

            // A put that failed on the way is not a refusal: the next sync puts it again.
            let flaky = Self.window("win-flaky", workspaces: 1)
            state = try await sync([fits, small, flaky])
            #expect(count("win-flaky", in: state.puts) == 1)
            #expect(!state.stored.contains("win-flaky"))
            state = try await sync([fits, small, flaky])
            #expect(count("win-flaky", in: state.puts) == 2, "\(state.puts)")
            #expect(state.stored.contains("win-flaky"))
            #expect(logged.count == 3 && logged.last?.contains("window_record.put failed") == true, "\(logged)")
            await connection.close()
        } catch {
            await connection.close()
            throw error
        }
    }
}
