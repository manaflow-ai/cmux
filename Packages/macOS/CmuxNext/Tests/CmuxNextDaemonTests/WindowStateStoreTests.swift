import Foundation
import Testing
@testable import CmuxNextDaemon

/// Exercises the store's failure latch through the real daemon connection. A failed projection read
/// must reject writes until a later read succeeds, so restore can never replace the Dock with empty state.
@Suite struct WindowStateStoreTests {
    @Test(arguments: ["malformed", "future", "null"])
    func unreadableProjectionBlocksWritesUntilSuccessfulReload(_ mode: String) async throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-window-store-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: marker) }
        let script = Self.bridgeScript
        let bridge = DaemonBridge.fakePython(["-c", script, mode, marker.path])
        let endpoint = DaemonEndpoint(socketPath: "/tmp/cmux-window-store-\(UUID().uuidString).sock", bridge: bridge)
        let connection = DaemonConnection(endpoint: endpoint, configuration: .init(requiredCapabilities: [], terminalEnvironment: nil))
        let store = WindowStateStore(connection: connection)
        defer { Task { await connection.close() } }
        try await connection.start()

        await #expect(throws: WindowStateDocument.PersistenceError.self) {
            try await store.load()
        }
        await #expect(throws: WindowStateDocument.PersistenceError.self) {
            try await store.update { $0.collapsedGroups["must-not-write"] = true }
        }
        #expect(FileManager.default.fileExists(atPath: marker.path) == false)

        let recovered = try await store.load()
        #expect(recovered.windows.first?.id == "recovered")
        _ = try await store.update { $0.collapsedGroups["after-recovery"] = true }
        #expect(FileManager.default.fileExists(atPath: marker.path))
    }

    private static let bridgeScript = #"""
    import json, sys
    mode, marker = sys.argv[1:]
    reads = 0
    print('{"ok":true}', file=sys.stderr, flush=True)
    for line in sys.stdin:
        frame = json.loads(line)
        command = frame.get('cmd')
        result = {}
        if command == 'identify':
            result = {'app':'cmux-tui','protocol':12,'generation':'window-store-test','capabilities':[]}
        elif command == 'get-frontend-projection':
            reads += 1
            if reads == 1 and mode == 'malformed':
                schema, projection = 1, {'windows':[{'id':42}]}
            elif reads == 1 and mode == 'future':
                schema, projection = 2, {'windows':[{'id':'future'}]}
            elif reads == 1 and mode == 'null':
                schema, projection = 1, None
            else:
                schema, projection = 1, {'windows':[{'id':'recovered'}]}
            result = {'frontend':'cmux-next','scope':'personal','subject_key':'windows',
                      'schema_version':schema,'projection_revision':reads,'projection':projection}
        elif command == 'put-frontend-projection':
            open(marker, 'w').write('put')
            result = {'frontend':'cmux-next','scope':'personal','subject_key':'windows',
                      'schema_version':1,'projection_revision':99,'projection':frame['projection']}
        reply = {'id':frame.get('id'),'ok':True,'data':result}
        print(json.dumps(reply), flush=True)
    """#
}
