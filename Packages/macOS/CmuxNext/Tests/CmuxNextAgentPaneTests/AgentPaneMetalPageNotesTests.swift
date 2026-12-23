import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import Foundation
import Testing

#if DEBUG || CMUX_BENCH_HOOKS
/// Comments on replies' words while the app draws the transcript (webviews metalRows/AppNotes.tsx): the page keeps them, the app draws
/// their marks and says what the reader did. The page's own were hidden with its transcript, so there was no way to comment.
@MainActor @Suite("Metal transcript, comments on replies", .serialized)
struct AgentPaneMetalPageNotesTests {
    private typealias Replay = AgentPaneMetalPageReplay
    private typealias Reader = AgentPaneMetalPageReaderTests
    private typealias Room = AgentPaneMetalPageRoomTests
    private typealias Solo = AgentPaneMetalSoloTests
    private typealias Json = [String: Any]

    private static let beds = (1...60).map { "Bed \($0) is wet." }
    private static let rows = [Room.row("p", "prompt", ["text": "Water the beds."]),
                               Room.row("r", "text", ["seq": 1, "md": beds.map { ["b": "p", "i": $0] }, "above": 32])]

    /// Units `text` has among the reply's words.
    private static func place(_ text: String) -> Range<Int> {
        let range = (beds.joined() as NSString).range(of: text)
        return range.location..<NSMaxRange(range)
    }

    private static func note(_ words: String, open: Bool = false) -> Json {
        let at = place(words)
        return ["id": "n1", "n": "1", "label": "Annotation 1", "row": "r", "from": at.lowerBound, "to": at.upperBound, "text": "Which?", "open": open]
    }

    private func open(_ notes: [Json]) async throws -> (Replay, URL) {
        let file = FileManager.default.temporaryDirectory.appending(path: "metal-notes-\(UUID().uuidString).json")
        let chat = try Replay(nil, solo: Solo.store(file: file))
        chat.pane.setFrameSize(Solo.frame.size)
        let page = try #require(chat.pane.page)
        page.frame = Solo.frame
        let splice: Json = ["op": "splice", "at": 0, "remove": 0, "rows": Self.rows]
        await chat.takes(try AgentPaneMetalStreamReplay.frame(
            ["s": chat.session, "g": 1, "n": 0, "count": 2, "ops": [splice], "notes": ["add": "Add to chat", "list": notes] as Json]))
        chat.side.view.surface.viewport.setOffset(0, byReader: true)
        chat.frame()
        return (chat, file)
    }

    private func now(_ notes: [Json], _ n: Int, in chat: Replay) async throws {
        await chat.takes(try AgentPaneMetalStreamReplay.frame(
            ["s": chat.session, "g": 1, "n": n, "count": 2, "ops": [Json](), "notes": ["add": "Add to chat", "list": notes] as Json]))
        chat.frame()
    }

    /// The marks are the page's comments, each on its words, as they are now.
    @Test(.timeLimit(.minutes(1))) func thePagesCommentsHaveMarks() async throws {
        let (chat, file) = try await open([Self.note("Bed 3")])
        defer { try? FileManager.default.removeItem(at: file) }
        let notes = chat.side.view.surface.notes
        let drawn = try #require(notes.notes.first)
        #expect(notes.button == "Add to chat" && notes.notes.count == 1 && notes.shown.map(\.target) == [.mark("n1")])
        #expect(drawn.number == "1" && drawn.label == "Annotation 1" && drawn.words == Self.place("Bed 3") && drawn.comment == "Which?")
        let three = notes.shown[0].frame
        try await now([Self.note("Bed 5")], 1, in: chat)
        #expect(notes.shown.count == 1 && notes.shown[0].frame.minY > three.minY + 40)
        try await now([], 2, in: chat)
        #expect(notes.shown.isEmpty && notes.button == "Add to chat")
    }

    /// The button and a mark tell the page what to add and to open; a press beside the open one's editor, where it was.
    @Test(.timeLimit(.minutes(1))) func thePageIsToldWhatTheReaderDid() async throws {
        let (chat, file) = try await open([Self.note("Bed 3")])
        defer { try? FileManager.default.removeItem(at: file) }
        let view = chat.side.view, told = try #require(view.onNote), document = chat.document
        let words = try #require(document.selection(of: Self.place("Bed 4"), ofItem: 1)), notable = try #require(document.notable(words))
        told(.add(notable, text: "Bed 4"))
        let added = try #require(try await chat.said("annotate") as? Json)
        #expect(added["id"] as? String == "r" && added["text"] as? String == "Bed 4")
        #expect(added["from"] as? Int == Self.place("Bed 4").lowerBound && added["to"] as? Int == Self.place("Bed 4").upperBound)

        // Nothing is open: a press is nobody's. The next thing said is of the mark.
        told(.pressed(item: "r", mark: nil))
        told(.open("n1"))
        let next = try await chat.told("note")
        #expect((next["note"] as? Json)?["id"] as? String == "n1" && (next["note"] as? Json)?["press"] as? Bool == true)

        try await now([Self.note("Bed 3", open: true)], 1, in: chat)
        for (item, mark, on) in [("r", nil, "reply"), ("p", nil, "other"), (nil, "n1", "mark"), (nil, nil, "other")] as [(String?, String?, String)] {
            told(.pressed(item: item, mark: mark))
            let aside = try #require(try await chat.said("noteAside") as? Json)
            #expect(aside["on"] as? String == on && aside["id"] as? String == mark)
        }
    }

    /// The page's editor goes where the open one's words are in the page, with the scroll, and is hidden with them.
    @Test(.timeLimit(.minutes(1))) func thePageIsToldWhereTheOpenOneIs() async throws {
        let (chat, file) = try await open([Self.note("Bed 3", open: true)])
        defer { try? FileManager.default.removeItem(at: file) }
        let view = chat.side.view, viewport = view.surface.viewport
        func said() async throws -> (sel: [Double], mark: [Double], lines: Int, band: [Double], origin: Double) {
            let at = try #require(try await chat.said("noted") as? Json)
            #expect(at["id"] as? String == "n1")
            return (try #require(at["sel"] as? [Double]), try #require(at["mark"] as? [Double]), try #require(at["lines"] as? [[Double]]).count,
                    try #require(at["band"] as? [Double]), try #require(at["origin"] as? Double))
        }
        let first = try await said(), place = try #require(view.surface.notes.open)
        #expect(first.sel == AgentPaneMetalPageRows.onPage(place.place.box, of: view, in: chat.pane))
        #expect(first.mark == Array(AgentPaneMetalPageRows.onPage(CGRect(origin: place.mark, size: .zero), of: view, in: chat.pane).prefix(2)))
        #expect(first.lines == place.place.lines.count && first.lines > 2)
        let tall = first.band[1] - first.band[0], own = Double(viewport.height) * Double(view.zoom)
        #expect(abs(tall - own) < 0.02)
        viewport.setOffset(30, byReader: true)
        chat.frame()
        let later = try await said()
        let went = first.sel[1] - later.sel[1], under = first.origin - later.origin
        #expect(abs(went - 30) < 0.02 && abs(under - 30) < 0.02 && later.band == first.band)
        viewport.setOffset(viewport.maxOffset, byReader: true)
        chat.frame()
        let gone = try await chat.said("noted")
        #expect(gone is NSNull)
    }

    /// The page shows a comment from the composer: its words come to the middle, washed; a folded copy's too.
    @Test(.timeLimit(.minutes(1))) func thePageShowsAComment() async throws {
        let (chat, file) = try await open([Self.note("Bed 50")])
        defer { try? FileManager.default.removeItem(at: file) }
        let view = chat.side.view, at = Self.place("Bed 50")
        #expect(AgentPaneMetalPageNotes.items(of: "r") == ["r", "r:fold"])
        let go: Json = ["row": "r", "from": at.lowerBound, "to": at.upperBound, "flash": true]
        await chat.takes(try AgentPaneMetalStreamReplay.frame(["s": chat.session, "g": 1, "n": 1, "count": 2, "ops": [Json](), "go": go]))
        chat.frame()
        let washed = try #require(view.surface.notes.washed.first)
        let box = try #require(view.surface.viewport.place(of: washed, on: view.surface.lastVisible)).box
        #expect(abs(box.midY - view.surface.viewport.height / 2) < 4 && view.surface.notes.washed.count == 1)
    }
}
#endif
