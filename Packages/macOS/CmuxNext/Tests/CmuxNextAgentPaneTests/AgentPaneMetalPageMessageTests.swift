import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import CmuxNextPages
import Foundation
import Testing

#if DEBUG || CMUX_BENCH_HOOKS
/// What stands under an opened message besides its words (IncomingMessageCard.tsx, SentMessageLine.tsx): Details or Raw, and the
/// editor of a reply. The page's rows left all of it out, so Metal opened a message to its words alone.
@MainActor @Suite("Metal transcript, what an opened message holds", .serialized)
struct AgentPaneMetalPageMessageTests {
    private typealias Replay = AgentPaneMetalPageReplay
    private typealias Reader = AgentPaneMetalPageReaderTests
    private typealias Room = AgentPaneMetalPageRoomTests
    private typealias Solo = AgentPaneMetalSoloTests
    private typealias Json = [String: Any]

    private static let line = Room.row("m", "received", ["label": "shed", "tone": 1, "toggle": "open", "open": true])
    private static let words = Room.row("m:body", "body", ["text": "Water the beds."])
    private static let after = Room.row("n", "line", ["label": "Read bed.md", "icon": "tool.read", "above": 8])

    private static func details(_ fields: Json) -> Json {
        Room.row("m:details", "note", (["look": "details", "label": "Details", "toggle": "details", "above": 16] as Json).merging(fields) { $1 })
    }

    /// How far the next row's words stand under the message's card, with what stands between.
    private func drop(_ between: [Json]) throws -> Double {
        let view = try #require(MetalTranscriptNSView(presenter: MacAgentPanePresenter()))
        view.setFrameSize(NSSize(width: 800, height: 600))
        view.setItems(try Room.list([Self.line, Self.words] + between + [Self.after]).whole.items)
        let document = view.surface.document
        for block in 0..<document.blockCount { _ = document.laidBlock(block) }
        let next = document.firstBlock(ofItem: between.count + 2)
        return document.top(of: next) + Double(try #require(document.laidBlock(next).block.lines.first).origin.y) - document.top(of: document.firstBlock(ofItem: 2))
    }

    /// The line's box is 20 tall, 16 under the card, and a one-line row's words 21 under its own top, 8 under what is over it.
    @Test func theNextRowStandsWhereThePageHasIt() throws {
        let line = 16.0 + 20, next = 8.0 + 21, card = 2.0 + 70
        let closed = try drop([Self.details([:])])
        #expect(closed == line + next)
        // Raw opens to rows of its own, right under it.
        let raw = try drop([Self.details(["open": true])])
        #expect(raw == line + next)
        // Three lines in their card, 2 under the line's box.
        let long = try drop([Self.details(["open": true, "text": "one\ntwo\nthree"])])
        #expect(long == line + card + next)
    }

    /// What came of a reply, under its message: small words of their own, 16 a line.
    @Test func whatCameOfAReplyIsOneSmallLine() throws {
        let under = try drop([Room.row("m:note", "note", ["look": "aside", "label": "Replied", "above": 4])]), row = 4.0 + 16, next = 8.0 + 21
        #expect(under == row + next)
    }

    /// A chat with that message open, in a pane with Metal only, its page the pane's size.
    private func open(_ rows: [Json]) async throws -> (Replay, URL) {
        let file = FileManager.default.temporaryDirectory.appending(path: "metal-message-\(UUID().uuidString).json")
        let chat = try Replay(nil, solo: Solo.store(file: file))
        chat.pane.setFrameSize(Solo.frame.size)
        try #require(chat.pane.page).frame = Solo.frame
        await chat.takes(try Reader.whole(rows, session: chat.session, list: 1))
        chat.frame()
        return (chat, file)
    }

    /// A sender's name that opens their chat is pressed in the page by its own name; one the page sent no chat for is no button.
    @Test(.timeLimit(.minutes(1))) func aSendersNameOpensTheirChatInThePage() async throws {
        let line = Room.row("m", "received", ["label": "shed", "word": "The beds are ready.", "tone": 1, "toggle": "open", "sender": "Open shed's chat"])
        let (chat, file) = try await open([line, Room.row("n", "received", ["label": "barn", "word": "So are the pots.", "tone": 1, "toggle": "open"])])
        defer { try? FileManager.default.removeItem(at: file) }
        let press = try await chat.click("shed", "sender")
        #expect(press["id"] as? String == "m" && press["action"] as? String == "sender")
        #expect(try await chat.click("shed", "toggle")["action"] as? String == "open")
        #expect(try #require(chat.rows.first { $0.text.hasPrefix("barn") }).controls.map(\.action) == ["toggle"])
    }

    @Test(.timeLimit(.minutes(1))) func replyIsThePagesOwnButton() async throws {
        let line = Room.row("m", "received", ["label": "shed", "word": "The beds are ready.", "tone": 1, "toggle": "open",
                                              "buttons": [["id": "answer", "label": "Reply"]]])
        let (chat, file) = try await open([line])
        defer { try? FileManager.default.removeItem(at: file) }
        let press = try await chat.click("shed", "answer")
        #expect(press["id"] as? String == "m" && press["action"] as? String == "answer")
    }

    @Test(.timeLimit(.minutes(1))) func detailsOpenAndCloseInThePage() async throws {
        let (chat, file) = try await open([Self.line, Self.words, Self.details(["open": true, "text": "Message id: msg_1\nWater the beds."])])
        defer { try? FileManager.default.removeItem(at: file) }
        let press = try await chat.click("Message id", "toggle")
        #expect(press["id"] as? String == "m:details" && press["action"] as? String == "details")
    }

    /// The messages an agent sent, as the page posts them (fixture `messages`): each press Metal makes is the one the page took, and a
    /// message opens to its words, then to Raw, and Raw to the call that sent it, 16 further in than the message's own line.
    @Test(.timeLimit(.minutes(1))) func aSentMessageOpensToItsWordsThenToTheCallThatSentIt() async throws {
        let chat = try Replay("messages", size: NSSize(width: 800, height: 1600))
        try await chat.play("sent")
        for step in chat.steps.dropFirst() {
            let press = try #require(step.press), id = try #require(press["id"])
            let row = try #require(chat.rows.first { $0.item.id == id }, "no row \(id): \(chat.lines)")
            let given = try await chat.press(row.text, "toggle")
            #expect(given == press, "\(step.label)")
            try await chat.play(step.label)
        }
        let rows = chat.rows, message = "activity-4|send-1:1"
        let at = try #require(rows.firstIndex { $0.item.id == message })
        #expect(rows[at...].prefix(4).map(\.item.id) == [message, message + ":open", message + ":details", message + ":open:2"])
        #expect(rows[at + 1].text == "The pump is off until noon." && rows[at + 2].text == "Raw")
        #expect(rows[at + 3].text.contains("Sent."))
        let left = try [message, message + ":open:2"].map { id in
            let block = chat.document.firstBlock(ofItem: try #require(chat.document.items.firstIndex { $0.id == id }))
            return Double(try #require(chat.document.laidBlock(block).block.lines.first).origin.x)
        }
        #expect(left[1] - left[0] == 16)
    }

    /// The page's editor of a reply takes the column's width from where the message's card starts, and is told where that is.
    @Test(.timeLimit(.minutes(1))) func aReplysEditorHasRoomUnderTheMessage() async throws {
        let editor = Room.row("m:reply", "note", ["editing": ["h": 62.5], "indent": 16, "above": 6])
        let (chat, file) = try await open([Self.line, Self.words, editor, Self.after])
        defer { try? FileManager.default.removeItem(at: file) }
        let said = try #require(try await chat.said("editing") as? Json)
        #expect(said["id"] as? String == "m:reply")
        let column = chat.document.presenter.reach(width: chat.document.context.width), zoom = chat.side.view.zoom
        let width = try #require(said["w"] as? Double)
        #expect(abs(width * Double(zoom) - Double(column.upperBound - column.lowerBound - 16)) < 0.02)
        // The row after it is 8 under its foot, 6 under the card.
        let top = chat.document.top(of: chat.document.firstBlock(ofItem: 2)), next = chat.document.firstBlock(ofItem: 3)
        let words = Double(try #require(chat.document.laidBlock(next).block.lines.first).origin.y), room = 6 + 62.5 + 8 + 21
        #expect(chat.document.top(of: next) + words - top == room)
        // Sent or cancelled, its row goes, and the page is told that nothing is shown.
        let gone: Json = ["op": "splice", "at": 2, "remove": 1, "rows": []]
        await chat.takes(try AgentPaneMetalStreamReplay.frame(["s": chat.session, "g": 1, "n": 1, "count": 3, "ops": [gone]]))
        chat.frame()
        #expect(try await chat.said("editing") is NSNull)
    }

    /// The transcript has the keyboard back from an editor that closed. A turn's Timeline, which has the same room, never had it: closed
    /// while a person typed in the composer, it took the keyboard from them.
    @Test(.timeLimit(.minutes(1)), arguments: [("m:reply", true), ("m:timeline", false)])
    func onlyAnEditorGivesTheKeyboardBack(_ id: String, _ gives: Bool) async throws {
        let (chat, file) = try await open([Self.line, Self.words, Room.row(id, "note", ["editing": ["h": 62.5], "above": 6]), Self.after])
        defer { try? FileManager.default.removeItem(at: file) }
        let window = NSWindow(contentRect: Solo.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = chat.pane
        chat.frame()
        try #require(window.makeFirstResponder(chat.pane.focusTarget) && window.firstResponder === chat.pane.focusTarget)
        let gone: Json = ["op": "splice", "at": 2, "remove": 1, "rows": []]
        await chat.takes(try AgentPaneMetalStreamReplay.frame(["s": chat.session, "g": 1, "n": 1, "count": 3, "ops": [gone]]))
        chat.frame()
        #expect((window.firstResponder === chat.side.view) == gives)
        #expect((window.firstResponder === chat.pane.focusTarget) == !gives)
    }
}
#endif
