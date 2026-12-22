#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import Testing

/// An opened shell call's card says what the page's says around the command (ShellBlock.tsx): the folder it ran in and how
/// long it took beside "Shell", and a failed one's exit code between the command and its output.
@MainActor @Suite("Shell card words")
struct ShellCardWordsTests {
    /// An opened call as the page sends it, its output one line.
    static func call(folder: String = "", took: String = "", exit: String = "", output: String = "4.2 m", runs: [String] = []) -> TranscriptItem {
        var row = MacAgentPanePageRow(kind: .line)
        (row.label, row.icon, row.command, row.toggles) = ("Measured the oak", "tool.shell", "measure oak", true)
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
