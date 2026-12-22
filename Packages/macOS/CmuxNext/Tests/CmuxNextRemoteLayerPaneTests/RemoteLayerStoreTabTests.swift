import CmuxNextControl
@testable import CmuxNextRemoteLayerPane
import CmuxNextSettings
import Foundation
import Testing

/// `cmux tab` commands know a helper's tab by its store tab's id, not by the key `helper open` prints: the skill's
/// `cmux tab TAB close` with that key answered "no tab matches" (the pane app campaign, every app). `helper state`
/// now prints each tab's `store_tab`, and every `tab` parameter of `remoteLayer.*` takes either name.
@MainActor @Suite struct RemoteLayerStoreTabTests {
    static let key = "local-page:remote-layer:5E1F"

    static func panes(storeTab: String?) -> RemoteLayerPanes {
        let panes = RemoteLayerPanes(approvals: RemoteLayerHelperApprovals(storage: .memory()))
        _ = panes.session(for: key)
        // As the app's tab store says it: at once for a tab of the app only, with the daemon's reply for a store tab.
        panes.place(key, as: storeTab == nil ? .appOnly : .creating)
        if let storeTab { panes.place(key, as: .tab(storeTab, lasting: true)) }
        return panes
    }

    @Test func stateNamesTheStoreTab() throws {
        let panes = Self.panes(storeTab: "tab_9a1c")
        #expect(panes.state(tab: Self.key)["store_tab"] as? String == "tab_9a1c")
        let all = try #require(panes.state(tab: nil)["tabs"] as? [String: [String: Any]])
        #expect(all[Self.key]?["store_tab"] as? String == "tab_9a1c")
    }

    @Test func everyTabParameterTakesTheStoreTab() async throws {
        let panes = Self.panes(storeTab: "tab_9a1c")
        #expect(panes.state(tab: "tab_9a1c")["error"] == nil)
        #expect(panes.state(tab: "tab_9a1c")["phase"] as? String == "empty")
        #expect(panes.tree(tab: "tab_9a1c")["nodes"] != nil)
        #expect(await panes.shot(tab: "tab_9a1c")["code"] as? String == "no_picture", "the tab is found, and its helper is not running")
        #expect(panes.restart(tab: "tab_9a1c")["error"] == nil)
        #expect(panes.quit(tab: "tab_9a1c")["error"] == nil)
        #expect(panes.state(tab: "tab_other")["error"] as? String == "no remote layer tab tab_other")
    }

    /// An app-only tab (or one the daemon has not made yet) has no store tab: `store_tab` is null, not missing.
    @Test func anAppOnlyTabSaysNull() throws {
        let reply = try RemoteLayerControlMethods.answer(Self.panes(storeTab: nil).state(tab: Self.key))
        guard case .object(let fields) = reply else {
            Issue.record("the state is not an object")
            return
        }
        #expect(fields["store_tab"] == .null)
        #expect(fields["link"] == .null)
    }

    /// `cmux helper state` said `store_tab` at first and `-` after `cmux helper restart`: the id was looked up among
    /// the panes on screen. It is what the tab store said, whatever is shown and whatever the helper does.
    @Test func theStoreTabOutlivesARestartAndAHiddenPane() throws {
        let panes = Self.panes(storeTab: "tab_9a1c")
        panes.tabLink = { "cmux-dev-x://tab/\($0)" }
        _ = panes.restart(tab: Self.key)
        _ = panes.quit(tab: "tab_9a1c")
        let state = panes.state(tab: Self.key)
        #expect(state["store_tab"] as? String == "tab_9a1c")
        #expect(state["link"] as? String == "cmux-dev-x://tab/tab_9a1c")
        panes.close(Self.key)
        #expect(panes.state(tab: "tab_9a1c")["error"] != nil)
    }

    /// Another machine's tab is named, but has no link: this cmux never starts its helper again from one.
    @Test func anotherMachinesTabHasNoLink() {
        let panes = Self.panes(storeTab: nil)
        panes.place(Self.key, as: .tab("tab_far", lasting: false))
        #expect(panes.state(tab: Self.key)["store_tab"] as? String == "tab_far")
        #expect(panes.state(tab: Self.key)["link"] is NSNull)
    }
}
