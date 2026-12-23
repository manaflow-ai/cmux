#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import Testing

/// An opened shell call's card says what the page's says around the command (ShellBlock.tsx): the folder it ran in and how
/// long it took beside "Shell", and a failed one's exit code between the command and its output.
@MainActor @Suite("Shell card words")
struct ShellCardWordsTests {
    /// An opened call as the page sends it, its output one line. `command`: nil for a call that is not a shell's.
    static func call(folder: String = "", took: String = "", exit: String = "", output: String = "4.2 m", runs: [String] = [],
                     command: String? = "measure oak", wraps: Bool? = true) -> TranscriptItem {
        var row = MacAgentPanePageRow(kind: .line)
        (row.label, row.icon, row.command, row.toggles, row.wraps) = ("Measured the oak", "tool.shell", command, true, wraps)
        (row.folder, row.took, row.exit) = (folder, took, exit)
        return TranscriptItem(id: "call", role: .assistant, kind: .tool, title: MacAgentPaneMarks.roomed(row.title, 0, runs: runs) + MacAgentPaneMarks.open,
                              text: Array(output.utf8))
    }

    static func header(_ item: TranscriptItem, width: CGFloat = 520) throws -> LaidBlock {
        let view = try #require(MetalTranscriptNSView(presenter: MacAgentPanePresenter()))
        view.setFrameSize(NSSize(width: width, height: 600))
        view.setItems([item])
        return view.surface.document.laidBlock(0).block
    }

    static func red(_ block: LaidBlock) -> [PlacedGlyph] { block.glyphs.filter { $0.color == MacColor.failure.index } }

    @Test func aFailedCommandsExitCodeStandsBetweenItAndItsOutput() throws {
        let plain = try Self.header(Self.call()), failed = try Self.header(Self.call(exit: "Exit code 2"))
        #expect(Self.red(plain).isEmpty)
        let exit = Self.red(failed)
        #expect(exit.count >= 9 && Set(exit.map(\.y)).count == 1, "\(exit.count) glyphs")
        // A line of 20 with 8 over it, under everything the card drew before.
        #expect(abs(failed.height - plain.height - 28) < 0.5)
        let command = try #require(plain.glyphs.map(\.y).max()), line = try #require(exit.first?.y)
        #expect(line > command + 20 && CGFloat(line) < failed.height - 8)
        // With no output the card closes under it.
        let quiet = try Self.header(Self.call(output: "")), silent = try Self.header(Self.call(exit: "Exit code 2", output: ""))
        #expect(silent.height > quiet.height + 28)
    }

    @Test func theFolderAndTheTimeStandBesideShell() throws {
        let plain = try Self.header(Self.call())
        /// What `block` draws that the card without them does not.
        func added(_ block: LaidBlock) -> [PlacedGlyph] {
            block.glyphs.filter { glyph in !plain.glyphs.contains { $0.x == glyph.x && $0.y == glyph.y } }
        }
        let whole = try Self.header(Self.call(folder: "garden", took: "4.2s"))
        #expect(whole.height == plain.height)
        #expect(added(whole).count == 10 && Set(added(whole).map { $0.y.rounded() }).count == 1)
        // A long folder is cut before the card's buttons, its time kept whole.
        let long = try Self.header(Self.call(folder: String(repeating: "garden", count: 40), took: "4.2s"))
        let wrap = try #require(long.controls.first { $0.action == "wrap" }), last = try #require(added(long).map(\.x).max())
        #expect(added(long).count > 20 && CGFloat(last) < wrap.rect.minX)
    }

    /// Wrap lines is where the page has it: left of Copy, or in its place when the command printed nothing; in the corner of
    /// another call's card, whose lines end short of it. Without it an output's lines wrap.
    @Test func wrapLinesStandsWhereThePageHasIt() throws {
        func buttons(_ item: TranscriptItem) throws -> [String: CGRect] {
            Dictionary(try Self.header(item).controls.filter { $0.action != "toggle" }.map { ($0.action, $0.rect) }) { first, _ in first }
        }
        let both = try buttons(Self.call()), silent = try buttons(Self.call(output: ""))
        let copy = try #require(both["copy-shell"]), wrap = try #require(both["wrap"])
        #expect(copy.minX - wrap.minX == 26 && copy.minY == wrap.minY)
        #expect(silent == ["wrap": copy])
        #expect(try buttons(Self.call(wraps: nil)) == ["copy-shell": copy])
        #expect(try buttons(Self.call(command: nil, wraps: nil)).isEmpty)
        let corner = try #require(try buttons(Self.call(command: nil))["wrap"])

        let long = String(repeating: "oak ash elm ", count: 60)
        func line(_ item: TranscriptItem) throws -> LaidBlock {
            let document = TranscriptDocument(metrics: .mac, width: 520, presenter: MacAgentPanePresenter())
            document.setItems([item])
            return document.laidBlock(try #require((0..<document.blockCount).first { document.blocks[$0].kind == .toolLine })).block
        }
        for command in ["measure oak", nil] {
            #expect(try line(Self.call(output: long, command: command, wraps: true)).lines.count > 1)
            #expect(try line(Self.call(output: long, command: command, wraps: nil)).lines.count > 1)
            let flat = try line(Self.call(output: long, command: command, wraps: false))
            #expect(flat.lines.count == 1 && flat.sideways != nil)
        }
        let beside = try line(Self.call(output: long, command: nil))
        #expect(try #require(beside.lines.map(PaneTableTests.right).max()) < corner.minX)
    }

    /// Another call's card in a 612 px column, as measured on the page: its lines 12 in and wrapping before 536, hanging 14.45;
    /// Wrap lines from 548 to 574, 4 under the card's top; unwrapped, the lines are cut at 548.
    @Test func anotherCallsCardIsThePages() throws {
        let long = String(repeating: "oak ash elm ", count: 60), width: CGFloat = 658, left: CGFloat = 30
        let head = try Self.header(Self.call(output: long, command: nil), width: width)
        let card = try #require(head.rects.first { $0.color == MacColor.cardRing.index }).rect
        #expect(card.minX == left && card.width == 612)
        #expect(head.controls.first { $0.action == "wrap" }?.rect == CGRect(x: left + 548, y: card.minY + 4, width: 26, height: 26))
        func line(wraps: Bool) throws -> LaidBlock {
            let document = TranscriptDocument(metrics: .mac, width: width, presenter: MacAgentPanePresenter())
            document.setItems([Self.call(output: long, command: nil, wraps: wraps)])
            return document.laidBlock(try #require((0..<document.blockCount).first { document.blocks[$0].kind == .toolLine })).block
        }
        let wrapped = try line(wraps: true), rows = Dictionary(grouping: wrapped.glyphs) { $0.y.rounded() }.sorted { $0.key < $1.key }
        let starts = rows.compactMap { $0.value.map(\.x).min().map(CGFloat.init) }
        #expect(starts.count > 2 && abs(starts[0] - (left + 12)) < 2)
        #expect(starts.dropFirst().allSatisfy { abs($0 - starts[0] - 14.45) < 0.5 }, "\(starts)")
        #expect(try #require(wrapped.lines.map(PaneTableTests.right).max()) <= left + 536.5)
        let box = try #require(try line(wraps: false).sideways).rect
        #expect(box.minX == left && box.maxX == left + 548)
    }

    /// Wrap lines shows while the pointer is on the card, its row over it aside, and takes a press over the lines under it.
    @Test(arguments: ["measure oak", nil])
    func wrapLinesShowsOnTheCard(command: String?) throws {
        let view = try #require(MetalTranscriptNSView(presenter: MacAgentPanePresenter()))
        view.setFrameSize(NSSize(width: 520, height: 600))
        view.setItems([Self.call(output: (1...30).map { "oak \($0)" }.joined(separator: "\n"), command: command)])
        let surface = view.surface, viewport = surface.viewport
        _ = viewport.frame()
        let head = surface.document.laidBlock(0).block, wrap = try #require(head.controls.first { $0.action == "wrap" })
        let glyph = try #require(head.icons.first { $0.name == MacAgentPaneMarks.icon("text.wrap") })
        surface.hover(at: CGPoint(x: 100, y: 16))
        #expect(surface.hoveredCard == nil && !glyph.isDrawn(hovered: false))
        // Over the box's lines, far down.
        surface.hover(at: CGPoint(x: 100, y: head.height + 100))
        #expect(surface.hoveredCard?.contains(0) == true && glyph.isDrawn(hovered: true))
        surface.scrollBox("call", by: 200)
        _ = viewport.frame()
        for y in [wrap.rect.minY + 1, wrap.rect.maxY - 1] {
            let under = try #require(viewport.control(at: CGPoint(x: wrap.rect.midX, y: y)))
            #expect(surface.document.control(under)?.control.action == "wrap")
        }
    }

    /// The key of the opened run a row is in goes with its item, and draws nothing.
    @Test func aRowInARunSaysWhichAndDrawsTheSame() throws {
        let alone = Self.call(took: "4.2s"), inside = Self.call(took: "4.2s", runs: ["run:activity-2"])
        #expect(MacAgentPaneMarks.runs(alone).isEmpty)
        #expect(MacAgentPaneMarks.runs(inside) == ["run:activity-2"])
        let one = try Self.header(alone), other = try Self.header(inside)
        #expect(one.height == other.height && one.text == other.text && one.glyphs.count == other.glyphs.count)
    }
}
#endif
