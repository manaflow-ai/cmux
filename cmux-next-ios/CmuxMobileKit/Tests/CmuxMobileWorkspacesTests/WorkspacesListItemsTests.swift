import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// A pin in the Metal list's 5000-row model copied the whole items dictionary, which the memo, SwiftUI and the
/// controller all held (the model step 0.54 ms a pin against the UIKit list's 0.10, the list bench, 2026-12-22). The
/// items are kept in 64 tables, so a copy that changes one item copies one table.
@MainActor
struct WorkspacesListItemsTests {
    @Test func theItemsAreADictionary() {
        var items: WorkspacesListItems = [:]
        var plain: [String: WorkspacesListItem] = [:]
        var generator = SystemRandomNumberGenerator()
        for step in 0..<4000 {
            let key = "ws.w\(Int.random(in: 0..<600, using: &generator))"
            switch step % 5 {
            case 0:
                #expect(items.removeValue(forKey: key) == plain.removeValue(forKey: key))
            case 1:
                items[key] = nil
                plain[key] = nil
            case 2:
                let item = WorkspacesListItem.title("t\(step)")
                #expect(items.updateValue(item, forKey: key) == plain.updateValue(item, forKey: key))
            default:
                items[key] = .title("t\(step)")
                plain[key] = .title("t\(step)")
            }
            #expect(items.count == plain.count)
        }
        #expect(items.isEmpty == plain.isEmpty)
        #expect(Set(items.keys) == Set(plain.keys))
        for (key, item) in items { #expect(plain[key] == item) }
        for (key, item) in plain { #expect(items[key] == item) }
        #expect(Array(items).count == plain.count)
        let literal: WorkspacesListItems = ["a": .loading, "b": .title("b")]
        var built = WorkspacesListItems()
        built["b"] = .title("b")
        built["a"] = .loading
        #expect(literal == built)
        built["a"] = .title("a")
        #expect(literal != built)
    }

    @Test(arguments: [false, true])
    func aChangeCopiesAboutA64thOfTheItems(uuids: Bool) {
        var items = WorkspacesListItems()
        for index in 0..<5000 {
            let id = uuids ? UUID().uuidString.lowercased() : "w\(index)"
            items[WorkspacesListModel.rowID(id)] = .loading
        }
        #expect(items.count == 5000)
        // 5000 / 64 is 78: no table holds half as many again.
        #expect(items.largestTable <= 117, "largest table \(items.largestTable)")
    }

    /// A fold or a splice writes a few items of the Metal list's whole model while the last model (the memo's, SwiftUI's,
    /// the controller's) still holds them: with 64 tables a fold of a group of 40 copied about 30 tables, 2300 row
    /// models (the list bench's n5000 collapse, 2026-12-25). Reserved for 5000, the items take a table for about 8, and
    /// 40 writes into a copy copy a few hundred items, counted (never timed).
    @Test(arguments: [false, true])
    func writesIntoACopyOfAReservedModelCopyAFewItems(uuids: Bool) {
        var items = WorkspacesListItems()
        items.reserveCapacity(5_064)
        let ids = (0..<5000).map { uuids ? UUID().uuidString.lowercased() : "w\($0)" }
        for id in ids { items[WorkspacesListModel.rowID(id)] = .title(id) }
        #expect(items.tableCount >= 512, "tables \(items.tableCount)")
        #expect(items.largestTable <= 24, "largest table \(items.largestTable)")
        let last = items
        var patched = items
        WorkspacesListItemsCopies.reset()
        // A fold of 40 rows and its header: the rows go, the header is made again.
        for id in ids[2000..<2040] { patched[WorkspacesListModel.rowID(id)] = nil }
        patched["group.g80"] = .title("g80")
        // No write of a key it does not hold copies a table.
        patched[WorkspacesListModel.rowID("absent")] = nil
        #expect(WorkspacesListItemsCopies.tables <= 41, "tables copied \(WorkspacesListItemsCopies.tables)")
        #expect(WorkspacesListItemsCopies.entries <= 41 * 24, "items copied \(WorkspacesListItemsCopies.entries)")
        #expect(WorkspacesListItemsCopies.entries < 500, "items copied \(WorkspacesListItemsCopies.entries)")
        // The references once: further writes into the copy, now its own, copy nothing more.
        #expect(WorkspacesListItemsCopies.references == items.tableCount)
        let copied = WorkspacesListItemsCopies.entries
        for id in ids[2000..<2040] { patched[WorkspacesListModel.rowID(id)] = .title(id) }
        #expect(WorkspacesListItemsCopies.entries == copied)
        // The last model is untouched, and both are what a dictionary would be.
        #expect(last == items)
        #expect(last.count == 5000)
        #expect(patched.count == 5001)
        #expect(last[WorkspacesListModel.rowID(ids[2000])] == .title(ids[2000]))
        #expect(patched["group.g80"] == .title("g80"))
        #expect(last["group.g80"] == nil)
        WorkspacesListItemsCopies.reset()
    }

    /// Items held in other table counts (a reserved model, an unreserved one) are equal when they hold the same items.
    @Test func equalItemsInOtherTableCountsAreEqual() {
        var reserved = WorkspacesListItems()
        reserved.reserveCapacity(5_000)
        var plain = WorkspacesListItems()
        for index in 0..<300 {
            reserved["ws.w\(index)"] = .title("\(index)")
            plain["ws.w\(index)"] = .title("\(index)")
        }
        #expect(reserved.tableCount != plain.tableCount)
        #expect(reserved == plain)
        plain["ws.w7"] = .loading
        #expect(reserved != plain)
        plain["ws.w7"] = .title("7")
        plain["ws.extra"] = .loading
        #expect(reserved != plain)
    }
}
