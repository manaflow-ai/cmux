import CmuxNextCrashReporting
import Foundation
import Testing

/// The acpmux daemon's panics reach Sentry like the owner's (2026-10-14: a
/// sort panic in a daemon request task reached only daemon.log).
@Suite struct RustPanicForwarderTests {
    private static func scratch() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: "rust-panic-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func line(_ fields: [String: Any]) throws -> Data {
        var data = try JSONSerialization.data(withJSONObject: fields)
        data.append(UInt8(ascii: "\n"))
        return data
    }

    private static func append(_ data: Data, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }

    @Test func theOwnerSourceKeepsItsEarlierFingerprint() throws {
        let dir = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appending(path: "owner-panics-s.jsonl")
        try Data().write(to: log)
        let forwarder = OwnerPanicForwarder(log: log, stateFile: dir.appending(path: "state.json"), sends: true,
                                            capture: { _ in })
        _ = forwarder.forwardNew()
        try Self.append(Self.line(["message": "boom", "location": "a.rs:1:1", "thread": "w"]), to: log)
        let sent = forwarder.forwardNew()
        try #require(sent.count == 1)
        #expect(sent[0].fingerprint == ["owner-panic", "a.rs:1:1"])
        #expect(sent[0].tags?["process"] == "cmux-tui")
    }
}
