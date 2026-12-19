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
        panes.storeTabID = { $0 == key ? storeTab : nil }
        return panes
    }

    @Test func stateNamesTheStoreTab() throws {
        let panes = Self.panes(storeTab: "tab_9a1c")
        #expect(panes.state(tab: Self.key)["store_tab"] as? String == "tab_9a1c")
        let all = try #require(panes.state(tab: nil)["tabs"] as? [String: [String: Any]])
        #expect(all[Self.key]?["store_tab"] as? String == "tab_9a1c")
    }

    @Test func everyTabParameterTakesTheStoreTab() throws {
        let panes = Self.panes(storeTab: "tab_9a1c")
        #expect(panes.state(tab: "tab_9a1c")["error"] == nil)
        #expect(panes.state(tab: "tab_9a1c")["phase"] as? String == "empty")
        #expect(panes.tree(tab: "tab_9a1c")["nodes"] != nil)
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
    }
}
