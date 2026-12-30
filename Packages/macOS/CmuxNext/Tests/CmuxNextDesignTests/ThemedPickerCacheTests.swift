import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct ThemedPickerCacheTests {
    @Test func skipsMenuRebuildWhenTitlesMatchAndPreservesDuplicateTitles() throws {
        var selection = "a"
        let initialChoices: [ThemedPicker<String>.Choice] = [
            .init(id: "a", title: "Alpha"),
            .init(id: "b", title: "Beta"),
            .init(id: "c", title: "Beta"),
        ]
        let popup = ThemedPopUpButton(frame: .zero, pullsDown: false)
        let target = ThemedPickerTarget()
        popup.target = target
        popup.action = #selector(ThemedPickerTarget.chose(_:))

        ThemedPicker.apply(to: popup, coordinator: target, choices: initialChoices, selection: selection,
                           identifier: "cmux.test.picker") { selection = $0 }
        #expect(target.menuRebuildCount == 1)
        #expect(popup.numberOfItems == 3)
        #expect(popup.indexOfSelectedItem == 0)
        #expect(popup.accessibilityIdentifier() == "cmux.test.picker")
        let firstItem = try #require(popup.menu?.item(at: 0))
        let thirdItem = try #require(popup.menu?.item(at: 2))

        // Repeat with identical titles and same selection: zero rebuild, same NSMenuItem instances.
        ThemedPicker.apply(to: popup, coordinator: target, choices: initialChoices, selection: selection,
                           identifier: "cmux.test.picker") { selection = $0 }
        #expect(target.menuRebuildCount == 1)
        #expect(popup.menu?.item(at: 0) === firstItem)
        #expect(popup.menu?.item(at: 2) === thirdItem)

        // Changing selection only updates selected index without rebuilding the menu.
        selection = "c"
        ThemedPicker.apply(to: popup, coordinator: target, choices: initialChoices, selection: selection,
                           identifier: "cmux.test.picker") { selection = $0 }
        #expect(target.menuRebuildCount == 1)
        #expect(popup.indexOfSelectedItem == 2)
        #expect(popup.menu?.item(at: 0) === firstItem)
        #expect(popup.menu?.item(at: 2) === thirdItem)

        // Missing selection clears selected index without rebuilding menu.
        selection = "missing"
        ThemedPicker.apply(to: popup, coordinator: target, choices: initialChoices, selection: selection,
                           identifier: "cmux.test.picker") { selection = $0 }
        #expect(target.menuRebuildCount == 1)
        #expect(popup.indexOfSelectedItem == -1)

        // Changing a title or count invalidates and rebuilds menu cleanly.
        selection = "b"
        let updatedChoices: [ThemedPicker<String>.Choice] = [
            .init(id: "a", title: "Alpha"),
            .init(id: "b", title: "Gamma"),
        ]
        ThemedPicker.apply(to: popup, coordinator: target, choices: updatedChoices, selection: selection,
                           identifier: "cmux.test.picker") { selection = $0 }
        #expect(target.menuRebuildCount == 2)
        #expect(popup.numberOfItems == 2)
        #expect(popup.indexOfSelectedItem == 1)
        #expect(popup.itemTitle(at: 1) == "Gamma")

        // Selecting an item invokes the latest binding closure.
        popup.selectItem(at: 0)
        target.chose(popup)
        #expect(selection == "a")
    }
}
