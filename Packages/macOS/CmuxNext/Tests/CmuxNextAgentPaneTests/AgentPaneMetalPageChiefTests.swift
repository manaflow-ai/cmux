import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import Foundation
import Testing

#if DEBUG || CMUX_BENCH_HOOKS
/// A prompt the Chief sent for the person, with what the Chief showed its agent, as the page posts them (`chief.json`). The page sent
/// neither, so a turn the Chief began had no prompt in Metal.
@MainActor @Suite("Metal transcript, a prompt the Chief sent, from the page", .serialized)
struct AgentPaneMetalPageChiefTests {
    private typealias Replay = AgentPaneMetalPageReplay

    /// From the top of row `id` to that of the one after it.
    private func room(_ id: String, _ chat: Replay) throws -> Double {
        _ = chat.lines
        let document = chat.document, item = try #require(document.items.firstIndex { $0.id == id })
        return document.top(of: document.firstBlock(ofItem: item + 1)) - document.top(of: document.firstBlock(ofItem: item))
    }

    private func pictures(_ id: String, _ chat: Replay) throws -> [String] {
        _ = chat.lines
        let document = chat.document, item = try #require(document.items.firstIndex { $0.id == id })
        return document.itemRange(ofItem: item).flatMap { document.laidBlock($0).block.pictures.map(\.src) }
    }

    @Test(.timeLimit(.minutes(1)))
    func itAndWhatItCameWithOpenInPlace() async throws {
        let chat = try Replay("chief")
        try await chat.play("ended")
        #expect(chat.rows.prefix(2).map(\.item.id) == ["user-1:context", "user-1"])
        let faces = try pictures("user-11", chat), none = try pictures("user-26", chat)
        #expect(faces.count == 1 && none.isEmpty)
        let press = try await chat.click("", "toggle")
        #expect(press["id"] as? String == "user-1:context" && press["action"] as? String == "toggle")

        // Four lines on a plate of their own, 4 under their line; the task under them stays folded.
        let line = try room("user-11:context", chat), folded = try room("user-11", chat)
        try await chat.play("picture")
        try await chat.play("context opened")
        let opened = try room("user-11:context", chat) - line, plate = 4.0 + 4 * 18 + 16
        #expect(opened == plate)
        let still = try room("user-11", chat)
        #expect(still == folded)

        // Nine lines in place of six.
        try await chat.play("opened")
        let grown = try room("user-11", chat) - folded
        #expect(grown == 3 * 22.75)
        try await chat.play("closed")
        let closed = try room("user-11", chat), shows = chat.rows.contains { $0.text.contains("moss: the pond is low") }
        #expect(closed == folded && shows)

        // The Chief is known by letters from here on.
        try await chat.play("letters")
        let letters = try pictures("user-11", chat), last = try room("user-11", chat)
        #expect(letters.isEmpty && last == folded)
    }
}
#endif
