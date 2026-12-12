import AppKit
import CmuxNextActions
@testable import CmuxNextSidebar
import Testing

/// The Create a Space page's browser profile menu: every profile, the space's checked, then New Profile…. Its rows
/// run actions of the menu's own registry (check-menu-actions.py), and a pick runs the App's handler with the
/// profile's id.
@MainActor @Suite struct SpaceComposerProfileMenuTests {
    @Test func itListsEveryProfileWithTheSpacesCheckedAndRunsThePicks() throws {
        var picked: [String] = []
        var madeNew = 0
        let owner = SpaceComposerProfileMenu(pick: { picked.append($0) }, makeNew: { madeNew += 1 })
        let menu = owner.menu([
            .init(id: "default", name: "Default", isCurrent: false),
            .init(id: "work", name: "Work", isCurrent: true),
        ])
        #expect(menu.items.map(\.title) == ["Default", "Work", "", Strings.spaceComposerNewBrowserProfile])
        #expect(menu.items.map(\.isSeparatorItem) == [false, false, true, false])
        #expect(menu.items.prefix(2).map(\.state) == [.off, .on])
        #expect(menu.items.map { ActionRegistry.menuRun(of: $0)?.id.rawValue } == [
            "spaceComposer.browserProfile.pick.default", "spaceComposer.browserProfile.pick.work", nil,
            "spaceComposer.browserProfile.new",
        ])
        menu.performActionForItem(at: 1)
        menu.performActionForItem(at: 0)
        menu.performActionForItem(at: 3)
        #expect(picked == ["work", "default"])
        #expect(madeNew == 1)
    }

    @Test func aRebuiltMenuDropsAProfileRemovedSinceTheLastOne() {
        var picked: [String] = []
        let owner = SpaceComposerProfileMenu(pick: { picked.append($0) }, makeNew: {})
        _ = owner.menu([.init(id: "gone", name: "Gone", isCurrent: true)])
        let menu = owner.menu([.init(id: "kept", name: "Kept", isCurrent: true)])
        #expect(owner.registry.action(for: SpaceComposerProfileMenu.pickActionID(of: "gone")) == nil)
        #expect(menu.items.first?.title == "Kept")
        menu.performActionForItem(at: 0)
        #expect(picked == ["kept"])
    }
}
