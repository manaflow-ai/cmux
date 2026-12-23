import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import CoreText
import Foundation
import Testing

#if DEBUG || CMUX_BENCH_HOOKS
/// The buttons the page has on a row and when it was sent (conversation.css `.cv-user__actions`, `.cv-turn-actions`), and where in
/// the gap under the row they stand (verify/react-hover.md on 5df53f70). Without them a message had no Copy, Edit or Fork in Metal.
@MainActor @Suite("Metal transcript, the page's buttons")
struct AgentPaneMetalPageOfferTests {
    private typealias Room = AgentPaneMetalPageRoomTests
    private typealias Json = [String: Any]

    private static let three: [Json] = [Room.copy, ["id": "fork", "label": "Fork from here", "icon": "action.fork", "disabled": true, "tip": "Available when this turn ends"],
                                        ["id": "mark", "label": "Bookmark", "icon": "tabgroup.save", "on": true, "help": "The list keeps it"]]
    private static let prompt = Room.row("a", "prompt", ["text": "Water the beds.", "at": 1_760_000_000_000.0, "buttons": three])

    private static func text(_ above: Double) -> Json { Room.row("b", "text", ["text": "Watered.", "above": above]) }
    private static func note(_ id: String, _ above: Double, quiet: Bool = false) -> Json {
        Room.row(id, "note", ["label": "Sent from the shed", "trailing": true, "above": above].merging(quiet ? ["quiet": true] : [:]) { $1 })
    }

    /// In the middle of the gap, whatever stands in it, and of 24 over the running turn's line; beside a prompt that another touches.
    @Test func aPromptsButtonsStandInTheGapUnderIt() throws {
        let running = Room.row("b", "head", ["label": "Working for 7s", "state": "running", "above": 32])
        let under: [(rows: [Json], place: RowOffer.Place)] = [
            ([], .under(2)), ([Room.row("end", "end", ["above": 24])], .under(2)), ([Self.text(32)], .under(2)),
            ([Room.row("b", "live", ["label": "Working", "above": 24])], .under(-2)), ([running], .under(-2)),
            ([Room.row("b", "prompt", ["text": "And the shed?", "above": 8])], .beside), ([Room.row("b", "prompt", ["text": "And the shed?", "above": 32])], .under(2)),
            ([Self.note("n", 4), Self.text(32)], .under(22)), ([Self.note("n", 4), Self.note("m", 4), running], .under(38)),
            ([Self.note("n", 8, quiet: true), Self.text(32)], .under(2)), ([Room.row("f", "footer"), Self.text(32)], .under(2)),
        ]
        for (rows, place) in under {
            let offer = try #require(try Room.list([Self.prompt] + rows).whole.items.first?.offer)
            #expect(offer.place == place, "over \(rows.map { $0["k"] ?? "" })")
            #expect(offer.at == 1_760_000_000_000 && offer.buttons.map(\.id) == ["copy", "fork", "mark"])
            #expect(offer.buttons.map(\.isOff) == [false, true, false] && offer.buttons.map(\.isOn) == [false, false, true])
            #expect(offer.buttons.map(\.tip) == ["", "Available when this turn ends", ""] && offer.buttons.map(\.help) == ["", "", "The list keeps it"])
        }
        #expect(try Room.list([Room.row("a", "prompt", ["text": "Water the beds."])]).whole.items.first?.offer == nil)
    }

    /// What a line has to say beyond its words, as the page's title does; an edit's is its file's path, on its card.
    @Test func aLinesTitleComesWithIt() throws {
        let rows = [Room.row("r", "live", ["label": "Trying again", "tip": "The service is busy"]), Room.row("e", "edit", ["label": "Edited north.md", "tip": "beds/north.md"])]
        #expect(try Room.list(rows).whole.items.map(\.tip) == ["The service is busy", ""])
    }

    /// A prompt is drawn again when what stands under it changes the gap, and only then.
    @Test func anEditUnderAPromptMovesItsButtons() throws {
        func ops(_ at: Int, remove: Int, _ rows: [Json], count: Int) throws -> [RowOffer.Place?] {
            var list = try Room.list([Self.prompt, Self.text(32), Room.row("end", "end")])
            guard case .ops(let ops, _) = list.take(try Room.batch([["op": "splice", "at": at, "remove": remove, "rows": rows]], n: 1, count: count)) else {
                throw CocoaError(.coderInvalidValue)
            }
            let again: [RowOffer.Place?] = ops.compactMap { op in
                guard case .splice(let range, let items) = op, range == 0..<1, let item = items.first else { return nil }
                return item.offer?.place
            }
            #expect(again.isEmpty || list.whole.items.first?.offer?.place == again.last ?? nil)
            return again
        }
        #expect(try ops(1, remove: 0, [Self.note("n", 4)], count: 4) == [.under(22)])
        #expect(try ops(1, remove: 1, [Room.row("b", "live", ["label": "Working", "above": 24])], count: 3) == [.under(-2)])
        #expect(try ops(1, remove: 1, [Self.text(32)], count: 3).isEmpty)
        #expect(try ops(2, remove: 1, [Room.row("end", "end", ["above": 16])], count: 3).isEmpty)
    }

    /// The words in a waiting prompt's buttons' line stand elsewhere once it has more buttons, under a line of its own too.
    @Test func wordsBesideAPromptsButtonsMoveWithThem() throws {
        var list = try Room.list([Self.prompt, Self.note("n", 4), Self.note("m", 8, quiet: true), Self.text(32)])
        var fewer = Self.prompt
        fewer["buttons"] = [Room.copy]
        guard case .ops(let ops, _) = list.take(try Room.batch([["op": "splice", "at": 0, "remove": 1, "rows": [fewer]]], n: 1, count: 4)),
              case .splice(let range, let items)? = ops.last else {
            Issue.record("the edit was not taken")
            return
        }
        #expect(range == 2..<3 && items.map(\.title) == [list.whole.items[2].title])
        #expect(list.past(2) == 20 && list.past(1) == nil)
    }

    /// The buttons of a reply that shows no footer are in the gap too, and move nothing.
    @Test func aQuietFooterTakesNoRoom() throws {
        let said = Room.row("a", "text", ["text": "Watered."]), quiet = Room.row("f", "footer", ["quiet": true, "at": 1_760_000_000_000.0, "buttons": [Room.copy]])
        let next = [Room.row("b", "prompt", ["text": "And the shed?", "above": 32]), Room.row("b", "line", ["label": "Read shed.md", "icon": "tool.read", "above": 24])]
        for (row, drop) in zip(next, [0.5, -2]) {
            let list = try Room.list([said, quiet, row]), footer = try #require(list.whole.items.dropFirst().first)
            #expect(footer.offer?.place == .under(drop) && footer.offer?.buttons.map(\.id) == ["copy"])
            let past = try Room.places(list.whole.items), bare = try Room.places(try Room.list([said, row]).whole.items)
            #expect(past["a"] == bare["a"] && past["b"] == bare["b"] && bare["b"] != nil, "\(bare) but \(past) past it")
            #expect(list.action("copy", on: "f") == "copy" && list.action("fork", on: "f") == nil)
        }
        // One that shows has them in its own line.
        let shown = try Room.list([said, Room.row("f", "footer", ["alone": true, "buttons": [Room.copy]])]).whole.items.last
        #expect(shown?.offer?.place == .line)
    }

    /// The words of a waiting prompt end where its time does, before its buttons; Send now ends on the bubble's edge, and the
    /// buttons before it (PromptDelivery.tsx, PendingSteer.tsx).
    @Test func aWaitingPromptsWordsAreInItsButtonsLine() throws {
        func drawn(_ note: Json) throws -> (words: (left: CGFloat, right: CGFloat), note: LaidBlock, prompt: LaidBlock) {
            let view = try #require(MetalTranscriptNSView(presenter: MacAgentPanePresenter()))
            view.setFrameSize(NSSize(width: 800, height: 600))
            view.setItems(try Room.list([Self.prompt, note, Self.text(32)]).whole.items)
            let document = view.surface.document, block = document.laidBlock(document.firstBlock(ofItem: 1)).block
            let line = try #require(block.lines.first), wide = CGFloat(CTLineGetTypographicBounds(line.line, nil, nil, nil))
            return ((line.origin.x, line.origin.x + wide), block, document.laidBlock(0).block)
        }
        // The bubble's right edge is 784 and its buttons' 788, three of 24.
        let waits = try drawn(Self.note("n", 8, quiet: true)), clock = try #require(waits.note.icons.first).rect
        #expect(abs(waits.words.right - 716) < 0.05 && waits.prompt.controls.map(\.rect.minX) == [716, 740, 764])
        #expect(clock.width == 12 && abs(waits.words.left - clock.maxX - 8) < 0.05)
        let under = try drawn(Self.note("n", 4))
        #expect(under.words.right <= 780 && under.words.right > 779 && under.note.icons.isEmpty)
        var now = Self.note("n", 8, quiet: true)
        now["toggle"] = "send"
        let send = try drawn(now), first = try #require(send.prompt.controls.first).rect, press = try #require(send.note.controls.first).rect
        #expect(abs(send.words.right - 784) < 0.05 && abs(press.maxX - 788) < 0.05 && press.height == 28 && send.note.icons.isEmpty)
        #expect(abs(first.minX + 72 - press.minX) < 0.05, "the buttons end at \(first.minX + 72), Send now starts at \(press.minX)")
    }
}
#endif
