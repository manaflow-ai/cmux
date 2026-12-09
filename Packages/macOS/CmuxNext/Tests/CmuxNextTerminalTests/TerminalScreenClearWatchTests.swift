@testable import CmuxNextTerminal
import Foundation
import Testing

/// What a zoom keeps a terminal's last picture for (``TerminalFramePresenter/keepsForRepaint(_:of:age:)``), in its
/// three pure parts: which output is a full clear of the screen (``TerminalScreenClearWatch``), which new grid the
/// program answered with one (``TerminalClearAfterGrid``), and the keep's own rule. Aziz, 2026-12-01, a zoomed Claude
/// Code: "the terminal disappears briefly towards the end of the full screen transition". Such a program erases its
/// primary screen when it hears a new grid and repaints it later; a shell does not, and its zoom must not wait.
@Suite struct TerminalScreenClearWatchTests {
    static func clears(_ chunks: [String]) -> [Bool] {
        var watch = TerminalScreenClearWatch()
        return chunks.map { watch.clears(Data($0.utf8)) }
    }

    /// ED 2, and ED 0 with the cursor at home, are a full clear, as Ghostty counts one. The first is how an inline agent
    /// TUI answers a new grid (the screen and the scrollback erased, the cursor home).
    @Test(arguments: [
        "\u{1B}[2J",
        "\u{1B}[2J\u{1B}[3J\u{1B}[H",
        "text\r\n\u{1B}[2J",
        "\u{1B}[H\u{1B}[J",
        "\u{1B}[H\u{1B}[0J",
        "\u{1B}[1;1H\u{1B}[J",
        "\u{1B}[;H\u{1B}[J",
        "\u{1B}[1;1f\u{1B}[0J",
        "\u{1B}[H\u{1B}[0m\u{1B}[?25l\u{1B}[J",
        "\u{1B}]0;title\u{07}\u{1B}[H\u{1B}[J",
    ])
    func aFullClearIsSeen(_ output: String) {
        #expect(Self.clears([output]) == [true], "\(output.debugDescription) was not read as a full clear")
    }

    /// What a shell and a line editor send is no full clear: an erase from where the prompt is, an erase of a line, an
    /// erase above, the scrollback's erase alone, a cursor home that something was printed after, or a selective erase.
    /// Only the exact parameters count: a form no program was seen to send (`2;`) arms nothing.
    @Test(arguments: [
        "plain output\r\n",
        "\r\u{1B}[J",
        "\u{1B}[J",
        "\u{1B}[0J",
        "\u{1B}[K",
        "\u{1B}[2K",
        "\u{1B}[1J",
        "\u{1B}[3J",
        "\u{1B}[5;1H\u{1B}[J",
        "\u{1B}[Hprompt\u{1B}[J",
        "\u{1B}[H\r\n\u{1B}[J",
        "\u{1B}[H\u{1B}[2B\u{1B}[J",
        "\u{1B}[22J",
        "\u{1B}[?2J",
        "\u{1B}[2;J",
        "\u{1B}[1;1;1H\u{1B}[J",
    ])
    func aShellsOutputIsNoFullClear(_ output: String) {
        #expect(Self.clears([output]) == [false], "\(output.debugDescription) was read as a full clear")
    }

    /// A PTY read can cut the sequence anywhere: the clear is seen in the chunk that ends it, once, and a cursor home
    /// in one chunk still counts for the erase in the next.
    @Test(arguments: [
        ["\u{1B}", "[2J"],
        ["\u{1B}[", "2J"],
        ["\u{1B}[2", "J"],
        ["text \u{1B}", "[", "2", "J"],
        ["\u{1B}[H", "\u{1B}[J"],
        ["\u{1B}[1;", "1H\u{1B}", "[0J"],
    ])
    func aClearCutByThePTYReadIsSeenInTheChunkThatEndsIt(_ chunks: [String]) {
        let seen = Self.clears(chunks)
        #expect(seen == chunks.indices.map { $0 == chunks.count - 1 }, "\(chunks.map(\.debugDescription)): seen \(seen)")
    }

    /// A cursor home in one chunk does not count once the next chunk printed before its erase.
    @Test func aHomeFromAnEarlierChunkIsLostToWhatIsPrintedAfterIt() {
        #expect(Self.clears(["\u{1B}[H", "x", "\u{1B}[J"]) == [false, false, false])
        #expect(Self.clears(["\u{1B}[H", "\u{1B}[0m", "\u{1B}[J"]) == [false, false, true])
    }

    // MARK: Which grid the program answered

    static let erase = Data("\u{1B}[2J\u{1B}[3J\u{1B}[H".utf8)
    static let ms: UInt64 = 1_000_000

    /// A full clear of the primary screen within a second of a new grid is the program's answer to it, counted once.
    @Test func aClearSoonAfterANewGridAnswersIt() {
        var window = TerminalClearAfterGrid()
        let went = 5_000 * Self.ms
        let plain = window.answers(Data("resized\r\n".utf8), gridWentAt: went, alternateScreen: false) { went + 3 * Self.ms }
        #expect(!plain)
        let cleared = window.answers(Self.erase, gridWentAt: went, alternateScreen: false) { went + 40 * Self.ms }
        #expect(cleared, "a full clear 40 ms after the grid was not its answer")
        let again = window.answers(Self.erase, gridWentAt: went, alternateScreen: false) { went + 80 * Self.ms }
        #expect(!again, "one grid was answered twice")
    }

    /// No grid went, the clear came more than a second after the grid, or a full-screen program draws the screen: no
    /// answer. A later grid is read anew.
    @Test func aClearThatIsNoAnswerToAGrid() {
        var window = TerminalClearAfterGrid()
        var asked = 0
        let none = window.answers(Self.erase, gridWentAt: 0, alternateScreen: false) { asked += 1; return 1 }
        #expect(!none && asked == 0, "output before any grid read the clock or counted")
        let went = 5_000 * Self.ms
        let late = window.answers(Self.erase, gridWentAt: went, alternateScreen: false) { went + TerminalClearAfterGrid.length + 1 }
        #expect(!late, "a clear over a second after the grid counted as its answer")
        asked = 0
        let after = window.answers(Self.erase, gridWentAt: went, alternateScreen: false) { asked += 1; return went + 2 }
        #expect(!after && asked == 0, "a grid whose time is over still reads output: \(asked) clock reads")
        let next = went + 3_000 * Self.ms
        let alternate = window.answers(Self.erase, gridWentAt: next, alternateScreen: true) { next + Self.ms }
        #expect(!alternate, "a full-screen program's clear counted")
        let primary = window.answers(Self.erase, gridWentAt: next, alternateScreen: false) { next + 2 * Self.ms }
        #expect(primary, "the next grid's clear was not read")
    }

    /// A clear cut by the PTY read across two chunks after one grid is its answer; one whose first half came for the
    /// grid before is not carried to the next grid.
    @Test func aCutClearIsCarriedWithinOneGridOnly() {
        var window = TerminalClearAfterGrid()
        let went = 5_000 * Self.ms
        let first = window.answers(Data("\u{1B}[2".utf8), gridWentAt: went, alternateScreen: false) { went + Self.ms }
        let second = window.answers(Data("J".utf8), gridWentAt: went, alternateScreen: false) { went + 2 * Self.ms }
        #expect(!first && second)
        let next = went + 100 * Self.ms
        let half = window.answers(Data("\u{1B}[2".utf8), gridWentAt: next, alternateScreen: false) { next + Self.ms }
        let later = next + 100 * Self.ms
        let other = window.answers(Data("J".utf8), gridWentAt: later, alternateScreen: false) { later + Self.ms }
        #expect(!half && !other, "half a clear from one grid ended as the next grid's answer")
    }

    // MARK: The keep's rule

    /// The keep holds a frame of the new size only, and a whole picture drawn before the grid went; it ends with the
    /// program's whole picture at the grid, after ``TerminalFramePresenter/repaintKeepTicks`` refreshes, for a size
    /// that is no longer wanted, and for a full-screen program.
    @MainActor @Test func theKeepWaitsForTheRepaintWithinItsBound() {
        typealias Presenter = TerminalFramePresenter
        let bound = Presenter.repaintKeepTicks
        #expect(bound == 36, "the keep's bound is \(bound) refreshes, not 36")
        #expect(Presenter.keepsForRepaint(sizeOnly: true, programDrew: false, age: 0, sizeIsWanted: true, gridWaits: false, alternateScreen: false))
        #expect(Presenter.keepsForRepaint(sizeOnly: true, programDrew: false, age: bound - 1, sizeIsWanted: true, gridWaits: false, alternateScreen: false))
        #expect(!Presenter.keepsForRepaint(sizeOnly: true, programDrew: false, age: bound, sizeIsWanted: true, gridWaits: false, alternateScreen: false),
                "the keep outlived its bound")
        #expect(!Presenter.keepsForRepaint(sizeOnly: false, programDrew: true, age: 3, sizeIsWanted: true, gridWaits: false, alternateScreen: false),
                "the program's whole picture at the grid was kept back")
        #expect(Presenter.keepsForRepaint(sizeOnly: false, programDrew: true, age: 3, sizeIsWanted: true, gridWaits: true, alternateScreen: false),
                "a whole picture drawn before the grid went ended the keep")
        #expect(!Presenter.keepsForRepaint(sizeOnly: true, programDrew: false, age: 3, sizeIsWanted: false, gridWaits: false, alternateScreen: false),
                "a size that is no longer wanted was kept back")
        #expect(!Presenter.keepsForRepaint(sizeOnly: true, programDrew: false, age: 3, sizeIsWanted: true, gridWaits: false, alternateScreen: true),
                "a full-screen program's terminal was kept")
        #expect(!Presenter.keepsForRepaint(sizeOnly: false, programDrew: false, age: 3, sizeIsWanted: true, gridWaits: false, alternateScreen: false),
                "a frame that is not drawn was counted as kept for the program")
    }
}
