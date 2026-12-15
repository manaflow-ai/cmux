import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileLive

/// A terminal tab says which of the Mac's terminals it shows, so the same terminal under another
/// surface number (the Mac's daemon restarted: surface 7, then 6428) reads as the same tab.
@Suite struct DaemonTreeTerminalIDTests {
    static func tree(surface: Int, tab fields: String) throws -> DaemonTree {
        let reply = #"""
        {"id":"1","ok":true,"data":{"workspaces":[
          {"id":1,"key":"wk1","name":"main","screens":[{"active":true,"active_pane":4,"panes":[{"id":4,"active_tab":0,"tabs":[
            {"surface":\#(surface),"kind":"pty","title":"zsh","dead":false\#(fields)},
            {"surface":11,"kind":"conversation","title":"","conversation":{"agent_session":{"host":"install:x","session":"sess-a","harness":"claude"}}}]}]}]}
        ]}}
        """#
        return try DaemonTree(reply: Data(reply.utf8), macID: "mac")
    }

    static func terminal(_ tree: DaemonTree) throws -> WorkspaceTab {
        try #require(tree.workspaces.first?.tabs.first { $0.kind == .terminal })
    }

    @Test func theSameTerminalUnderAnotherSurfaceNamesTheSameTerminal() throws {
        let before = try Self.terminal(Self.tree(surface: 7, tab: #","terminal_id":"t7","terminal_resource_id":"term_769c""#))
        let after = try Self.terminal(Self.tree(surface: 6428, tab: #","terminal_id":"t7","terminal_resource_id":"term_769c""#))
        #expect(before.id == "s7")
        #expect(after.id == "s6428")
        #expect(before.terminalID == "term_769c")
        #expect(after.terminalID == before.terminalID)
    }

    @Test func aMacWithNoResourceIDNamesTheTerminalByItsID() throws {
        #expect(try Self.terminal(Self.tree(surface: 7, tab: #","terminal_id":"t7""#)).terminalID == "t7")
    }

    @Test func aTabWithNoTerminalNamedSaysNone() throws {
        let tree = try Self.tree(surface: 7, tab: "")
        #expect(try Self.terminal(tree).terminalID == nil)
        #expect(tree.workspaces.first?.tabs.first { $0.kind == .agent }?.terminalID == nil)
    }
}
