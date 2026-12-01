import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextDesign
@testable import CmuxNextPages
import CmuxNextPagesTestSupport
import CmuxNextTestSupport
import Testing

/// The chat zoom of Lawrence's 2026-11-23 film (a Chief chat beside a browser pane): the chat's page on the Chromium
/// engine draws in Chromium's child window, which the pane's moving clip does not cut. A pane that shows that chat does
/// not ride: a zoom or an unzoom of it shows in one frame, so the panes under it never show through it. The same chat
/// on WebKit (in its own layer) rides, and so does the chat on Chromium once its page is layer hosted (`CEFLayerHosting`,
/// as a browser pane's page): the clip cuts it (Lawrence 2026-11-28, ask-a9b8547676: "animation is missing when i cmd
/// shift enter on a chat thread?"). So does a chat that Chromium draws in the pane's view tree (in-tree pages): the clip
/// cuts it as it cuts the WebKit chat.
@MainActor @Suite(.closesItsWindows, .serialized)
struct PaneContentRidesChatInChromiumTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    /// A pane content's area that shows a chat on the Chromium engine (`chromium` true) or on WebKit, laid out.
    private func chatPane(chromium: Bool, hosted: Bool = false) async throws -> (content: NSView, chat: AgentPaneView, folder: URL) {
        let engine = FakeChromiumHosting()
        engine.onMade = { $0.drawsInHostLayer = hosted }
        return try await chatPane(hosting: chromium ? engine : nil)
    }

    /// A pane content's area that shows a chat on `hosting`'s Chromium pages, or on WebKit when nil, laid out.
    private func chatPane(hosting: FakeChromiumHosting?) async throws -> (content: NSView, chat: AgentPaneView, folder: URL) {
        let chromium = hosting != nil
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appending(path: "chat-rides-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "index.html")
        try Data("<html><body><textarea></textarea></body></html>".utf8).write(to: file)
        let chat = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost()), source: .bundled(file), pageHost: true,
                                              testRoot: true, chromium: hosting))
        if let start = chat.page?.chromiumStart { await start.value }
        let content = NSView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        let area = PaneContentAreaView(frame: content.bounds)
        content.addSubview(area)
        chat.frame = area.bounds
        area.addSubview(chat)
        chat.layoutSubtreeIfNeeded()
        #expect(chat.debugShowsChromium == chromium, "SETUP: the chat does not show on the engine asked for")
        return (content, chat, folder)
    }

    @Test func aPaneWhoseChatDrawsInChromiumsWindowDoesNotRide() async throws {
        let (content, chat, folder) = try await chatPane(chromium: true)
        defer { chat.close(); try? FileManager.default.removeItem(at: folder) }
        #expect(!content.paneRidesCommitMotion,
                "a pane that shows a chat in Chromium's window rides: the move's clip does not cut that window, and the panes under it show through")
    }

    /// The New Tab zoom of the try2 28e6e3ba zoom grid (2026-11-28, other Mac, 120 fps): with in-tree pages on, the
    /// New Tab chat zoomed and unzoomed in one frame, while each browser pane beside it, in tree too, zoomed for 0.27 s
    /// and unzoomed for 0.20 s. Chromium draws an in-tree page in the pane's own view tree, so the move's clip cuts it:
    /// a pane that shows it rides. A page that fell back to Chromium's window (`CEFInTreeHosting.fellBack`) does not
    /// ride again.
    @Test func aPaneWhoseChatChromiumDrawsInTheViewTreeRides() async throws {
        let hosting = FakeChromiumHosting()
        hosting.onMade = { $0.drawsInOwnWindow = false }
        let (content, chat, folder) = try await chatPane(hosting: hosting)
        defer { chat.close(); try? FileManager.default.removeItem(at: folder) }
        let page = try #require(hosting.made.first, "SETUP: no Chromium page was made for the chat")
        #expect(content.paneRidesCommitMotion,
                "a pane whose chat Chromium draws in the pane's view tree does not ride: its zoom and unzoom show in one frame")
        page.drawsInOwnWindow = true
        #expect(!content.paneRidesCommitMotion,
                "a pane whose chat fell back to Chromium's window rides: the move's clip does not cut that window")
    }

    @Test func aPaneWhoseChatDrawsInItsOwnLayerRides() async throws {
        let (content, chat, folder) = try await chatPane(chromium: false)
        defer { chat.close(); try? FileManager.default.removeItem(at: folder) }
        #expect(content.paneRidesCommitMotion, "a pane that shows a chat on WebKit does not ride")
    }

    @Test func aPaneWhoseChatIsLayerHostedInChromiumRides() async throws {
        let (content, chat, folder) = try await chatPane(chromium: true, hosted: true)
        defer { chat.close(); try? FileManager.default.removeItem(at: folder) }
        #expect(content.paneRidesCommitMotion,
                "a pane that shows a layer hosted Chromium chat does not ride: its Cmd-Shift-Enter zoom shows in one frame")
    }
}
