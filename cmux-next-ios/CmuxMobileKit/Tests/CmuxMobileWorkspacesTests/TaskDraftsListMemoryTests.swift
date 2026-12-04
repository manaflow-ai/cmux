#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import Darwin
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// MEM-CAP on New Task > Drafts: with 10,000 saved drafts, the list reads them a page at a time
/// and holds at most its window (``TaskDraftsList/window``) of rows in memory while the reader
/// goes through all of them; the store holds at most its 100.
@MainActor
@Suite(.serialized) struct TaskDraftsListMemoryTests {
    static func folder(drafts count: Int) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("drafts-list-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let drafts = (0..<count).map { index in
            SavedTaskDraft(TaskDraft(prompt: "Task \(index)", picks: [TaskAgentPick(harness: "claude")], directory: "~/Development/cmux"),
                           updatedAt: Date(timeIntervalSince1970: 1_000_000 + Double(index)))
        }
        try JSONEncoder().encode(drafts).write(to: folder.appendingPathComponent("index.json"))
        return folder
    }

    /// The model's disk side settles (its reads land on the main actor).
    static func drain(_ model: PagedListModel<SavedTaskDraft>) async {
        for _ in 0..<4 {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                model.spillStats { _, _, _ in done.resume() }
            }
        }
    }

    static func footprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint) : 0
    }

    @Test func tenThousandDraftsReadToTheEndHoldAWindow() async throws {
        let folder = try Self.folder(drafts: 10_000)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = TaskDraftStore(directory: folder)
        await store.load()
        let list = TaskDraftsList(store: store, excluding: nil)
        let model = list.model
        await model.loadFirst()
        let start = Self.footprint()
        var most = 0
        var seen = Set<UUID>()
        var half = 0
        for _ in 0..<4_000 where model.edge != .end || model.items.last?.prompt != "Task 0" {
            // Read toward the older end, as a reader scrolling would.
            if let last = model.items.last { model.reading(last.id) }
            await model.loadMore()
            await Self.drain(model)
            seen.formUnion(model.items.map(\.id))
            most = max(most, model.valuesInMemory)
            if half == 0, seen.count >= 5_000 { half = Self.footprint() }
        }
        let end = Self.footprint()
        let grew = end - start
        let secondHalf = end - half
        let note = "total \(model.total), seen \(seen.count), most in memory \(most), store holds \(store.draftsInMemory), "
            + "footprint +\(grew / 1_048_576) MB (second 5,000 rows +\(secondHalf / 1_048_576) MB)"
        print("DRAFTS-MEMORY \(note)")
        #expect(model.total == 10_000)
        #expect(seen.count == 10_000, "the reader did not reach every draft")
        #expect(most <= TaskDraftsList.window, "\(most) rows in memory with a window of \(TaskDraftsList.window)")
        #expect(store.draftsInMemory <= TaskDraftStore.memoryLimit)
        // Flat: the rows read go to disk, so reading the second 5,000 adds about nothing (the count
        // bounds above are the guarantee; this catches a leak the counts can't see).
        #expect(secondHalf < 16 * 1_048_576, "footprint grew \(secondHalf / 1_048_576) MB over the second 5,000 drafts")

        // Back to the newest: read back from disk.
        model.showNewest()
        await Self.drain(model)
        #expect(model.items.first?.prompt == "Task 9999")
        #expect(model.valuesInMemory <= TaskDraftsList.window)
    }

    /// A draft saved or deleted while the list is open shows at once (live), and the composer's
    /// own draft never lists.
    @Test func theListFollowsSavesAndDeletes() async throws {
        let store = TaskDraftStore(directory: nil)
        let held = TaskDraft(prompt: "In the composer")
        store.save(held, now: Date(timeIntervalSince1970: 50))
        for index in 0..<5 { store.save(TaskDraft(prompt: "Saved \(index)"), now: Date(timeIntervalSince1970: Double(index))) }
        let list = TaskDraftsList(store: store, excluding: held.id)
        let run = Task { await list.run() }
        defer { run.cancel() }
        for _ in 0..<50 where list.model.items.count < 5 { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(list.model.items.map(\.prompt) == ["Saved 4", "Saved 3", "Saved 2", "Saved 1", "Saved 0"])
        let new = TaskDraft(prompt: "Came back")
        store.save(new, now: Date(timeIntervalSince1970: 100))
        store.delete([list.model.items[2].id])
        store.save(held, now: Date(timeIntervalSince1970: 101))
        for _ in 0..<50 where list.model.items.first?.prompt != "Came back" { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(list.model.items.map(\.prompt) == ["Came back", "Saved 4", "Saved 3", "Saved 1", "Saved 0"])
    }
}
#endif
