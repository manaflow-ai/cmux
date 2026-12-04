import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// The New Task Drafts sheet's older rows (the drafts read from disk past the 100 the store holds):
/// a save while the sheet is open reads them again without dropping one, and a page read that
/// lands after a swipe-delete leaves the deleted draft out.
@MainActor @Suite struct TaskDraftsSheetRowsTests {
    static func folder(drafts count: Int) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("drafts-sheet-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let drafts = (0..<count).map { index in
            SavedTaskDraft(TaskDraft(prompt: "Task \(index)", picks: [TaskAgentPick(harness: "claude")], directory: "~/Development/cmux"),
                           updatedAt: Date(timeIntervalSince1970: 1_000_000 + Double(index)))
        }
        try JSONEncoder().encode(drafts).write(to: folder.appendingPathComponent("index.json"))
        return folder
    }

    /// 300 drafts: the store holds Task 299 to Task 200, the sheet has read one older page (Task 199
    /// to Task 150). A save pushes Task 200 out of memory; the re-read leads with it and still ends
    /// at Task 150 (it ended at Task 151 when the re-read kept the old row count).
    @Test func aSaveWhileOpenKeepsEveryOlderRowShown() async throws {
        let folder = try Self.folder(drafts: 300)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = TaskDraftStore(directory: folder)
        await store.load()
        #expect(store.drafts.last?.prompt == "Task 200")
        let first = await store.page(after: store.drafts.last.map { TaskDraftCursor($0) }, limit: TaskComposerDraftsSheet.pageSize)
        let shown = TaskComposerDraftsSheet.olderRows(first.drafts, deleted: [], excluding: nil)
        #expect(shown.first?.prompt == "Task 199")
        #expect(shown.last?.prompt == "Task 150")

        store.save(TaskDraft(prompt: "One more"), now: Date(timeIntervalSince1970: 2_000_000))
        #expect(store.drafts.last?.prompt == "Task 201")
        let again = await store.page(after: store.drafts.last.map { TaskDraftCursor($0) },
                                     limit: shown.count + TaskComposerDraftsSheet.pageSize)
        let rows = TaskComposerDraftsSheet.reread(again.drafts, shown: shown, deleted: [], excluding: nil)
        #expect(rows.first?.prompt == "Task 200", "the draft pushed out of memory does not lead")
        #expect(rows.last?.prompt == "Task 150", "the last older row shown was dropped")
        #expect(rows.count == shown.count + 1)
    }

    /// When the last row shown is gone from the re-read (deleted meanwhile), the rows are as many
    /// as were shown and one more.
    @Test func aRereadWithoutTheLastRowShownKeepsTheCount() {
        let drafts = (0..<10).map { SavedTaskDraft(TaskDraft(prompt: "D\($0)"), updatedAt: Date(timeIntervalSince1970: Double(100 - $0))) }
        let shown = Array(drafts[2...5])
        let gone = SavedTaskDraft(TaskDraft(prompt: "gone"), updatedAt: Date(timeIntervalSince1970: 1))
        let rows = TaskComposerDraftsSheet.reread(drafts, shown: shown + [gone], deleted: [], excluding: nil)
        #expect(rows.map(\.prompt) == ["D0", "D1", "D2", "D3", "D4", "D5"])
    }

    /// A page read started before a swipe-delete lands after it: the deleted draft stays out, in a
    /// page read past the last row and in a re-read alike.
    @Test func aDraftDeletedDuringAReadDoesNotComeBack() {
        let drafts = (0..<6).map { SavedTaskDraft(TaskDraft(prompt: "D\($0)"), updatedAt: Date(timeIntervalSince1970: Double(100 - $0))) }
        let deleted: Set<UUID> = [drafts[3].id]
        let paged = TaskComposerDraftsSheet.olderRows(Array(drafts[0...1]) + Array(drafts[2...]), deleted: deleted, excluding: nil)
        #expect(!paged.contains { $0.id == drafts[3].id })
        #expect(paged.count == 5)
        let reread = TaskComposerDraftsSheet.reread(drafts, shown: Array(drafts[...4]), deleted: deleted, excluding: drafts[0].id)
        #expect(reread.map(\.prompt) == ["D1", "D2", "D4"])
    }
}
