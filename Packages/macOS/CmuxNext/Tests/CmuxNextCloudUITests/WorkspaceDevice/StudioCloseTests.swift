@testable import CmuxNextCloudUI
import Foundation
import Testing

@MainActor
struct StudioCloseTests {
    @Test func undoBetweenTwoTabsRestoresDraftAndPosition() throws {
        var layout = StudioLayout()
        var work = StudioCreation(layout.preferences, mode: .both).workspace()
        var middle = StudioTab(.chat, agent: .claude)
        middle.draft = "half-written"
        let last = StudioTab(.terminal, agent: .codex)
        work.panes[0].tabs += [middle, last]
        work.panes[0].selection = middle.id
        layout.works = [work]
        let closed = layout.close([middle.id], in: work.key, window: "main", at: 4)
        let record = try #require(closed)
        #expect(layout.works[0].panes[0].selection == last.id)
        #expect(layout.validated())
        let bytes = try JSONEncoder().encode(layout)
        var saved = try JSONDecoder().decode(StudioLayout.self, from: bytes)
        let token = try #require(record.token)
        let reopened = saved.reopen(token: token)
        let result = try #require(reopened)
        #expect(!result.inserted)
        #expect(result.tab == middle.key)
        #expect(result.pane == work.panes[0].key)
        #expect(result.item.panes[0].tabs.map(\.id) == work.panes[0].tabs.map(\.id))
        #expect(result.item.panes[0].tabs[1].draft == middle.draft)
        #expect(saved.reopen(token: token) == nil)
        #expect(saved.validated())
    }

    @Test func reopensOriginalSplitEvenAfterClosingAnotherWorkspace() throws {
        var layout = StudioLayout()
        var work = StudioCreation(layout.preferences, mode: .both).workspace()
        work.panes[0].down = true
        work.panes[0].fraction = 0.42
        let other = StudioCreation(layout.preferences).workspace()
        layout.works = [work, other]
        let chat = work.panes[0].tabs[0]
        let first = try #require(layout.close([chat.id], in: work.key, window: "a", at: 1)?.token)
        let second = try #require(layout.close([other.panes[0].tabs[0].id], in: other.key, window: "b", at: 2)?.token)
        #expect(layout.works[0].focused == work.panes[1].id)
        let reopened = layout.reopen(token: first)
        let result = try #require(reopened)
        #expect(result.item.panes.map(\.id) == work.panes.map(\.id))
        #expect(result.item.panes[0].fraction == 0.42)
        #expect(result.item.panes[0].down)
        #expect(layout.closed.first?.token == second)
        let reopenedWorkspace = layout.reopen(token: second)
        let full = try #require(reopenedWorkspace)
        #expect(full.inserted)
        #expect(layout.works.map(\.id) == [work.id, other.id])
        #expect(layout.validated())
    }

    @Test func restoringWholeWorkspaceKeepsTheSelectedPane() throws {
        var layout = StudioLayout()
        var work = StudioCreation(layout.preferences, mode: .both).workspace()
        work.focused = work.panes[1].id
        layout.works = [work]
        let ids = Set(work.panes.flatMap { $0.tabs.map(\.id) })
        let token = try #require(layout.close(ids, in: work.key, window: "a", at: 2)?.token)
        #expect(layout.works.isEmpty)
        let reopened = layout.reopen(token: token)
        let result = try #require(reopened)
        #expect(result.tab == work.panes[1].tabs[0].key)
        #expect(layout.validated())
    }

    @Test func oldRecordsGetStableIDsAndRejectCollisions() throws {
        var layout = StudioLayout()
        let work = StudioCreation(layout.preferences).workspace()
        layout.works = [work]
        let id = work.panes[0].tabs[0].id
        let closed = layout.close([id], in: work.key, window: "a", at: 1)
        try #require(closed != nil)
        layout.closed[0].token = nil
        layout.closed[0].tabPositions = nil
        layout.identifyClosedTabs()
        let token = try #require(layout.closed.first?.token)
        layout.identifyClosedTabs()
        #expect(layout.closed.first?.token == token)
        layout.works.append(work)
        #expect(!layout.validated())
        #expect(layout.reopen(token: token) == nil)
        #expect(layout.closed.count == 1)
        layout.works.removeAll()
        #expect(layout.reopen(token: token)?.item.id == work.id)
    }
}
