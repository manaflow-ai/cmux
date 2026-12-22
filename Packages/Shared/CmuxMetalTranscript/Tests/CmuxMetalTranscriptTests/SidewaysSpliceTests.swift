#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import Testing

/// A code card scrolls as far as its widest line whatever rows come, go or grow around it
/// (``TranscriptDocument/splice(_:with:)``): how wide it is was measured where it stood before.
@MainActor @Suite("Sideways scroll, rows changed in place")
struct SidewaysSpliceTests {
    static func prose(_ id: String) -> TranscriptItem {
        TranscriptItem(id: id, role: .assistant, kind: .text, text: Array("A line about the beds.".utf8))
    }

    /// A message with one code card, its middle line `columns` wide; `open`: its fence has not closed yet.
    static func card(_ id: String, columns: Int, open: Bool = false) -> TranscriptItem {
        let text = "Here:\n\n```swift\nlet a = 1\n" + String(repeating: "x", count: columns) + "\nlet b = 2\n" + (open ? "" : "```\n")
        return TranscriptItem(id: id, role: .assistant, kind: .text, text: Array(text.utf8))
    }

    static func view(_ items: [TranscriptItem]) throws -> MetalTranscriptNSView {
        let view = try #require(MetalTranscriptNSView(presenter: MacAgentPanePresenter()))
        view.setFrameSize(NSSize(width: 520, height: 600))
        view.setItems(items)
        return view
    }

    /// How far each message's code card scrolls, by its id, asked of its first line.
    static func reaches(_ view: MetalTranscriptNSView) -> [String: CGFloat] {
        let document = view.surface.document
        var reaches: [String: CGFloat] = [:]
        for block in 0..<document.blockCount where document.blocks[block].kind == .codeLine && document.lineRun(block).lowerBound == block {
            _ = document.laidBlock(block)
            reaches[document.items[Int(document.blocks[block].item)].id] = view.surface.viewport.sidewaysBox(ofBlock: block)?.box.reach ?? 0
        }
        return reaches
    }

    @Test func aCardKeepsItsReachWhileRowsAboveItChange() throws {
        let view = try Self.view([Self.prose("p"), Self.card("a", columns: 90), Self.card("b", columns: 140), Self.prose("q")])
        let before = Self.reaches(view)
        let a = try #require(before["a"]), b = try #require(before["b"])
        #expect(a > 0 && b > a + 100)
        /// The same rows drawn anew scroll as far.
        func matches(_ what: Comment) throws {
            let anew = try Self.view(view.surface.document.items)
            #expect(Self.reaches(view) == Self.reaches(anew), what)
        }
        // One row fewer above them, then three more, one with a card that fits.
        view.splice(0..<1, with: [])
        #expect(Self.reaches(view) == before)
        view.splice(0..<0, with: [Self.prose("r"), Self.card("n", columns: 12), Self.prose("s")])
        try matches("rows put in above")
        #expect(Self.reaches(view)["b"] == b && Self.reaches(view)["n"] == 0)
        // The card over it replaced by a narrower one, in its own place and with a row more.
        view.splice(3..<4, with: [Self.card("a", columns: 80)])
        try matches("a card replaced")
        view.splice(3..<4, with: [Self.card("a", columns: 70), Self.prose("t")])
        try matches("a card replaced by two rows")
        #expect(Self.reaches(view)["b"] == b)
    }

    @Test func aCardStreamingAboveOtherRowsReachesItsWidestLine() throws {
        let view = try Self.view([Self.prose("p"), Self.card("a", columns: 90, open: true), Self.card("b", columns: 140)])
        let before = Self.reaches(view)
        let a = try #require(before["a"]), b = try #require(before["b"])
        for part in ["let c", " = 3\n", String(repeating: "y", count: 60), String(repeating: "y", count: 60), "\nlet d = 4\n```\n"] {
            view.appendText(Array(part.utf8), toItem: 1)
        }
        let after = Self.reaches(view), anew = try Self.view(view.surface.document.items)
        #expect((after["a"] ?? 0) > a + 100)
        #expect(after["b"] == b)
        #expect(after == Self.reaches(anew))
    }
}
#endif
