#if os(iOS) && canImport(CmuxMobileLinkFFI)
import CmuxMobileLinkFFI
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// A terminal's size counts on the Mac only while the person looks at it (PROTOCOL.md, "Terminal
/// size claims"; Aziz, 2026-12-05: every path where the terminal is no longer in front of the
/// person gives the Mac its grid back). Its own chat face and every sheet, alert or dialog of its
/// workspace cover it.
@MainActor @Suite(.serialized)
struct TerminalCoveredTests {
    typealias Rig = TerminalChatToggleTests

    @Test func theChatFaceCoversItsTerminal() throws {
        let (_, source) = Rig.make(Rig.PairBackend(listings: [Rig.watch]),
                                   tabs: [Rig.terminal("s1", agent: "claude-code", session: "h-1")])
        let workspace = try #require(source.workspace)
        let tab = try #require(source.workspaceTab("s1"))
        #expect(!source.coversTerminal(tab, in: workspace))
        // Show Chat kept the terminal built at opacity 0, settled: it went on claiming the Mac's pane.
        source.swapTerminalChat("s1", to: .chat)
        #expect(source.coversTerminal(tab, in: workspace))
        source.swapTerminalChat("s1", to: .terminal)
        #expect(!source.coversTerminal(tab, in: workspace))
    }

    @Test func aSheetThatTakesTheScreenCoversTheTerminal() throws {
        let (_, source) = Rig.make(Rig.PairBackend(), tabs: [Rig.terminal("s1", agent: nil, session: nil),
                                                             Rig.terminal("s2", agent: nil, session: nil)])
        let workspace = try #require(source.workspace)
        let tab = try #require(source.workspaceTab("s1"))
        let sheets: [(String, (Bool) -> Void)] = [
            ("Command Palette", { source.palette = $0 ? .actions : nil }),
            ("New Agent Chat With…", { source.choosingAgent = $0 }),
            ("Screen Sharing", { source.showingScreenSharing = $0 }),
            ("Move Tab to Workspace…", { source.movingTab = $0 ? tab : nil }),
            ("Add Tab to Group…", { source.addingToGroupTab = $0 ? tab : nil }),
            ("Rename Tab…", { source.renamingTab = $0 ? tab : nil }),
            ("Fork Conversation", { source.forkingTab = $0 ? tab : nil }),
        ]
        for (name, show) in sheets {
            #expect(!source.coversTerminal(tab, in: workspace), "\(name): covered before it opened")
            show(true)
            #expect(source.coversTerminal(tab, in: workspace), "\(name) over the terminal kept its size on the Mac")
            show(false)
        }
        #expect(!source.coversTerminal(tab, in: workspace))
    }
}
#endif
