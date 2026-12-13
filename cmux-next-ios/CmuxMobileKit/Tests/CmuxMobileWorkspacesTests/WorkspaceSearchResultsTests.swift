import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// The Search tab's results (``WorkspaceSearchResults``): suggestions with an empty field, the
/// Workspaces list's own matching across every Mac with a query, and nothing when nothing matches.
@Suite struct WorkspaceSearchResultsTests {
    let macs = [MacDevice(id: "studio", name: "Studio", isOnline: true),
                MacDevice(id: "air", name: "Air", isOnline: false)]

    private func ws(_ id: String, mac: String = "studio", branch: String? = nil, age: TimeInterval = 0,
                    waiting: Bool = false, tabs: [WorkspaceTab] = []) -> Workspace {
        Workspace(id: id, macID: mac, title: id, directory: "~/src/\(id)", branch: branch, tabs: tabs,
                  lastActivityAt: Date(timeIntervalSince1970: 10_000 - age), needsAttention: waiting)
    }

    @Test func emptyFieldSuggestsNeedsYouThenTheMostRecentOnlineWorkspaces() {
        var rows = (0..<12).map { ws("w\($0)", age: TimeInterval($0)) }
        rows.append(ws("asks", age: 50, waiting: true))
        rows.append(ws("sleeping", mac: "air"))
        let results = WorkspaceSearchResults(macs: macs, workspaces: rows, query: "  ")
        #expect(!results.isSearching)
        #expect(results.sections.map(\.kind) == [.needsYou, .recent])
        #expect(results.sections[0].rows.map(\.id) == ["asks"])
        #expect(results.sections[1].rows.map(\.id) == (0..<WorkspaceSearchResults.recentLimit).map { "w\($0)" })
        // No offline Mac's rows among the suggestions.
        #expect(!results.sections.flatMap(\.rows).contains { $0.id == "sleeping" })
    }

    @Test func queryMatchesNameBranchFolderAndMacAcrossMacs() {
        let rows = [ws("cmux", branch: "main"), ws("site", branch: "feat-search"), ws("notes"), ws("old-search", mac: "air")]
        let results = WorkspaceSearchResults(macs: macs, workspaces: rows, query: "search")
        #expect(results.isSearching)
        #expect(results.sections.map(\.kind) == [.workspaces, .offline])
        #expect(results.sections[0].rows.map(\.id) == ["site"])
        #expect(results.sections[1].rows.map(\.id) == ["old-search"])
        #expect(results.sections[1].rows.first?.status == .offline)
        #expect(results.sections[1].rows.first?.offlineMacName == "Air")
        // Two Macs in the team: rows name theirs.
        #expect(results.sections[0].rows.first?.macName == "Studio")
        // A Mac's name finds its workspaces.
        let byMac = WorkspaceSearchResults(macs: macs, workspaces: rows, query: "studio")
        #expect(Set(byMac.sections.flatMap(\.rows).map(\.id)) == ["cmux", "site", "notes"])
    }

    @Test func agentChatMatchSaysWhichChat() {
        let chat = WorkspaceTab(id: "t1", kind: .agent, title: "Fix the search tab focus")
        let rows = [ws("cmux", tabs: [chat]), ws("other")]
        let results = WorkspaceSearchResults(macs: macs, workspaces: rows, query: "focus")
        #expect(results.count == 1)
        #expect(results.sections.first?.rows.first?.matchedChat == "Fix the search tab focus")
        // A match on the row itself needs no chat line.
        let own = WorkspaceSearchResults(macs: macs, workspaces: rows, query: "cmux")
        #expect(own.sections.first?.rows.first?.matchedChat == nil)
    }

    @Test func aTaskTheStatusLineShowsNeedsNoChatLine() {
        // A waiting agent's task is on the row already ("Claude is waiting · Refactor transport layer").
        let waiting = WorkspaceTab(id: "t1", kind: .agent, title: "Refactor transport layer", agentStatus: .waiting)
        let results = WorkspaceSearchResults(macs: macs, workspaces: [ws("cmux", waiting: true, tabs: [waiting])], query: "transport")
        #expect(results.count == 1)
        #expect(results.sections.first?.kind == .needsYou)
        #expect(results.sections.first?.rows.first?.matchedChat == nil)
    }

    @Test func noMatchIsEmptyAndSearching() {
        let results = WorkspaceSearchResults(macs: macs, workspaces: [ws("cmux")], query: "zzz")
        #expect(results.isEmpty)
        #expect(results.isSearching)
        #expect(results.query == "zzz")
    }

    @Test func noWorkspacesIsEmptyAndNotSearching() {
        let results = WorkspaceSearchResults(macs: macs, workspaces: [], query: "")
        #expect(results.isEmpty)
        #expect(!results.isSearching)
    }
}
