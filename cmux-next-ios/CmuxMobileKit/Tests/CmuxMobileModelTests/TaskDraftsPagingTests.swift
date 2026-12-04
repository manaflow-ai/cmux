import CmuxMobileModel
import Foundation
import Testing

/// The drafts list reads the saved drafts a page at a time (``TaskDraftStore/page(after:limit:excluding:)``),
/// with at most ``TaskDraftStore/memoryLimit`` drafts held by the store: every draft is listed
/// once, newest first, with saves and deletes not yet on disk laid over the index.
@MainActor @Suite struct TaskDraftsPagingTests {
    /// Every page, read to the end.
    static func readAll(_ store: TaskDraftStore, limit: Int, excluding: UUID? = nil) async -> [SavedTaskDraft] {
        var all: [SavedTaskDraft] = []
        var cursor: TaskDraftCursor?
        repeat {
            let page = await store.page(after: cursor, limit: limit, excluding: excluding)
            all += page.drafts
            cursor = page.next
        } while cursor != nil
        return all
    }

    @Test func tenThousandDraftsPageOnceEachNewestFirstWithAHundredHeld() async throws {
        let folder = try TaskDraftsMemoryCapTests.folder(drafts: 10_000)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = TaskDraftStore(directory: folder)
        await store.load()
        #expect(store.count == 10_000)
        let all = await Self.readAll(store, limit: 500)
        #expect(all.count == 10_000)
        #expect(Set(all.map(\.id)).count == 10_000, "a draft listed twice")
        #expect(all.first?.prompt == "Task 9999" && all.last?.prompt == "Task 0")
        #expect(zip(all, all.dropFirst()).allSatisfy { SavedTaskDraft.newestFirst($0, $1) }, "not newest first")
        #expect(store.draftsInMemory <= TaskDraftStore.memoryLimit, "\(store.draftsInMemory) drafts held")
    }

    /// The first page from the drafts held (``TaskDraftStore/firstPageNow(limit:excluding:)``, the
    /// sheet's first frame): the newest, the composer's own left out, and a cursor that reads on
    /// from disk with no draft skipped or listed twice.
    @Test func theFirstPageNowIsTheNewestHeldAndReadsOnFromDisk() async throws {
        let folder = try TaskDraftsMemoryCapTests.folder(drafts: 300)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = TaskDraftStore(directory: folder)
        #expect(store.firstPageNow(limit: 50) == nil, "nothing before the index is read")
        await store.load()
        let everything = await Self.readAll(store, limit: 1_000)
        let composer = everything[3].id
        let first = try #require(store.firstPageNow(limit: 50, excluding: composer))
        #expect(first.drafts.count == 50)
        #expect(!first.drafts.contains { $0.id == composer })
        #expect(first.drafts.first?.prompt == "Task 299")
        let cursor = try #require(first.next, "older drafts follow on disk")
        var all = first.drafts
        var next: TaskDraftCursor? = cursor
        while let at = next {
            let page = await store.page(after: at, limit: 50, excluding: composer)
            all += page.drafts
            next = page.next
        }
        #expect(all.map(\.id) == everything.map(\.id).filter { $0 != composer }, "skipped or repeated drafts")
        #expect(store.draftsInMemory <= TaskDraftStore.memoryLimit)

        // Few drafts, all held: one page and no cursor.
        let few = TaskDraftStore(directory: nil)
        for index in 0..<3 {
            few.save(TaskDraft(prompt: "Few \(index)", picks: [TaskAgentPick(harness: "claude")]),
                     now: Date(timeIntervalSince1970: 1_000 + Double(index)))
        }
        let page = try #require(few.firstPageNow(limit: 50))
        #expect(page.drafts.map(\.prompt) == ["Few 2", "Few 1", "Few 0"])
        #expect(page.next == nil)
        #expect(TaskDraftStore(directory: nil).firstPageNow(limit: 50).map { $0.drafts.isEmpty && $0.next == nil } == true,
                "no drafts: an empty page at once (the empty state), not nil")
    }

    /// Saves and deletes not on disk yet (a failed write's included) show in the pages as they are.
    @Test func pagesShowChangesNotOnDiskYet() async throws {
        let folder = try TaskDraftsMemoryCapTests.folder(drafts: 300)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = TaskDraftStore(directory: folder, memoryLimit: 20)
        await store.load()
        let oldest = try #require(await Self.readAll(store, limit: 100).last)
        // A draft only on disk (past the 20 held) is deleted; a new one is saved; one is edited.
        store.delete([oldest.id])
        let fresh = TaskDraft(prompt: "Fresh")
        store.save(fresh, now: Date(timeIntervalSince1970: 3_000_000))
        let all = await Self.readAll(store, limit: 64)
        #expect(all.count == 300)
        #expect(all.first?.id == fresh.id)
        #expect(!all.contains { $0.id == oldest.id }, "a deleted draft still listed")
        #expect(store.count == 300)
        // Without the one the composer holds.
        let others = await Self.readAll(store, limit: 64, excluding: fresh.id)
        #expect(others.count == 299 && !others.contains { $0.id == fresh.id })
        #expect(store.draftsInMemory <= 20)
    }

    /// A draft past the ones held resumes from disk, with its photos.
    @Test func aDraftOnlyOnDiskResumes() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("drafts-resume-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = TaskDraftStore(directory: folder, memoryLimit: 2)
        await first.load()
        let photo = TaskImage(data: Data([0x89, 0x50, 0x4E, 0x47] + Array(repeating: 9, count: 12)))
        let old = TaskDraft(prompt: "Oldest", images: [photo])
        first.save(old, now: Date(timeIntervalSince1970: 10))
        for index in 0..<5 { first.save(TaskDraft(prompt: "Newer \(index)"), now: Date(timeIntervalSince1970: 100 + Double(index))) }
        await first.flush()
        #expect(first.drafts.count == 2)

        let again = TaskDraftStore(directory: folder, memoryLimit: 2)
        await again.load()
        #expect(again.entry(old.id) == nil, "the oldest draft is held, past the limit")
        let back = try #require(await again.draft(old.id))
        #expect(back.prompt == "Oldest" && back.images == [photo])
        #expect(again.entry(old.id)?.prompt == "Oldest", "the resumed draft is not known to the composer")
        // Deleted while only on disk: gone from the index.
        again.delete([old.id])
        await again.flush()
        let third = TaskDraftStore(directory: folder, memoryLimit: 100)
        await third.load()
        #expect(third.count == 5 && !third.drafts.contains { $0.id == old.id })
    }

    /// The order every read agrees on, and its cursor as a string.
    @Test func theCursorRoundTripsAndOrdersTies() throws {
        let at = Date(timeIntervalSince1970: 1_234.567_891)
        let a = SavedTaskDraft(TaskDraft(prompt: "a"), updatedAt: at)
        let cursor = TaskDraftCursor(a)
        #expect(TaskDraftCursor(string: cursor.string) == cursor)
        #expect(TaskDraftCursor(string: "nonsense") == nil)
        let b = SavedTaskDraft(TaskDraft(prompt: "b"), updatedAt: at)
        // Same time: by id, one way only.
        #expect(SavedTaskDraft.newestFirst(a, b) != SavedTaskDraft.newestFirst(b, a))
    }

    /// The drafts list follows saves and deletes as they happen.
    @Test func changesTellSavesAndDeletes() async {
        let store = TaskDraftStore(directory: nil)
        let changes = store.changes()
        let draft = TaskDraft(prompt: "Watched")
        store.save(draft)
        store.delete([draft.id])
        var seen: [String] = []
        for await change in changes {
            switch change {
            case .saved(let saved): seen.append("saved \(saved.prompt)")
            case .deleted(let ids): seen.append("deleted \(ids.count)")
            }
            if seen.count == 2 { break }
        }
        #expect(seen == ["saved Watched", "deleted 1"])
    }
}
