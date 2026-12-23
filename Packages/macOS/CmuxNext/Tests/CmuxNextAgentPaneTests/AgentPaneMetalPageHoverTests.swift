import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import CmuxNextPages
import CmuxNextSettings
import Foundation
import Testing

#if DEBUG || CMUX_BENCH_HOOKS
/// The page brings its own hover cards up beside the links and chips the app draws (webviews metalRows/AppHover.tsx): what it is told
/// of the pointer for that. Metal showed no card at all.
@MainActor @Suite("Metal transcript, the page's hover cards", .serialized)
struct AgentPaneMetalPageHoverTests {
    private typealias Replay = AgentPaneMetalPageReplay
    private typealias Reader = AgentPaneMetalPageReaderTests
    private typealias Room = AgentPaneMetalPageRoomTests
    private typealias Page = AgentPaneMetalPageMarkdownTests
    private typealias Solo = AgentPaneMetalSoloTests
    private typealias Json = [String: Any]

    private static let words: [Any] = ["Read ", ["t": "how oaks drink", "chip": "web", "href": "https://example.com/oaks"],
                                       " and ask ", ["t": "Water the beds", "chip": "session", "press": "session:chat-beds"], "."]
    private static let rows: [Json] = [Room.row("m", "received", ["label": "shed", "word": "The beds are ready.", "tone": 1, "toggle": "open", "sender": "Open shed's chat"]),
                                       Room.row("read", "line", ["label": "Read beds.md", "icon": "tool.read", "facts": [["at": [5, 12], "value": "/garden/beds.md", "code": true]]]),
                                       Room.row("drew", "line", ["label": "Drew the beds", "icon": "tool.read", "pictures": [["src": "", "id": "held:beds", "alt": "Drew the beds", "w": 880, "h": 520,
                                                                                                                              "press": "pic:held:beds"] as Json]]),
                                       Page.reply("r", [Page.paragraph(words)]),
                                       Page.reply("more", (0..<60).map { Page.paragraph("Bed \($0)") })]

    /// A chat with a sender's name, a file's, a call's picture, a site's link and a chat's chip at its top, in a pane with Metal only or side by side.
    private func open(solo: Bool = true) async throws -> (Replay, URL) {
        let file = FileManager.default.temporaryDirectory.appending(path: "metal-hover-\(UUID().uuidString).json")
        let chat = try Replay(nil, solo: solo ? Solo.store(file: file) : nil)
        chat.pane.setFrameSize(Solo.frame.size)
        try #require(chat.pane.page).frame = Solo.frame
        await chat.takes(try Reader.whole(Self.rows, session: chat.session, list: 1))
        // The reader's own scroll: no other takes the view from the chat's end, where none of these are.
        chat.side.view.surface.viewport.setOffset(0, byReader: true)
        scroll(chat, to: 0)
        return (chat, file)
    }

    private func scroll(_ chat: Replay, to offset: Double) {
        chat.side.view.surface.viewport.setOffset(offset, byReader: false)
        chat.side.view.setNeedsRedraw()
        chat.frame()
    }

    /// The links and chips on screen, top to bottom.
    private func anchors(_ chat: Replay) throws -> [TranscriptAnchor] {
        let viewport = chat.side.view.surface.viewport
        return try viewport.frame().blocks.flatMap { visible in
            try visible.block.anchors.map { try #require(viewport.anchor(at: CGPoint(x: $0.rect.midX, y: CGFloat(visible.y) + $0.rect.midY))) }
        }
    }

    private func hovering(_ chat: Replay, _ key: JSONValue) async {
        _ = try? await chat.pane.pageEvents?.call(AgentPageOps.namespace + "pane.metalRows", params: .object(["hovering": key]), context: Replay.context)
    }

    /// The page hears of a link or a chip once, as the pointer comes on it, with the box it is drawn in and what a press there does.
    @Test(.timeLimit(.minutes(1))) func thePageHearsWhatThePointerIsOn() async throws {
        let (chat, file) = try await open()
        defer { try? FileManager.default.removeItem(at: file) }
        let view = chat.side.view, on = try anchors(chat)
        var keys: Set<String> = []
        for (anchor, press) in zip(on, ["sender", "facts:0", "pic:held:beds", "link:https://example.com/oaks", "session:chat-beds"]) {
            let at = CGPoint(x: anchor.rect.midX, y: anchor.rect.midY)
            view.onPointer?(.moved(at))
            view.onPointer?(.moved(CGPoint(x: at.x + 1, y: at.y)))
            let said = try #require(try await chat.said("hover") as? Json), place = try #require(said["on"] as? Json)
            #expect(place["press"] as? String == press && place["id"] as? String == anchor.id.item)
            #expect(place["from"] as? [Double] == AgentPaneMetalPageRows.onPage(anchor.rect, of: view, in: chat.pane))
            let foot = AgentPaneMetalPageRows.onPage(CGRect(x: 0, y: anchor.foot, width: 0, height: 0), of: view, in: chat.pane)[1]
            #expect(place["foot"] as? Double == foot && said["card"] == nil)
            let point = AgentPaneMetalPageRows.onPage(CGRect(origin: at, size: .zero), of: view, in: chat.pane)
            #expect([said["x"], said["y"]].map { $0 as? Double } == [point[0], point[1]])
            keys.insert(try #require(place["key"] as? String))
        }
        #expect(on.count == 5 && keys.count == 5)
        // The words after them are nothing the page has a card for.
        view.onPointer?(.moved(CGPoint(x: 700, y: 500)))
        let off = try #require(try await chat.said("hover") as? Json)
        #expect(off["on"] == nil && off["still"] == nil)
    }

    /// While a card is up the page hears each move and where that link is now, and once the reader scrolls that it is gone.
    @Test(.timeLimit(.minutes(1))) func aCardStaysByItsLink() async throws {
        let (chat, file) = try await open()
        defer { try? FileManager.default.removeItem(at: file) }
        let view = chat.side.view, link = try #require(try anchors(chat).first { $0.pointed.link != nil }), at = CGPoint(x: link.rect.midX, y: link.rect.midY)
        view.onPointer?(.moved(at))
        let came = try #require(try await chat.said("hover") as? Json)
        let first = try #require(came["on"] as? Json), key = try #require(first["key"] as? String)
        await hovering(chat, .string(key))
        view.onPointer?(.moved(CGPoint(x: at.x, y: at.y + 60)))
        let away = try #require(try await chat.said("hover") as? Json)
        #expect(away["on"] == nil && (away["card"] as? Json)?["key"] as? String == key)
        // What is over it grew: nobody moved the pointer.
        scroll(chat, to: 12)
        let moved = try #require(try await chat.said("hover") as? Json)
        let was = try #require(first["from"] as? [Double]), now = try #require((moved["card"] as? Json)?["from"] as? [Double])
        #expect(moved["still"] as? Bool == true && abs(now[1] - was[1] + 12) < 0.02 && now[0] == was[0])
        view.onPointer?(.scrolled)
        #expect(try await chat.said("hover") is NSNull)
        // Nothing is on it and no card is up: the page is told nothing more of that.
        var said: [String] = []
        chat.pane.evaluateScript = { said.append($0) }
        view.onPointer?(.scrolled)
        view.onPointer?(.pressed(CGPoint(x: 700, y: 500)))
        view.onPointer?(.left(.zero))
        #expect(!said.contains { $0.contains("\"hover\"") })
    }

    /// Side by side the page's own transcript is there for its own cards.
    @Test(.timeLimit(.minutes(1))) func sideBySideThePageHearsNothing() async throws {
        let (chat, file) = try await open(solo: false)
        defer { try? FileManager.default.removeItem(at: file) }
        var said: [String] = []
        chat.pane.evaluateScript = { said.append($0) }
        for anchor in try anchors(chat) { chat.side.view.onPointer?(.moved(CGPoint(x: anchor.rect.midX, y: anchor.rect.midY))) }
        #expect(!said.contains { $0.contains("\"hover\"") })
    }
}
#endif
