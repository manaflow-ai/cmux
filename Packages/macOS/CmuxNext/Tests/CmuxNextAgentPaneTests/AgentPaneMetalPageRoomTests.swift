import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import Foundation
import Testing

#if DEBUG || CMUX_BENCH_HOOKS
/// How far apart the page's rows stand (transcriptGrid.ts `transcriptGap`), and its icons. Up to 5df53f70 a footer with nothing in
/// it took a line and the room under a turn's line was a guess: failed turns stood 78 apart where the page has them 40.
@MainActor @Suite("Metal transcript, the page's room between rows")
struct AgentPaneMetalPageRoomTests {
    private typealias Json = [String: Any]

    private static func row(_ id: String, _ kind: String, _ fields: Json = [:]) -> Json {
        (["id": id, "v": 1, "k": kind] as Json).merging(fields) { $1 }
    }

    private static func head(_ id: String, open: Bool = false) -> Json {
        row(id, "head", ["label": "Failed after 1s", "toggle": "toggle", "open": open, "alone": true])
    }

    private static let copy: Json = ["id": "copy", "label": "Copy", "icon": "action.copy"]

    private static func batch(_ ops: [Json], n: Int, count: Int) throws -> AgentPaneMetalPageBatch {
        let post: Json = ["s": "rooms", "g": 1, "n": n, "count": count, "ops": ops]
        return try JSONDecoder().decode(AgentPaneMetalPageBatch.self, from: Data(try AgentPaneMetalStreamReplay.frame(post).utf8))
    }

    private static func list(_ rows: [Json]) throws -> AgentPaneMetalPageList {
        var list = AgentPaneMetalPageList()
        guard case .ops = list.take(try batch([["op": "splice", "at": 0, "remove": 0, "rows": rows]], n: 0, count: rows.count)) else {
            throw CocoaError(.coderInvalidValue)
        }
        return list
    }

    /// Where each item's first line stands, or its first icon's middle when it has no line, by its id.
    private static func places(_ items: [TranscriptItem]) throws -> [String: Double] {
        let view = try #require(MetalTranscriptNSView(presenter: MacAgentPanePresenter()))
        view.setFrameSize(NSSize(width: 800, height: 600))
        view.setItems(items)
        let document = view.surface.document
        for block in 0..<document.blockCount { _ = document.laidBlock(block) }
        var out: [String: Double] = [:]
        for (index, item) in items.enumerated() {
            let block = document.firstBlock(ofItem: index), laid = document.laidBlock(block).block
            guard let y = laid.lines.first.map({ Double($0.origin.y) }) ?? laid.icons.first.map({ Double($0.rect.midY) }) else { continue }
            out[item.id] = document.top(of: block) + y
        }
        return out
    }

    @Test func failedTurnsStandOneRowApart() throws {
        let turns = (1...5).flatMap { [Self.head("t\($0)"), Self.row("f\($0)", "footer")] }
        let shown = Self.row("f6", "footer", ["alone": true, "buttons": [Self.copy]])
        let at = try Self.places(try Self.list(turns + [Self.head("t6"), shown, Self.head("t7")]).whole.items)
        let lines = try (1...6).map { try #require(at["t\($0)"]) }
        #expect(zip(lines, lines.dropFirst()).map { $1 - $0 } == [40, 40, 40, 40, 40])
        // The line's middle is 5 over its baseline; the buttons' 40 under it, and the next turn's line 32 under them.
        let icon = try #require(at["f6"]), next = try #require(at["t7"])
        #expect(icon - (lines[5] - 5) == 40, "\(icon - lines[5])")
        #expect(next - 5 - icon == 32, "\(next - icon)")
        #expect(at["f1"] == nil)
    }

    /// A footer with nothing in it moves nothing, whatever stands around it.
    @Test func anEmptyFooterTakesNoRoom() throws {
        let prompt = Self.row("a", "prompt", ["text": "Water the beds."]), said = Self.row("a", "text", ["text": "Watered."])
        let line = Self.row("a", "line", ["label": "Read bed.md", "icon": "tool.read"])
        let under = [Self.head("b"), Self.row("b", "prompt", ["text": "And the shed?"]), Self.row("b", "text", ["text": "The shed too."]),
                     Self.row("b", "line", ["label": "Read shed.md", "icon": "tool.read"]), Self.row("b", "note", ["label": "Moved here"]),
                     Self.row("b", "live", ["label": "Working"])]
        for above in [prompt, said, line, Self.head("a"), Self.head("a", open: true)] {
            for below in under {
                let bare = try Self.places(try Self.list([above, below]).whole.items)
                let past = try Self.places(try Self.list([above, Self.row("f", "footer"), below]).whole.items)
                #expect(bare["b"] != nil && bare == past, "\(above["k"] ?? "") over \(below["k"] ?? ""): \(bare) but \(past) past a footer")
            }
        }
    }

    /// What stands under an edit is drawn again past an empty footer too: a turn's line that opens over it changes its room.
    @Test func anEditReachesTheRowPastAnEmptyFooter() throws {
        var list = try Self.list([Self.head("a"), Self.row("f", "footer"), Self.head("b"), Self.row("end", "end")])
        let shut = try #require(try Self.places(list.whole.items)["b"])
        let edit: Json = ["op": "splice", "at": 0, "remove": 1, "rows": [Self.head("a", open: true)]]
        guard case .ops(let ops, _) = list.take(try Self.batch([edit], n: 1, count: 4)), case .splice(let range, let items)? = ops.first else {
            Issue.record("the edit was not taken")
            return
        }
        #expect(range == 0..<3 && items.map(\.id) == ["a", "f", "b"] && items.map(\.title) == list.whole.items.prefix(3).map(\.title))
        #expect(try #require(try Self.places(list.whole.items)["b"]) == shut, "the line under an opened one with no work moved")
    }

    /// The gap over a row is the page's own number (webviews metalRows/gaps.ts), whatever the kinds of the two: from React's box
    /// over it to its own, a turn's closed line having 40 in all, a one-line row 32, a footer 32.
    @Test func aRowStandsWhereThePageSaysItDoes() throws {
        let line = Self.row("a", "line", ["label": "Read bed.md", "icon": "tool.read"]), said = Self.row("a", "text", ["text": "Watered."])
        let prompt = Self.row("a", "prompt", ["text": "Water the beds."])
        /// From the first line of what is over it to the foot of its box there.
        let foot: [(over: Json, left: Double)] = [(line, 11), (Self.head("a"), 23), (Self.head("a", open: true), 23), (said, 6.75), (prompt, 14.75)]
        for (over, left) in foot {
            for gap in [0.0, 8, 24, 37] {
                func place(_ kind: String, _ fields: Json) throws -> Double {
                    let at = try Self.places(try Self.list([over, Self.row("b", kind, fields.merging(["above": gap]) { $1 })]).whole.items)
                    return try #require(at["b"]) - (try #require(at["a"])) - left - gap
                }
                let name = "\(over["k"] ?? ""), \(gap)"
                #expect(try place("line", ["label": "Read shed.md", "icon": "tool.read"]) == 21, "a line under \(name)")
                #expect(try place("text", ["text": "The shed too."]) == 16, "a reply under \(name)")
                #expect(try place("head", ["label": "Worked for 2s", "toggle": "toggle"]) == 21, "a turn's line under \(name)")
                // Its buttons are in the middle of its 32.
                #expect(try place("footer", ["alone": true, "buttons": [Self.copy]]) == 16, "a footer under \(name)")
            }
        }
    }

    /// What stands in the gap between two rows moves neither.
    @Test func aStatusInTheGapMovesNothing() throws {
        let prompt = Self.row("a", "prompt", ["text": "Water the beds."]), live = Self.row("b", "live", ["label": "Working", "above": 24])
        let waits = Self.row("n", "note", ["label": "Waiting to be read", "trailing": true, "quiet": true, "above": 8])
        let sent = Self.row("n", "note", ["label": "Sent from the shed", "trailing": true, "above": 4])
        let bare = try Self.places(try Self.list([prompt, live]).whole.items), over = try Self.places(try Self.list([prompt, waits, live]).whole.items)
        #expect(over["a"] == bare["a"] && over["b"] == bare["b"] && over["n"] != nil, "\(bare) but \(over)")
        let under = try Self.places(try Self.list([prompt, sent, live]).whole.items)
        #expect(try #require(under["b"]) - (try #require(bare["b"])) == 20)
    }

    /// The room under the chat is the page's too: 8 less under a line than under a turn's buttons.
    @Test func theRoomUnderTheChatIsThePages() throws {
        func height(_ gap: Double?) throws -> Double {
            let fields: Json = gap.map { ["above": $0] } ?? [:]
            let view = try #require(MetalTranscriptNSView(presenter: MacAgentPanePresenter()))
            view.setFrameSize(NSSize(width: 800, height: 600))
            view.setItems(try Self.list([Self.row("a", "line", ["label": "Read bed.md", "icon": "tool.read"]), Self.row("end", "end", fields)]).whole.items)
            let document = view.surface.document
            for block in 0..<document.blockCount { _ = document.laidBlock(block) }
            return document.totalHeight
        }
        let none = try height(nil), line = try height(16), footer = try height(24)
        #expect(footer == none && footer - line == 8, "\(none), \(line), \(footer)")
    }

    /// What a retry came to is beside the card's buttons, not a line of its sentence.
    @Test func whatARetryCameToIsNotInTheSentence() throws {
        let error = Self.row("e", "error", ["label": "The model is busy.", "word": "Failed again after retrying", "text": "529",
                                            "buttons": [["id": "again", "label": "Try again", "primary": true]]])
        let title = try #require(try Self.list([error]).whole.items.first).title
        #expect(title.contains("The model is busy.") && title.contains("Failed again after retrying") && !title.contains("\n"))
    }

    // MARK: Icons

    /// An icon's coverage at `size` points and `scale`, as rows of 0...1.
    private static func ink(_ name: String, size: CGFloat, scale: CGFloat) throws -> [[Double]] {
        let image = try #require(AgentPaneMetalIcons.draw(name, CGSize(width: size, height: size), scale))
        let width = image.width, height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return (0..<height).map { y in (0..<width).map { x in Double(bytes[(y * width + x) * 4 + 3]) / 255 } }
    }

    /// A line of an icon is 1.25 px thick at 16 px and goes with its size, in a label line's icon too, whose grid is cropped.
    @Test(arguments: [("", 16.0, 1.25), ("", 12.0, 0.9375), ("|row", 16.0, 1.25)])
    func anIconsLinesAreAsThickAsThePages(mark: String, size: Double, thick: Double) throws {
        let ink = try Self.ink("cmux-icon:action.close" + mark, size: size, scale: 8)
        // Two crossed diagonals: a row a quarter of the way down crosses both, each 1.41 times as wide as it is thick.
        let across = ink[ink.count * 3 / 8].reduce(0, +) / 8
        let want = 2 * thick * 2.0.squareRoot()
        #expect(abs(across - want) < 0.08, "\(across) across, not \(want)")
    }

    /// Nothing is moved onto whole pixels: the chevron turned half round is the same drawing turned.
    @Test func aTurnedChevronIsTheSameDrawing() throws {
        let shut = try Self.ink("cmux-icon:disclosure.collapsed", size: 12, scale: 1), half = try Self.ink("cmux-icon:disclosure.collapsed|180", size: 12, scale: 1)
        let turned = Array(half.reversed().map { Array($0.reversed()) })
        let far = zip(shut.joined(), turned.joined()).map { abs($0 - $1) }.max() ?? 1
        #expect(far < 0.02 && shut.joined().contains { $0 > 0.3 }, "\(far) apart")
    }

    @Test func aNameOfNoPackIconIsLeftToTheView() {
        #expect(AgentPaneMetalIcons.draw("chevron.down", CGSize(width: 12, height: 12), 1) == nil)
    }
}
#endif
