import CmuxNextDaemon
@testable import CmuxNextCloudUI
import Foundation
import Testing

@MainActor
struct StudioCreationTests {
    @Test func draftIsLocalUntilFirstUse() throws {
        let spec = StudioCreation(StudioPreferences(), mode: .chat, agent: .claude)
        let work = spec.workspace()
        let first = try #require(work.panes.first)
        let chat = try #require(first.tabs.first)
        #expect(work.name.isEmpty)
        #expect(work.panes.count == 1)
        #expect(work.focused == first.id)
        #expect(first.selection == chat.id)
        #expect(chat.kind == .chat)
        #expect(chat.agent == .claude)
        #expect(!chat.sent)
        #expect(chat.pending == nil)
        #expect(chat.draft.isEmpty)
    }

    @Test func explicitTerminalUsesReservedIdentity() throws {
        var defaults = StudioPreferences()
        defaults.mode = .chat
        let id = StudioKey.make()
        let shell = StudioKey.make()
        let work = StudioCreation(defaults, mode: .terminal, name: " Finch ", template: "tools").workspace(id: id, shell: shell)
        let tab = try #require(work.panes.first?.tabs.first)
        #expect(work.id == id)
        #expect(work.caption == "Finch")
        #expect(work.template == "tools")
        #expect(work.panes.count == 1)
        #expect(work.focused == work.panes.first?.id)
        #expect(tab.kind == .terminal)
        #expect(tab.id == shell)
        #expect(defaults.mode == .chat)
    }

    @Test func splitKeepsDraftAndTerminalInOneWorkspace() throws {
        let spec = StudioCreation(StudioPreferences(), mode: .both, agent: .pi)
        var item = spec.workspace()
        #expect(item.panes.map(\.tabs.count) == [1, 1])
        let chat = try #require(item.panes.first?.tabs.first)
        let terminal = try #require(item.panes.last?.tabs.first)
        #expect(chat.kind == .chat && terminal.kind == .terminal)
        #expect(chat.id != terminal.id)
        #expect(item.focused == item.panes.first?.id)
        item.panes[0].tabs[0].draft = "A draft\nwith a second line"
        var layout = StudioLayout()
        layout.works = [item, spec.workspace()]
        let saved = try JSONEncoder().encode(layout)
        let restored = try JSONDecoder().decode(StudioLayout.self, from: saved)
        try #require(restored.validated())
        let work = try #require(restored.works.first)
        #expect(work.id == item.id)
        #expect(work.panes.first?.tabs.first?.draft == "A draft\nwith a second line")
        #expect(work.panes.last?.tabs.first?.id == terminal.id)
        layout.works.append(item)
        #expect(!layout.validated())
    }

    @Test func templateIsAnOperatorName() {
        for valid in ["", "base", "with-tools1", String(repeating: "a", count: 48)] {
            #expect(StudioCreation.validTemplate(valid))
        }
        for invalid in ["bad\n", "-option", "a/other", "some team", "UPPER", String(repeating: "a", count: 49)] {
            #expect(!StudioCreation.validTemplate(invalid))
        }
    }

    @Test func preparedModelIsInvisibleUntilItsOwnSnapshot() throws {
        let store = DaemonStore()
        let projection = StudioProjection()
        let item = StudioCreation(StudioPreferences()).workspace()
        let model = store.prepareWorkspace(projection.snapshot(item) { _ in "Shell" })
        #expect(store.workspaces.isEmpty)
        var layout = StudioLayout()
        layout.works = [item]
        projection.publish(layout, scope: "test", into: store, adopting: model) { _ in "Shell" }
        #expect(store.workspaces.count == 1)
        #expect(store.workspaces.first === model)
        #expect(model.key?.rawValue == item.key)
        projection.publish(layout, scope: "test", into: store) { _ in "Editor" }
        #expect(store.workspaces.first === model)
    }

    @Test func transcriptReplaysWithoutDuplicateApprovals() {
        let log = StudioLog()
        let request: StudioMessage = ["seq": 1, "kind": "approval", "turn": "turn", "id": "action"]
        log.merge([request, request], initial: true)
        #expect(log.visibleRows().count == 1)
        #expect(log.unanswered(turn: "turn")?.id == "action")
        log.merge([["seq": 3, "kind": "answer", "turn": "turn", "id": "action"]])
        #expect(log.through == 1)
        log.merge([["seq": 2, "kind": "text", "turn": "turn", "text": "Working"]])
        #expect(log.through == 3)
        #expect(log.unanswered(turn: "turn") == nil)
    }
}
