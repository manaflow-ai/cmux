import CmuxNextDaemon
import CmuxNextDaemonService
import Foundation
import Testing

struct FileSystemWatchRequestTests {
    @Test func watchAndUnwatchRequestsDeclareCapabilityAndWireFields() throws {
        #expect(FileSystemWatchRequest.command == "fs.watch")
        #expect(FileSystemWatchRequest.requiredCapability == "fs-watch-v1")
        #expect(FileSystemUnwatchRequest.command == "fs.unwatch")
        #expect(FileSystemUnwatchRequest.requiredCapability == "fs-watch-v1")

        let encodedWatch = try JSONEncoder().encode(FileSystemWatchRequest(path: "/home/cmux/notes.md"))
        let watchObj = try JSONDecoder().decode([String: String].self, from: encodedWatch)
        #expect(watchObj["path"] == "/home/cmux/notes.md")

        let encodedUnwatch = try JSONEncoder().encode(FileSystemUnwatchRequest(watchID: "w-42"))
        let unwatchObj = try JSONDecoder().decode([String: String].self, from: encodedUnwatch)
        #expect(unwatchObj["watch_id"] == "w-42")

        let decodedResponse = try JSONDecoder().decode(
            FileSystemWatchRequest.Response.self,
            from: Data(#"{"watch_id":"w-42","revision":"r7"}"#.utf8)
        )
        #expect(decodedResponse == FileSystemWatchRequest.Response(watchID: "w-42", revision: "r7"))
    }

    @Test func watchEventDecodesChangedDeletedResyncAndEndedEvents() {
        let modified = FileSystemWatchEvent.decode(from: .unknown(name: "fs-changed", payload: .object([
            "watch_id": .string("w-1"),
            "path": .string("/home/cmux/a.txt"),
            "kind": .string("modified"),
            "revision": .string("r2"),
        ])))
        #expect(modified == FileSystemWatchEvent(watchID: "w-1", path: "/home/cmux/a.txt", kind: .changed, revision: "r2"))

        let deleted = FileSystemWatchEvent.decode(from: .unknown(name: "fs-changed", payload: .object([
            "watch_id": .string("w-1"),
            "kind": .string("deleted"),
        ])))
        #expect(deleted == FileSystemWatchEvent(watchID: "w-1", path: nil, kind: .deleted))

        let resync = FileSystemWatchEvent.decode(from: .unknown(name: "fs-changed", payload: .object([
            "watch_id": .string("w-1"),
            "kind": .string("overflow"),
        ])))
        #expect(resync == FileSystemWatchEvent(watchID: "w-1", path: nil, kind: .resync))

        let ended = FileSystemWatchEvent.decode(from: .unknown(name: "fs-watch-ended", payload: .object([
            "watch_id": .string("w-1"),
            "reason": .string("unwatched"),
        ])))
        #expect(ended == FileSystemWatchEvent(watchID: "w-1", path: nil, kind: .ended, reason: "unwatched"))

        #expect(FileSystemWatchEvent.decode(from: .unknown(name: "other-event", payload: .null)) == nil)
        #expect(FileSystemWatchEvent.decode(from: .daemonShutdown) == nil)
    }
}
