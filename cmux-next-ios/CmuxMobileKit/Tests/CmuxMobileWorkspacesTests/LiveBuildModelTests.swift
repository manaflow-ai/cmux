#if os(iOS) && DEBUG
import CmuxMobileAgentChat
import CmuxMobileModel
import CmuxMobileSupport
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// Live Build on a workspace whose Mac and agent are the test's.
@MainActor
@Suite(.serialized) struct LiveBuildModelTests {
    /// An agent that says what the test tells it to.
    @MainActor private final class Agent: AgentSessionSource {
        let summary = AgentSessionSummary(id: "lb-chat", name: "chat", harness: "claude", agentName: "Claude", cwd: "~/web",
                                          workspaceTitle: "web", macName: "Mac", status: .ready, macID: "mac-studio")
        let isOffline = false
        private var continuation: AsyncStream<AgentSessionEvent>.Continuation?
        func events() -> AsyncStream<AgentSessionEvent> {
            let (stream, continuation) = AsyncStream<AgentSessionEvent>.makeStream()
            self.continuation = continuation
            return stream
        }
        func send(_ intent: AgentClientIntent) {}
        func emit(_ events: AgentSessionEvent...) { for event in events { continuation?.yield(event) } }
    }

    @MainActor private final class Voice {
        var started = 0, stopped = 0
        var voice: LiveBuildVoice {
            LiveBuildVoice(start: { _ in self.started += 1 }, stop: { self.stopped += 1 }, pane: { _, _, _ in AnyView(EmptyView()) })
        }
    }

    private let chat = WorkspaceTab(id: "lb-chat", kind: .agent, title: "Claude", harness: "claude")

    private func browser(_ id: String, _ url: String?) -> WorkspaceTab {
        WorkspaceTab(id: id, kind: .browser, title: id, url: url.flatMap(URL.init(string:)))
    }

    private func fixture(_ tabs: [WorkspaceTab]) -> (AppStore, WorkspaceTabsSource, Agent) {
        let store = AppStore.mock(), agent = Agent(), sessions = AgentSessionDirectory()
        sessions.makeSource = { _ in agent }
        store.workspaces.append(Workspace(id: "lb-ws", macID: "mac-studio", title: "web", directory: "~/web", tabs: tabs, lastActivityAt: Date()))
        return (store, WorkspaceTabsSource(store: store, workspaceID: "lb-ws", sessions: sessions), agent)
    }

    private func setTabs(_ store: AppStore, _ tabs: [WorkspaceTab]) throws {
        var workspace = try #require(store.workspace(id: "lb-ws"))
        workspace.tabs = tabs
        store.updateWorkspaces(macID: workspace.macID, rows: [workspace])
    }

    private func settle(until done: () -> Bool) async throws {
        for _ in 0 ..< 300 where !done() { try await Task.sleep(for: .milliseconds(10)) } // test: lets the chat's stream run
    }

    /// The agent opens a blank tab, then goes to its dev server; the Mac may list a tab before its address.
    @Test func aTabWhoseAddressComesLaterShows() throws {
        let (store, source, _) = fixture([chat])
        let model = try #require(LiveBuildModel(source: source, tabID: chat.id))
        try setTabs(store, [chat, browser("app", nil)])
        model.tabsChanged()
        #expect(model.shownID == nil)
        let blank = model.tabKeys
        try setTabs(store, [chat, browser("app", "http://localhost:5173/")])
        #expect(model.tabKeys != blank, "the screen hears of the address")
        model.tabsChanged()
        #expect(model.shownID == "app")
    }

    /// A prompt queued while the agent edits starts in the update that ends the edit: the edit still counts.
    @Test func anEditCountsWhenTheNextTurnAlreadyRuns() async throws {
        let (_, source, agent) = fixture([chat])
        let model = try #require(LiveBuildModel(source: source, tabID: chat.id))
        let edit = ACPToolCall(id: "e1", title: "Edit a.html", kind: .edit, status: .completed,
                               content: [.diff(path: "a.html", oldText: "a", newText: "b")], locations: [])
        try await Task.sleep(for: .milliseconds(100)) // test: the store subscribes to the agent
        agent.emit(.userMessage(text: "one", promptId: "p1", turnId: "t1", attachments: [], at: Date()), .turnStarted(turnId: "t1", at: Date()),
                   .update(.toolCall(edit)), .turnResult(turnId: "t1", status: .completed, errorText: nil, at: Date()),
                   .userMessage(text: "two", promptId: "p2", turnId: "t2", attachments: [], at: Date()), .turnStarted(turnId: "t2", at: Date()))
        try await settle { model.chat.turns.count == 2 }
        #expect(model.chat.turns.last?.status == .running)
        #expect(model.finished.edit == model.chat.turns.first?.id)
    }

    /// A command may change files with no diff to show for it; reading does not.
    @Test func aCommandCountsAsAnEditAndReadingDoesNot() async throws {
        let (_, source, agent) = fixture([chat])
        let model = try #require(LiveBuildModel(source: source, tabID: chat.id))
        func turn(_ id: String, _ kind: ACPToolCall.Kind) {
            agent.emit(.userMessage(text: id, promptId: id, turnId: id, attachments: [], at: Date()), .turnStarted(turnId: id, at: Date()),
                       .update(.toolCall(ACPToolCall(id: "\(id)-tool", title: id, kind: kind, status: .completed, content: [], locations: []))),
                       .turnResult(turnId: id, status: .completed, errorText: nil, at: Date()))
        }
        try await Task.sleep(for: .milliseconds(100)) // test: the store subscribes to the agent
        turn("read", .read)
        try await settle { model.finished.turn != nil }
        #expect(model.finished.turn != nil && model.finished.edit == nil)
        turn("command", .execute)
        try await settle { model.finished.edit != nil }
        #expect(model.finished.edit == model.chat.turns.last?.id)
    }

    /// Picking another page puts that page on screen, not only its name.
    @Test func thePickedPageIsTheOneOnScreen() async throws {
        let (_, source, _) = fixture([chat, browser("a", "http://localhost:5173/"), browser("b", "http://localhost:3000/")])
        let model = try #require(LiveBuildModel(source: source, tabID: chat.id))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIHostingController(rootView: LiveBuildAppPane(model: model))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        for id in ["a", "b", "a"] {
            model.show(id)
            let tab = try #require(model.shownTab)
            let page = try #require(source.browser(tab) as? BrowserTabModel)
            let web = page.webView
            try await settle { web.window === window }
            #expect(web.window === window, "\(id) is on screen")
        }
    }

    /// Voice follows Live Build, not a view: one start, one stop, and nothing left in memory.
    @Test func voiceStartsAndEndsOnceAndNothingIsKept() {
        let voice = Voice(), host = LiveBuildHost(voice: voice.voice)
        weak var kept: WorkspaceTabsSource?
        do {
            let (_, source, _) = fixture([chat])
            source.liveBuild = host
            kept = source
            source.startLiveBuild(chat.id)
            #expect(host.model != nil && host.coversPages)
            source.startLiveBuild(chat.id)
        }
        #expect(kept != nil, "Live Build keeps its workspace while the page under it is built again")
        #expect(voice.started == 1 && voice.stopped == 0)
        host.close()
        host.close()
        host.left()
        #expect(voice.started == 1 && voice.stopped == 1)
        #expect(!host.coversPages)
        #expect(kept == nil)
    }

    /// The app picker's menu is not built again by a chat at work.
    @Test func thePickerHoldsStill() async throws {
        let (store, source, _) = fixture([chat, browser("a", "http://localhost:5173/"), browser("b", "http://localhost:3000/")])
        let model = try #require(LiveBuildModel(source: source, tabID: chat.id))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIHostingController(rootView: LiveBuildAppPane(model: model))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await settle { MenuBuildProbe.count("liveBuild.picker") > 0 }
        try await Task.sleep(for: .milliseconds(500)) // test: the page settles
        let before = MenuBuildProbe.count("liveBuild.picker")
        #expect(before > 0)
        for tick in 1 ... 10 {
            var workspace = try #require(store.workspace(id: "lb-ws"))
            workspace.lastActivityAt = Date().addingTimeInterval(Double(tick))
            store.updateWorkspaces(macID: workspace.macID, rows: [workspace])
            try await Task.sleep(for: .milliseconds(50)) // test: one display update per publish
        }
        #expect(MenuBuildProbe.count("liveBuild.picker") == before)
    }
}
#endif
