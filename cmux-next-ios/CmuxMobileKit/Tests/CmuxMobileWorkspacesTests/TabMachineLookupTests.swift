import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// `machineOfTab` (RFD 0089): a tab key (Mac id, tab id) answers the Cloud machine its Mac's
/// tree lists for that browser tab, never another Mac's tab with the same id.
@Suite struct TabMachineLookupTests {
    static func workspace(_ id: String, mac: String, tabs: [WorkspaceTab]) -> Workspace {
        Workspace(id: id, macID: mac, title: id, directory: "", tabs: tabs, lastActivityAt: Date(timeIntervalSince1970: 0))
    }

    static func browser(_ id: String, machine: String?) -> WorkspaceTab {
        var tab = WorkspaceTab(id: id, kind: .browser, title: id, url: URL(string: "http://localhost:3000/"))
        tab.machine = machine
        return tab
    }

    @Test @MainActor func aTabKeyAnswersItsOwnMacsMachine() {
        let workspaces = [
            Self.workspace("a", mac: "mac-1", tabs: [Self.browser("t1", machine: "vm_one"), Self.browser("t2", machine: nil)]),
            Self.workspace("b", mac: "mac-2", tabs: [Self.browser("t1", machine: "vm_two")]),
        ]
        #expect(NativeBrowserTabs.machine(ofKey: NativeBrowserTabs.key(tab: "t1", macID: "mac-1"), in: workspaces) == "vm_one")
        #expect(NativeBrowserTabs.machine(ofKey: NativeBrowserTabs.key(tab: "t1", macID: "mac-2"), in: workspaces) == "vm_two")
        #expect(NativeBrowserTabs.machine(ofKey: NativeBrowserTabs.key(tab: "t2", macID: "mac-1"), in: workspaces) == nil)
        #expect(NativeBrowserTabs.machine(ofKey: NativeBrowserTabs.key(tab: "gone", macID: "mac-1"), in: workspaces) == nil)
    }
}
