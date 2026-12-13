import Foundation
import Testing
@testable import CmuxMobileModel

/// The phone's unsent messages on disk (``UnsentStore``): what a relaunch finds, and what goes
/// when the room runs out.
@Suite struct UnsentStoreTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "unsent-\(UUID().uuidString)")

    private func store(account: String? = "a", messages: Int = 50, bytes: Int = 1000) -> UnsentStore {
        let store = UnsentStore(directory: folder, messageLimit: messages, byteLimit: bytes)
        store.activate(account: account)
        return store
    }

    private func bytes(_ count: Int, _ fill: UInt8 = 7) -> Data { Data(repeating: fill, count: count) }

    @Test func aRelaunchFindsTheMessagesAndTheirMedia() {
        let first = store()
        first.keep(id: "m1", key: "mac:1", payload: Data("one".utf8), media: [("att:0", bytes(300, 1)), ("att:1", bytes(200, 2))])
        first.keep(id: "m2", key: "mac:2", payload: Data("two".utf8), media: [])
        first.flush()

        let second = store()
        let kept = second.entries(for: "mac:1")
        #expect(kept.map(\.id) == ["m1"])
        #expect(kept.first?.payload == Data("one".utf8))
        #expect(kept.first?.blobs.map(\.name) == ["att:0", "att:1"])
        #expect(kept.first.flatMap { second.data(of: $0.blobs[1]) } == bytes(200, 2))
        #expect(second.entries(for: "mac:2").map(\.id) == ["m2"])
        #expect(second.usage.messages == 2 && second.usage.bytes == 500)
    }

    @Test func pastTheBytesTheOldestMediaGoesAndItsTextStays() {
        let store = store(bytes: 1000)
        store.keep(id: "old", key: "k", payload: Data("old".utf8), media: [("a", bytes(600))])
        store.keep(id: "mid", key: "k", payload: Data("mid".utf8), media: [("a", bytes(300))])
        store.keep(id: "new", key: "k", payload: Data("new".utf8), media: [("a", bytes(500))])
        store.flush()
        let kept = store.entries(for: "k")
        #expect(kept.map(\.id) == ["old", "mid", "new"], "every text stays")
        #expect(kept.map(\.lostMedia) == [true, false, false])
        #expect(kept[0].blobs.isEmpty && kept[0].payload == Data("old".utf8))
        #expect(store.usage.bytes == 800)
        // A message larger than the whole room loses its own media, last.
        store.keep(id: "huge", key: "k", payload: Data("huge".utf8), media: [("a", bytes(1200))])
        #expect(store.entries(for: "k").map(\.lostMedia) == [true, true, true, true])
        #expect(store.usage.bytes == 0)
        store.flush()
        let files = (try? FileManager.default.subpathsOfDirectory(atPath: folder.path)) ?? []
        #expect(files.filter { !$0.hasSuffix("index.json") && $0.contains("/") }.isEmpty, "no media file is left: \(files)")
    }

    @Test func pastTheMessagesAFailedOneLeavesFirstThenTheOldest() {
        let store = store(messages: 3)
        for id in ["m1", "m2", "m3"] { store.keep(id: id, key: "k", payload: Data(), media: []) }
        store.setFailure("m2", "refused")
        store.keep(id: "m4", key: "k", payload: Data(), media: [])
        #expect(store.entries(for: "k").map(\.id) == ["m1", "m3", "m4"])
        store.keep(id: "m5", key: "k", payload: Data(), media: [])
        #expect(store.entries(for: "k").map(\.id) == ["m3", "m4", "m5"])
    }

    /// Aziz, 2026-12-11: the room is "for each chief". One Chief filling its own never takes
    /// another Chief's photo or message.
    @Test func eachChiefHasItsOwnRoom() {
        let store = store(messages: 3, bytes: 1000)
        store.keep(id: "s1", key: "mac:studio", payload: Data("s1".utf8), media: [("a", bytes(600))])
        store.keep(id: "l1", key: "mac:laptop", payload: Data("l1".utf8), media: [("a", bytes(600))])
        #expect(store.entries(for: "mac:studio").map(\.lostMedia) == [false], "the laptop's photo fits its own room")
        #expect(store.entries(for: "mac:laptop").map(\.lostMedia) == [false])
        #expect(store.usage.bytes == 1200)
        // The laptop's Chief runs past its bytes: its own oldest photo goes, the studio's stays.
        store.keep(id: "l2", key: "mac:laptop", payload: Data("l2".utf8), media: [("a", bytes(500))])
        #expect(store.entries(for: "mac:laptop").map(\.lostMedia) == [true, false])
        #expect(store.entries(for: "mac:studio").map(\.lostMedia) == [false])
        // And past its messages: its own oldest leaves, the studio's stay.
        for id in ["s2", "s3"] { store.keep(id: id, key: "mac:studio", payload: Data(), media: []) }
        for id in ["l3", "l4"] { store.keep(id: id, key: "mac:laptop", payload: Data(), media: []) }
        #expect(store.entries(for: "mac:studio").map(\.id) == ["s1", "s2", "s3"])
        #expect(store.entries(for: "mac:laptop").map(\.id) == ["l2", "l3", "l4"])
        #expect(store.usage(for: "mac:laptop").messages == 3 && store.usage(for: "mac:laptop").bytes == 500)
    }

    /// A relaunch finds a Chief's messages in the order they were sent, whatever another Chief
    /// kept between them: they go out again oldest first.
    @Test func aRelaunchKeepsEachChiefsOrder() {
        let first = store()
        for (id, key) in [("a1", "mac:1"), ("b1", "mac:2"), ("a2", "mac:1"), ("a3", "mac:1"), ("b2", "mac:2")] {
            first.keep(id: id, key: key, payload: Data(id.utf8), media: [])
        }
        // Kept again (a resend) and failed: neither moves it.
        first.keep(id: "a1", key: "mac:1", payload: Data("a1".utf8), media: [])
        first.setFailure("a2", "timed out")
        first.flush()
        let second = store()
        #expect(second.entries(for: "mac:1").map(\.id) == ["a1", "a2", "a3"])
        #expect(second.entries(for: "mac:2").map(\.id) == ["b1", "b2"])
    }

    @Test func keptAgainClearsItsFailureAndWritesItsMediaOnce() {
        let store = store()
        store.keep(id: "m", key: "k", payload: Data("v1".utf8), media: [("a", bytes(100))])
        store.setFailure("m", "timed out")
        #expect(store.entry("m")?.failure == "timed out")
        store.keep(id: "m", key: "k", payload: Data("v2".utf8), media: [("a", bytes(100))])
        #expect(store.entry("m")?.failure == nil)
        #expect(store.entry("m")?.payload == Data("v2".utf8))
        #expect(store.usage.bytes == 100)
    }

    @Test func removedMessagesTakeTheirFiles() {
        let store = store()
        store.keep(id: "m", key: "k", payload: Data(), media: [("a", bytes(100))])
        store.remove("m")
        store.flush()
        #expect(store.entries(for: "k").isEmpty)
        #expect(!FileManager.default.fileExists(atPath: folder.path) || ((try? FileManager.default.subpathsOfDirectory(atPath: folder.path)) ?? []).allSatisfy { !$0.contains("/") })
    }

    @Test func accountsAreApartAndSignedOutKeepsNothing() {
        let a = store(account: "a")
        a.keep(id: "m", key: "k", payload: Data(), media: [("a", bytes(10))])
        a.flush()
        #expect(store(account: "b").entries(for: "k").isEmpty)
        let none = store(account: nil)
        #expect(!none.keep(id: "x", key: "k", payload: Data(), media: []))
        #expect(none.entries(for: "k").isEmpty)
        #expect(store(account: "a").entries(for: "k").map(\.id) == ["m"])
    }

    @Test func signOutRemovesEveryAccounts() {
        let a = store(account: "a")
        a.keep(id: "m", key: "k", payload: Data(), media: [("a", bytes(10))])
        store(account: "b").keep(id: "n", key: "k", payload: Data(), media: [])
        a.flush()
        a.removeAll()
        a.flush()
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(store(account: "a").entries(for: "k").isEmpty)
        #expect(store(account: "b").entries(for: "k").isEmpty)
    }
}
