import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import CmuxNextPages
import Foundation
import Testing

#if DEBUG || CMUX_BENCH_HOOKS
/// The keyboard between the Metal transcript and its page (``AgentPaneMetalKeys``), and the page's Jump to latest over it.
@Suite("Metal transcript, its keys and Jump to latest", .serialized)
@MainActor
struct AgentPaneMetalKeysTests {
    typealias Replay = AgentPaneMetalPageReplay
    typealias Reader = AgentPaneMetalPageReaderTests

    /// A chat longer than its view, read at its end.
    private func chat() async throws -> Replay {
        let session = "page-keys-\(UUID().uuidString)", chat = try Replay(nil, session: session)
        let rows = Reader.turn(1, reply: "Reply 1.") + Reader.turn(6, reply: AgentPaneMetalKeptPlaceTests.guide) + [Reader.end]
        try await chat.takes(Reader.whole(rows, session: session, list: 1))
        return chat
    }

    private func key(_ chat: Replay, _ code: UInt16, _ characters: String) throws {
        chat.side.view.keyDown(with: try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)))
    }

    /// The page says `what` (`pane.metalRows`).
    private func says(_ what: String, _ chat: Replay) async {
        _ = try? await chat.pane.pageEvents?.call(AgentPageOps.namespace + "pane.metalRows", params: .object([what: .bool(true)]),
                                                  context: Replay.context)
    }

    private func select(_ chat: Replay) {
        chat.side.view.surface.selection = TranscriptSelection(anchor: TranscriptPosition(block: 0, index: 0),
                                                               focus: TranscriptPosition(block: 0, index: 3))
    }

    /// After a click in the transcript, what is typed goes to the page in the order it was typed, however long the page takes
    /// over the first letter; the selection goes once a key went to the prompt, as it does in a page.
    @Test(.timeLimit(.minutes(1)))
    func whatIsTypedAfterAClickGoesToThePageInOrder() async throws {
        let chat = try await chat(), keys = chat.side.keys
        var given: [String] = []
        let (slow, answer) = AsyncStream.makeStream(of: Void.self)
        keys.ask = { script in
            if given.isEmpty { for await _ in slow { break } }
            given.append(script)
            return !script.contains("Escape")
        }
        select(chat)
        try key(chat, 4, "h")
        try key(chat, 49, " ")
        try key(chat, 48, "\t")
        #expect(given.isEmpty)
        answer.yield()
        await keys.last?.value
        let said = given.map { script in ["\"h\"", "\" \"", "\"Tab\""].first { script.contains($0) } ?? script }
        #expect(said == ["\"h\"", "\" \"", "\"Tab\""])
        #expect(given.allSatisfy { $0.contains("cancelable: true") && $0.contains("cmux-metal-rows") })
        #expect(chat.side.view.surface.selection == nil)
        // One the prompt has no use for leaves the selection.
        select(chat)
        try key(chat, 53, "\u{1B}")
        await keys.last?.value
        #expect(given.last?.contains("\"Escape\"") == true)
        #expect(chat.side.view.surface.selection != nil)
    }

    /// Edit > Paste (Cmd-V) with the keyboard on the transcript is the page's Cmd-V: it moves to the prompt first.
    @Test(.timeLimit(.minutes(1)))
    func aPasteIsThePagesOwn() async throws {
        let chat = try await chat()
        var given: [String] = []
        chat.side.keys.ask = { given.append($0); return false }
        chat.side.view.paste(nil)
        await chat.side.keys.last?.value
        #expect(given.count == 1 && given.allSatisfy { $0.contains("\"metaKey\":true") && $0.contains("KeyV") })
    }

    /// A Copy in the page with nothing selected there copies the transcript's selection; a press in the page takes it away.
    @Test(.timeLimit(.minutes(1)))
    func thePagesCopyAndPressMeanTheTranscriptsSelection() async throws {
        let chat = try await chat()
        var copies = 0
        chat.side.keys.copy = { copies += 1 }
        await says("copy", chat)
        #expect(copies == 0, "it copied with nothing selected")
        select(chat)
        await says("copy", chat)
        #expect(copies == 1)
        await says("pressed", chat)
        #expect(chat.side.view.surface.selection == nil)
    }

    /// The page shows its Jump to latest by what it is told: once the chat's end is more than 80 points below the view, until
    /// the reader is back there; a press of it rides the transcript there.
    @Test(.timeLimit(.minutes(1)))
    func thePageKnowsWhenToShowJumpToLatest() async throws {
        let chat = try await chat(), surface = chat.side.view.surface, viewport = surface.viewport
        func goes(_ fromEnd: Double) {
            surface.setOffset(viewport.maxOffset - fromEnd, byReader: true)
            surface.onFrame?()
        }
        surface.onFrame?()
        #expect(viewport.maxOffset > 400)
        for fromEnd in [60.0, 300, 60, 0, 60, 300] { goes(fromEnd) }
        await says("jump", chat)
        #expect(viewport.isEndBound)
        surface.onFrame?()
        _ = try await chat.press("Worked for", "toggle")
        #expect(chat.following == [true, false, true, false, true])
    }
}
#endif
