import Testing
@testable import CmuxNextAgentPanePlacement

/// Leo, 2026-12-08: "me clicking the subagent does not show it". A subagent's chip ("started working", a task
/// notification, a tray line) asks for its pane; when that pane is open already, the app only focused it, and a pane
/// whose page shows the chat by now (Escape, a page built again) kept showing the chat. The person's open now hands
/// the open tab its subagent again, then focuses it.
@Suite
@MainActor
struct AgentSubagentPanesShowAgainTests {
    @MainActor
    final class Recorder {
        var open: Set<String> = []
        var places = 0
        var focused: [String] = []
        var revealed: [(key: String, reveal: String)] = []

        var hooks: AgentSubagentPanes.Hooks {
            AgentSubagentPanes.Hooks(
                isOpen: { [unowned self] key in self.open.contains(key) },
                focus: { [unowned self] key, _ in self.focused.append(key) },
                reveal: { [unowned self] key, reveal in self.revealed.append((key, reveal)) },
                place: { [unowned self] _, _, created, finished in
                    self.places += 1
                    let key = "tab-\(self.places)"
                    self.open.insert(key)
                    created(key)
                    finished(true)
                    return true
                },
                again: { _ in },
                watchUser: { _ in {} }
            )
        }
    }

    @Test func aClickOnAnOpenSubagentShowsItInItsTabAgain() {
        let panes = AgentSubagentPanes()
        let recorder = Recorder()
        #expect(panes.open("feed", focus: false, chat: "chat", hooks: recorder.hooks))
        #expect(recorder.revealed.isEmpty, "a new pane gets its subagent with its handshake")
        #expect(panes.open("feed", focus: true, chat: "chat", hooks: recorder.hooks))
        #expect(recorder.places == 1, "no second pane")
        #expect(recorder.revealed.map { $0.key } == ["tab-1"])
        #expect(recorder.revealed.map { $0.reveal } == [AgentSubagentPanes.reveal("feed")])
        #expect(recorder.focused == ["tab-1"])
    }

    /// Before #78037 an unfocused open of an open subagent tab revealed its subagent there too; #78037 dropped that,
    /// outside Leo's ask. It reveals again and leaves focus where it is.
    @Test func anUnfocusedOpenOfAnOpenTabRevealsWithoutFocus() {
        let panes = AgentSubagentPanes()
        let recorder = Recorder()
        #expect(panes.open("feed", focus: true, chat: "chat", hooks: recorder.hooks))
        recorder.focused.removeAll()
        recorder.revealed.removeAll()
        #expect(panes.open("feed", focus: false, chat: "chat", hooks: recorder.hooks))
        #expect(recorder.places == 1, "no second pane")
        #expect(recorder.revealed.map { $0.key } == ["tab-1"])
        #expect(recorder.revealed.map { $0.reveal } == [AgentSubagentPanes.reveal("feed")])
        #expect(recorder.focused.isEmpty, "the chat keeps focus")
    }
}
