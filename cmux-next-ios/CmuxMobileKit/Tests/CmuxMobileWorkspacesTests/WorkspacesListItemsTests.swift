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
}
