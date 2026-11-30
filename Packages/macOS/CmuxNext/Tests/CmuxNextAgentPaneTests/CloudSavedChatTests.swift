@testable import CmuxNextAgentPane
import Foundation
import Testing

/// cmux#66354: a paused Cloud machine's chat opens on its rows from cmux Cloud's own copy
/// (``CloudSavedChat``), read with the person's session from `trajectories/read`, never from the
/// machine: "the pausing of the vm should not affect the chat because we can still read the filesystem".
@Suite
struct CloudSavedChatTests {
    nonisolated final class Store: @unchecked Sendable {  // the lock guards `asked`
        let lock = NSLock()
        var asked: [(path: String, body: [String: Any])] = []
        var lastSeq = 3
        var status = 200

        func post(_ path: String, _ body: Data) -> (status: Int, body: Data) {
            let request = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
            lock.withLock { asked.append((path, request)) }
            guard status == 200 else { return (status, Data(#"{"ok":false,"error":{"code":"cloud.trajectory.not_found"}}"#.utf8)) }
            let after = request["after_seq"] as? Int ?? 0, limit = request["limit"] as? Int ?? 1
            let seqs = after < lastSeq ? Array((after + 1)...min(after + limit, lastSeq)) : []
            let lines = seqs.map { #"{"seq":\#($0),"at":1,"dir":"agent","kind":"agent_message_chunk","msg":{}}"# }
            let value: [String: Any] = ["generation": 5, "last_seq": lastSeq, "lines": lines, "has_more": after + limit < lastSeq]
            return (200, (try? JSONSerialization.data(withJSONObject: ["ok": true, "value": value])) ?? Data())
        }
    }

    @Test func aPausedMachinesChatIsItsKeptCopyReadAsThePerson() async throws {
        let store = Store()
        let data = try #require(await CloudSavedChat.tail(machine: "vm_aaaaaaaaaaaaaaaaaaaa", session: "sess-1") { store.post($0, $1) })
        let tail = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect((tail["events"] as? [Any])?.count == 3)
        #expect(tail["historyExhausted"] as? Bool == true)
        #expect(store.asked.map(\.path) == Array(repeating: "v1/cloud/machines/vm_aaaaaaaaaaaaaaaaaaaa/trajectories/read", count: 2))
        #expect(store.asked.map { $0.body["after_seq"] as? Int } == [0, 0], "the newest seq first, then the tail after it")
        #expect(store.asked.allSatisfy { $0.body["session"] as? String == "sess-1" })
    }

    @Test func noKeptCopyOrAnotherPathIsNoTail() async {
        let store = Store()
        store.status = 404
        #expect(await CloudSavedChat.tail(machine: "vm_aaaaaaaaaaaaaaaaaaaa", session: "sess-1") { store.post($0, $1) } == nil)
        #expect(store.asked.count == 1)
        #expect(await CloudSavedChat.tail(machine: "vm_a/../x", session: "sess-1") { store.post($0, $1) } == nil)
        #expect(await CloudSavedChat.tail(machine: "vm_aaaaaaaaaaaaaaaaaaaa", session: "a/b") { store.post($0, $1) } == nil)
        #expect(store.asked.count == 1, "a path part that is not an id sends nothing")
    }
}
