import CmuxMetalTranscript
import Foundation
#if DEBUG || CMUX_BENCH_HOOKS

/// The room over a page's row: the page's own gap, or from a page that sends none the presenter's and what it falls short of React's.
nonisolated extension AgentPaneMetalPageItem {
    static func isWork(_ above: Above) -> Bool {
        switch above {
        case .line, .file, .detail, .head(open: true): true
        default: false
        }
    }

    /// What a footer stands under, for its room (`MacAgentPaneCards` `footer`).
    var footerRoom: String {
        guard row.above == nil, row.quiet != true else { return "" }
        return switch above {
        case .text(let fenced): fenced ? "" : "pad"
        case .head(open: false), .prompt: "fold"
        case .card: "card"
        case .error, .footer, .none: ""
        case .head, .line, .trailing, .within, .file, .detail, .details: "pad"
        }
    }

    /// `title` with the row's room: the page's own gap over it, as this row's block and the one over it stand in React's boxes. From
    /// an older build, which sent none, what the presenter's gap falls short of it.
    func roomed(_ title: String) -> String {
        let runs = (row.run ?? []).map(Self.plain)
        if row.k == .footer, row.quiet == true { return MacAgentPaneMarks.roomed(title, 0, whole: true, runs: runs) }
        guard let gap = row.above else { return MacAgentPaneMarks.roomed(title, between + (past ? passed : onCard && row.k != .edit ? -16 : 0) + left, runs: runs) }
        return MacAgentPaneMarks.roomed(title, gap + under + inside + left, whole: true, runs: runs)
    }

    /// The call that Raw opened has 8 under it, as the call around it has, which the last of its parts does not know it is.
    private var left: Double { above == .detail(raw: true) && row.part != "raw" ? 8 : 0 }

    /// What of React's box the block over this one leaves under it.
    private var under: Double {
        switch above {
        // A turn's closed line draws 24 of its 40. The card of one that failed is 3 lower there (measured).
        case .head(open: false): row.k == .error ? 19 : 16
        case .within(let over), .details(let over): -over
        // The error card's block ends 11 under the card.
        case .error: -11
        default: 0
        }
    }

    /// Where this row's block begins in React's box.
    private var inside: Double {
        switch row.k {
        case .head: 4
        // Its buttons' middle, 5 under the block's top, is in the middle of a 32 px row.
        case .footer: 11
        // Its box is 16 under the message's card, where its block begins.
        case .note where row.look == "details": -16
        // The card is 19 under its block's top.
        case .error: -19
        // The presenter's room under the chat has the 24 a turn's footer keeps in it.
        case .end: -24
        default: 0
        }
    }

    /// Points more over the row than the presenter's own gap (``MacAgentPanePresenter/gapAbove``), which goes by the kinds of the
    /// two items and takes an empty footer between them for a line, and the page's card under a call's line for words: `between`, and
    /// `passed` past such a footer, or 16 less under such a card, whose height has its own room.

    /// What the presenter's gap under a line falls short of the one under what is over the empty footer.
    private var passed: Double {
        switch (above, row.k) {
        case (.prompt, .head): 36
        case (.prompt, .line), (.prompt, .live), (.prompt, .note), (.prompt, .diff): 32
        case (.prompt, .text), (.prompt, .edit), (.text, .line), (.text, .head), (.text, .live), (.text, .note), (.text, .diff): 16
        case (.text, .text): 8
        default: 0
        }
    }

    /// The pairs React spaces by what they are (transcriptGrid.ts `transcriptGap`), which their kinds do not say. A turn's line is
    /// in a 40 px row (its rule at the end of it), of which its drawing takes 20 from the 4th on while it is closed, and all but
    /// those 4 while it is open.
    private var between: Double {
        switch (row.k, above) {
        // A turn that began by itself, right under the one before: its turn's room.
        case (.text, .footer): 16
        // One that failed under one whose buttons stay.
        case (.head, .footer(stays: true)): 4
        case (.head, .footer), (.head, .line), (.head, .file), (.head, .detail), (.head, .card), (.head, .error), (.head, .head(open: false)): 20
        case (.head, .head(open: true)): 4
        case (.head, .text): 12
        case (.prompt, .head(open: false)): 16
        // The status under a bubble (waiting to be read, how it was sent) belongs to it: 9 under it, the live line 13 under.
        case (.note, .prompt) where row.trailing == true: -15
        case (.live, .trailing): -3
        case (_, .trailing): 13
        // Under a turn's closed line the first row of its work clears the line's rule.
        case (.line, .head(open: false)), (.live, .head(open: false)), (.note, .head(open: false)): 16
        // Another agent's message there begins the next turn.
        case (.received, .head(open: false)): 32
        case (.line, .footer), (.received, .footer), (.live, .footer): 16
        case (.received, .prompt): 32
        case (.received, .text), (.received, .card), (.line, .card), (.note, .card): 16
        // The live line stands 8 under any row, a block under a bubble.
        case (.live, .text), (.live, .prompt): -8
        case (.live, .line), (.live, .file), (.live, .detail), (.live, .card): 8
        // An opened call's cards stand 2 under its line, and 8 apart, which the one over keeps, as its pictures do.
        case (.field, .line(shows: false)), (.result, .line(shows: false)), (.found, .line(shows: false)): 2
        // So do the call's machine name over them, and its Raw under them.
        case (.note, .line(shows: false)) where row.look != nil, (.note, .detail) where row.look != nil: 2
        default: 0
        }
    }
}
#endif
