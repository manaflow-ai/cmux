import AppKit
import Foundation
import Testing
@testable import CmuxNextAgentPane
import CmuxNextPages

/// "im at 100% cpu rn" (Leo, 2026-11-03): 11% of the NIGHTLY's main thread was DevTools
/// `Runtime.evaluate` calls of the agent pages' host pushes. The Chats feed set every agent pane's
/// device chats on each change of the chat index, a few per turn while agents ran, and each pane's
/// page got its own evaluate, hidden or not. A pane's app-wide state pushes now go once per turn,
/// and a pane nobody can see gets them when it shows (``AgentPaneShownPushes``).
@Suite(.serialized)
@MainActor
struct AgentPaneShownPushesTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.engineStarting }
    }

    /// A New Tab page by default: only the New Tab screen draws device chats.
    private static func view(newTab: Bool = true) throws -> AgentPaneView {
        _ = NSApplication.shared
        let model = AgentPaneModel(host: NoHost(), newTab: newTab ? AgentPaneNewTab(kind: .agent) : nil)
        return try #require(AgentPaneView(model: model, source: .engine(URL(filePath: "/dev/null"))))
    }

    private static func deviceChatScripts(_ scripts: [String]) -> [String] {
        scripts.filter { $0.contains("applyDeviceChats") }
    }

    /// A few turns of the main actor, for pushes owed to a later turn.
    private static func turns() async {
        for _ in 0..<10 { await Task.yield() }
    }

    /// Each app-wide push waits while its pane is hidden and sends the newest value once on show:
    /// the attention list, Remote Control, recently closed, Now Playing, read aloud.
    @Test func eachPushWaitsWhileHiddenAndSendsTheNewestOnceOnShow() throws {
        let attention = AgentPaneAttentionTabs(), nowPlaying = AgentPaneNowPlaying(), remote = AgentPaneRemoteControl()
        var on = false
        remote.state = { .init(on: on) }
        let model = AgentPaneModel(host: NoHost(), attentionTabs: attention, newTab: AgentPaneNewTab(kind: .agent))
        let view = try #require(AgentPaneView(model: model, source: .engine(URL(filePath: "/dev/null"))))
        var scripts: [String] = []
        view.evaluateScript = { scripts.append($0) }
        var later: [@MainActor () -> Void] = []
        var hidden = true
        view.shownPushes.isHidden = { _ in hidden }
        view.shownPushes.nextTurn = { later.append($0) }
        attention.push(to: view)
        nowPlaying.push(to: view)
        remote.push(to: view)
        scripts.removeAll()
        for change in 1...5 {
            attention.items = [AgentPaneAttentionTabs.Item(tabId: "tab_\(change)", reason: "r", workspaceTitle: "w", tabTitle: "t", atMs: UInt64(change))]
            nowPlaying.track = AgentPaneNowPlaying.Track(title: "Song \(change)", artist: "A", artwork: nil, isPlaying: true, position: nil, duration: nil,
                                                         rate: 1, positionDate: Date(timeIntervalSince1970: 0), canPrevious: false, canNext: false, labels: [:])
            view.recentlyClosed = AgentPaneClosedList([AgentPaneClosedItem(id: "closed:\(change)", kind: .terminal, title: "zsh", detail: nil,
                                                                           closedAt: Date(timeIntervalSince1970: Double(change)), icon: nil, isAvailable: true)])
            on.toggle()
            remote.state = { .init(on: on) }
            for work in later { work() }
            later.removeAll()
        }
        #expect(scripts.isEmpty, "a hidden pane got \(scripts.count) push scripts")
        hidden = false
        view.shownPushes.flush(view)
        for (name, newest) in [("applyAttentionTabs", "tab_5"), ("applyNowPlaying", "Song 5"), ("applyRecentlyClosed", "closed:5"), ("applyRemoteControl", "true")] {
            let sent = scripts.filter { $0.contains(name) }
            #expect(sent.count == 1, "\(name) sent \(sent.count) times on show")
            #expect(sent.first?.contains(newest) == true, "\(name) did not send the newest value")
        }
    }

    /// A window that says it is on screen: the real seen check (``AgentPaneFramePacer/nobodySees(_:)``)
    /// then judges only where a pane sits in it, on a CI Mac with no screen as on Leo's.
    final class ShownWindow: NSWindow {
        override var occlusionState: NSWindow.OcclusionState { .visible }
    }

}
