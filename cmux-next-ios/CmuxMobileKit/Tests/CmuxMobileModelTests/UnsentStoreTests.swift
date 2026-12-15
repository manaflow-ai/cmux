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

    /// Aziz: an unsent message is never lost silently. Past the room the new message is refused
    /// (its sender says so and keeps it in the composer); nothing kept is let go for it.
    @Test func pastTheMessagesTheNewOneIsRefusedAndNothingKeptLeaves() {
        let store = store(messages: 3)
        for id in ["m1", "m2", "m3"] { #expect(store.keep(id: id, key: "k", payload: Data(id.utf8), media: [])) }
        store.setFailure("m2", "refused")
        #expect(store.room(for: "k", mediaBytes: 0) == .messagesFull)
        #expect(!store.keep(id: "m4", key: "k", payload: Data("m4".utf8), media: []), "the fourth is refused")
        #expect(store.entries(for: "k").map(\.id) == ["m1", "m2", "m3"], "a failed one is not let go for a new one")
        // One kept already is kept again (a resend, Try Again) whatever the room.
        #expect(store.keep(id: "m2", key: "k", payload: Data("m2".utf8), media: []))
        store.flush()
        #expect(self.store(messages: 3).entries(for: "k").map(\.id) == ["m1", "m2", "m3"], "and a relaunch finds all three")
        // Room comes back when one is delivered or deleted.
        store.remove("m1")
        #expect(store.room(for: "k", mediaBytes: 0) == .ok)
        #expect(store.room(for: "k", mediaBytes: 0, messages: 2) == .messagesFull, "text with a recording is two: both or neither")
        #expect(store.keep(id: "m4", key: "k", payload: Data("m4".utf8), media: []))
    }

    @Test func pastTheBytesTheNewOneIsRefusedAndEveryPhotoStays() {
        let store = store(bytes: 1000)
        #expect(store.keep(id: "old", key: "k", payload: Data("old".utf8), media: [("a", bytes(600))]))
        #expect(store.keep(id: "mid", key: "k", payload: Data("mid".utf8), media: [("a", bytes(300))]))
        #expect(store.room(for: "k", mediaBytes: 100) == .ok)
        #expect(store.room(for: "k", mediaBytes: 101) == .mediaFull)
        #expect(!store.keep(id: "new", key: "k", payload: Data("new".utf8), media: [("a", bytes(500))]))
        store.flush()
        let kept = store.entries(for: "k")
        #expect(kept.map(\.id) == ["old", "mid"])
        #expect(kept.map(\.lostMedia) == [false, false], "no photo is let go")
        #expect(kept.first.flatMap { store.data(of: $0.blobs[0]) } == bytes(600))
        #expect(store.usage.bytes == 900)
        // Text takes no media room.
        #expect(store.keep(id: "text", key: "k", payload: Data("text".utf8), media: []))
        // A message whose own media is over the whole room never fits: it says so, apart from full.
        #expect(store.room(for: "empty", mediaBytes: 1001) == .tooLarge)
        #expect(!store.keep(id: "huge", key: "empty", payload: Data(), media: [("a", bytes(1001))]))
        #expect(store.entries(for: "empty").isEmpty)
    }

    /// Aziz, 2026-12-11: the room is "for each chief". One Chief's full room refuses only its own.
    @Test func eachChiefHasItsOwnRoom() {
        let store = store(messages: 2, bytes: 1000)
        #expect(store.keep(id: "s1", key: "mac:studio", payload: Data("s1".utf8), media: [("a", bytes(600))]))
        #expect(store.keep(id: "l1", key: "mac:laptop", payload: Data("l1".utf8), media: [("a", bytes(600))]), "the laptop's photo fits its own room")
        #expect(store.usage.bytes == 1200)
        #expect(store.room(for: "mac:laptop", mediaBytes: 500) == .mediaFull)
        #expect(store.room(for: "mac:studio", mediaBytes: 400) == .ok)
        #expect(store.keep(id: "l2", key: "mac:laptop", payload: Data(), media: []))
        #expect(store.room(for: "mac:laptop", mediaBytes: 0) == .messagesFull, "two of two")
        #expect(store.room(for: "mac:studio", mediaBytes: 0) == .ok, "the studio's room is its own")
        #expect(store.keep(id: "s2", key: "mac:studio", payload: Data(), media: []))
        #expect(store.entries(for: "mac:studio").map(\.id) == ["s1", "s2"])
        #expect(store.entries(for: "mac:laptop").map(\.id) == ["l1", "l2"])
        #expect(store.usage(for: "mac:laptop").messages == 2 && store.usage(for: "mac:laptop").bytes == 600)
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
        // Account b is kept by another store, which writes on its own queue: it is on disk
        // before the sign-out (unflushed, its write could land after the removal under load,
        // and the test would measure that race instead of the sign-out).
        let b = store(account: "b")
        b.keep(id: "n", key: "k", payload: Data(), media: [])
        b.flush()
        #expect(store(account: "b").entries(for: "k").map(\.id) == ["n"])
        a.flush()
        a.removeAll()
        a.flush()
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(store(account: "a").entries(for: "k").isEmpty)
        #expect(store(account: "b").entries(for: "k").isEmpty)
    }
}
