import CmuxMobileModel
import Foundation
import Testing

/// Drafts on this iPhone (``PhoneDraftStore``): plain text kept for whenever a Mac can take it, on its
/// own (no task composer behind it).
@MainActor @Suite struct PhoneDraftsTests {
    static func tempURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("phone-drafts-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("drafts.json")
    }

    @Test func titleIsTheFirstLineWithWordsAndPreviewTheRest() {
        let draft = PhoneDraft(text: "\n  Add retry  \n\nThree tries\ndoubling", createdAt: Date())
        #expect(draft.title == "Add retry")
        #expect(draft.preview == "Three tries doubling")
    }

    @Test func savesNewestFirstAndBlankTextDeletes() {
        let store = PhoneDraftStore(url: nil)
        let t0 = Date(timeIntervalSince1970: 1000)
        store.save(id: "a", text: "first", waitsForMac: true, now: t0)
        store.save(id: "b", text: "second", waitsForMac: false, now: t0.addingTimeInterval(1))
        #expect(store.drafts.map(\.id) == ["b", "a"])
        // An edit moves it to the top and keeps its own wait.
        store.save(id: "a", text: "first, edited", waitsForMac: false, now: t0.addingTimeInterval(2))
        #expect(store.drafts.map(\.id) == ["a", "b"])
        #expect(store.draft("a")?.waitsForMac == true)
        #expect(store.draft("a")?.createdAt == t0)
        // Blank is nothing worth keeping: a new one is never added, an old one goes.
        store.save(id: "c", text: "  \n ", waitsForMac: true)
        #expect(store.draft("c") == nil)
        store.save(id: "b", text: "", waitsForMac: false)
        #expect(store.drafts.map(\.id) == ["a"])
    }

    @Test func waitingCountAndStopWaiting() {
        let store = PhoneDraftStore(url: nil)
        store.save(id: "a", text: "offline one", waitsForMac: true)
        store.save(id: "b", text: "offline two", waitsForMac: true)
        store.save(id: "c", text: "online", waitsForMac: false)
        #expect(store.waitingCount == 2)
        let order = store.drafts.map(\.id)
        store.stopWaiting()
        #expect(store.waitingCount == 0)
        #expect(store.drafts.map(\.id) == order)
    }

    @Test func deleteAndRestoreKeepsTheOrder() throws {
        let store = PhoneDraftStore(url: nil)
        let t0 = Date(timeIntervalSince1970: 1000)
        for (i, id) in ["a", "b", "c"].enumerated() {
            store.save(id: id, text: id, waitsForMac: false, now: t0.addingTimeInterval(Double(i)))
        }
        let b = try #require(store.draft("b"))
        store.delete("b")
        #expect(store.drafts.map(\.id) == ["c", "a"])
        store.restore(b)
        #expect(store.drafts.map(\.id) == ["c", "b", "a"])
    }

    @Test func keepsAtMostTheLimitDroppingTheOldest() {
        let store = PhoneDraftStore(url: nil)
        let t0 = Date(timeIntervalSince1970: 1000)
        for i in 0...PhoneDraftStore.limit {
            store.save(id: "d\(i)", text: "draft \(i)", waitsForMac: false, now: t0.addingTimeInterval(Double(i)))
        }
        #expect(store.count == PhoneDraftStore.limit)
        #expect(store.draft("d0") == nil)
        #expect(store.drafts.first?.id == "d\(PhoneDraftStore.limit)")
    }

    @Test func survivesARelaunchFromDisk() {
        let url = Self.tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = PhoneDraftStore(url: url)
        store.save(id: "a", text: "Written offline\nsecond line", waitsForMac: true)
        store.save(id: "b", text: "Later", waitsForMac: false)
        store.flush()
        #expect(!store.lastWriteFailed)

        let relaunched = PhoneDraftStore(url: url)
        #expect(relaunched.drafts.map(\.id) == ["b", "a"])
        #expect(relaunched.draft("a")?.text == "Written offline\nsecond line")
        #expect(relaunched.waitingCount == 1)
    }

    @Test func aWriteThatCannotLandIsSaid() {
        // A file where the folder should be: the write fails.
        let blocker = FileManager.default.temporaryDirectory.appendingPathComponent("phone-drafts-blocker-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: blocker.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: blocker) }
        let store = PhoneDraftStore(url: blocker.appendingPathComponent("drafts.json"))
        store.save(id: "a", text: "kept in memory", waitsForMac: true)
        store.flush()
        #expect(store.lastWriteFailed)
        #expect(store.count == 1)
    }

    @Test func accountFoldersAreSeparateAndNeedAPlainID() {
        #expect(PhoneDraftStore.url(account: nil) == nil)
        #expect(PhoneDraftStore.url(account: "../x") == nil)
        let a = PhoneDraftStore.url(account: "user_a")
        let b = PhoneDraftStore.url(account: "user_b")
        #expect(a != nil && a != b)
        #expect(a?.path.contains("phone-drafts/user_a") == true)
    }
}
