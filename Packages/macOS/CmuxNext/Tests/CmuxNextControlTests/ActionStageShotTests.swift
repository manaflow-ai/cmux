#if DEBUG
import CmuxNextControl
import Foundation
import Testing

/// The `expect` kinds of `debug.action_stages` that read the window's content (``ActionStageShot``): each kind holds
/// for the change it names and for no other, so a bench row's `local` stage is the action's own result.
@Suite struct ActionStageShotTests {
    /// Two panes: a shot knows its focused pane by identity, and any two identities do.
    private let left = ObjectIdentifier(Int.self)
    private let right = ObjectIdentifier(String.self)

    private func shot(_ pane: ObjectIdentifier?, panes: Int = 2, tab: String? = "a", tabs: [String] = ["a", "b", "c"], workspace: String? = "ws") -> ActionStageShot {
        var shot = ActionStageShot()
        shot.workspace = workspace
        shot.pane = pane
        shot.panes = panes
        shot.tab = tab
        shot.tabs = tabs
        return shot
    }

    @Test func theKeyboardInAnotherPaneOfTheWorkspaceIsAPaneFocus() {
        let before = shot(left)
        #expect(shot(right).changed("pane_focus", since: before))
        #expect(!shot(left).changed("pane_focus", since: before))
        // A split or a close moves the focus too: those are their own kinds, not a focus move.
        #expect(!shot(right, panes: 3).changed("pane_focus", since: before))
        #expect(!shot(right, workspace: "other").changed("pane_focus", since: before))
        #expect(!shot(nil).changed("pane_focus", since: before))
    }

    @Test func theSameTabsInAnotherOrderAreATabOrder() {
        let before = shot(left)
        #expect(shot(left, tabs: ["b", "a", "c"]).changed("tab_order", since: before))
        #expect(!shot(left).changed("tab_order", since: before))
        #expect(!shot(left, tabs: ["b", "a"]).changed("tab_order", since: before))
        #expect(!shot(left, tabs: ["b", "a", "d"]).changed("tab_order", since: before))
        #expect(!shot(right, tabs: ["b", "a", "c"]).changed("tab_order", since: before))
    }

    @Test func fewerTabsWithTheSameOneShownAreTabsClosed() {
        let before = shot(left)
        #expect(shot(left, tabs: ["a"]).changed("tabs_closed", since: before))
        #expect(!shot(left).changed("tabs_closed", since: before))
        // The shown tab closed: that is `tab_removed`'s.
        #expect(!shot(left, tab: "b", tabs: ["b", "c"]).changed("tabs_closed", since: before))
        #expect(shot(left, tab: "b", tabs: ["b", "c"]).changed("tab_removed", since: before))
        #expect(!shot(right, tabs: ["a"]).changed("tabs_closed", since: before))
    }

    @Test func aTabTheStripDidNotHoldIsATabAdded() {
        let before = shot(left)
        #expect(shot(left, tab: "d", tabs: ["a", "b", "c", "d"]).changed("tab_added", since: before))
        // A reopened tab may take the place of one that closed in between: the count alone does not say.
        #expect(shot(left, tabs: ["a", "b", "d"]).changed("tab_added", since: before))
        #expect(!shot(left, tabs: ["c", "b", "a"]).changed("tab_added", since: before))
        #expect(!shot(right, tabs: ["a", "b", "c", "d"]).changed("tab_added", since: before))
    }

    @Test func theKindsThatWereThereKeepTheirRules() {
        let before = shot(left)
        #expect(shot(left, workspace: "other").changed("workspace", since: before))
        #expect(!shot(left, workspace: nil).changed("workspace", since: before))
        #expect(shot(left, tab: "b").changed("tab", since: before))
        #expect(!shot(left, tab: nil).changed("tab", since: before))
        #expect(shot(left, panes: 3).changed("pane_added", since: before))
        #expect(shot(left, panes: 1).changed("pane_removed", since: before))
        var moved = shot(left), zoomed = shot(left), named = shot(left)
        moved.frame = CGRect(x: 0, y: 0, width: 300, height: 200)
        zoomed.zoomed = true
        named.name = "renamed"
        #expect(moved.changed("resized", since: before))
        #expect(!before.changed("resized", since: before))
        #expect(zoomed.changed("zoom", since: before))
        #expect(named.changed("name", since: before))
    }

    @Test func aKindItDoesNotKnowNeverApplies() {
        #expect(!shot(right, panes: 5, tab: "z", tabs: ["z"], workspace: "other").changed("sidebar", since: shot(left)))
    }
}
#endif
