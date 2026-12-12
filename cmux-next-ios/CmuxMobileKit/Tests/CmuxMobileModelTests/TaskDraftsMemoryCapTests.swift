import CmuxMobileModel
import Foundation
import Testing

/// MEM-CAP (acceptance.md, 2026-12-02): New Task's drafts have no limit by design (a draft is
/// removed only by the person), and the store read every saved draft into memory at launch.
/// 10,000 saved drafts now leave at most 100 in memory; the rest stay on disk, none lost.
/// Only API the base had too, so this suite runs red there.
@MainActor @Suite struct TaskDraftsMemoryCapTests {
    static func folder(drafts count: Int) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("drafts-cap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let drafts = (0..<count).map { index in
            SavedTaskDraft(TaskDraft(prompt: "Task \(index)", picks: [TaskAgentPick(harness: "claude")], directory: "~/Development/cmux"),
                           updatedAt: Date(timeIntervalSince1970: 1_000_000 + Double(index)))
        }
        try JSONEncoder().encode(drafts).write(to: folder.appendingPathComponent("index.json"))
        return folder
    }

    @Test func tenThousandSavedDraftsHoldAtMostAHundredInMemory() async throws {
        let folder = try Self.folder(drafts: 10_000)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = TaskDraftStore(directory: folder)
        await store.load()
        #expect(store.drafts.count <= 100, "\(store.drafts.count) drafts in memory")
        #expect(store.drafts.first?.prompt == "Task 9999", "the newest draft is not first")

        // A save keeps the bound, and loses none of the drafts on disk.
        store.save(TaskDraft(prompt: "One more"), now: Date(timeIntervalSince1970: 2_000_000))
        #expect(store.drafts.count <= 100, "\(store.drafts.count) drafts in memory after a save")
        #expect(store.drafts.first?.prompt == "One more")
        await store.flush()
        let onDisk = try JSONDecoder().decode([SavedTaskDraft].self, from: Data(contentsOf: folder.appendingPathComponent("index.json")))
        #expect(onDisk.count == 10_001, "\(onDisk.count) drafts on disk")
    }

    /// The Drafts sheet reads its older rows again from past the store's new oldest held draft
    /// when a save pushes one out of memory: that page starts with the draft pushed out, so it
    /// stays in the list (it vanished when the older rows kept their old start).
    @Test func aDraftPushedOutOfMemoryLeadsThePageAfterTheNewOldestHeld() async throws {
        let folder = try Self.folder(drafts: 150)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = TaskDraftStore(directory: folder)
        await store.load()
        #expect(store.drafts.last?.prompt == "Task 50")

        store.save(TaskDraft(prompt: "One more"), now: Date(timeIntervalSince1970: 2_000_000))
        #expect(store.drafts.last?.prompt == "Task 51", "the oldest held draft did not leave memory")
        let page = await store.page(after: store.drafts.last.map { TaskDraftCursor($0) }, limit: 50)
        #expect(page.drafts.first?.prompt == "Task 50")
        #expect(page.drafts.count == 50)
    }
}
