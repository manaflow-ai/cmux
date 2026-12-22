import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import CoreText
import Foundation
import Testing

/// A steered, streaming chat with long shell calls through the Metal side, live and cold, against React's rows
/// (``AgentPaneMetalStreamReplay``; dogfood on 534fcb5: the turn's end folded the person's message, every line of a
/// heredoc command drew over the rows under its row, the failed tags over each other).
@Suite("Metal transcript steered stream")
struct AgentPaneMetalStreamTests {
    typealias Replay = AgentPaneMetalStreamReplay

    /// The rows that draw, as `role:text` (a footer as `footer`, a fold as its words), top to bottom.
    static func rows(_ document: TranscriptDocument) -> [String] {
        document.items.filter { $0.title != MacAgentPaneMarks.hidden }.map { item in
            if item.id.hasPrefix("superseded-") || item.id.hasPrefix("reply-footer-") { return "footer" }
            if item.id.hasPrefix("fold-") { return "fold:" + MacAgentPaneMarks.plainTitle(item.title) }
            if item.kind == .tool || item.kind == .diff { return "tool:" + item.id }
            return "\(item.role == .user ? "user" : "agent"):" + String(decoding: item.text, as: UTF8.self)
        }
    }

    /// While the turn runs, the rows are React's (direct.ts, turns.ts `supersededFooters`; replayed through the
    /// page's reducer on this fixture's shape): the answer up to "Which", its stretch's footer, the person's message, then
    /// the answer's last words after the agent read it (" way is the pond?" and a lone "S": the agent stopped there to
    /// answer) as their own row, then the replies and calls. Streamed record by record or read cold, the same rows at
    /// the same places, so no row keeps a stale height (a blank band) once the reply moved on.
    @Test(.timeLimit(.minutes(2)))
    func aMessageIntoAStreamingReplyKeepsReactsOrder() async throws {
        let live = try await Replay.document(live: true)
        let cold = try await Replay.document(live: false)
        let rows = Self.rows(live)
        let prompt = try #require(rows.firstIndex { $0.hasPrefix("user:explain how") })
        let steer = try #require(rows.firstIndex { $0 == "user:and chart the visits for each hour too" })
        #expect(rows[prompt + 1].hasPrefix("agent:# How Bees Find Flowers") && rows[prompt + 1].hasSuffix("\u{201C}Which"))
        #expect(rows[steer - 1] == "footer", "\(rows)")
        #expect(rows[steer + 1] == "agent: way is the pond?\u{201D}\n\nS", "\(rows)")
        #expect(rows[steer + 2].hasPrefix("agent:I\u{2019}ll total the counts"))
        #expect(rows.filter { $0.hasPrefix("tool:") }.count == 8)
        #expect(Self.rows(cold) == rows)
        let livePlaced = Replay.placed(live), coldPlaced = Replay.placed(cold)
        #expect(livePlaced.map(\.item.id) == coldPlaced.map(\.item.id))
        #expect(livePlaced.map(\.top) == coldPlaced.map(\.top), "live\n\(Replay.dump(livePlaced))\ncold\n\(Replay.dump(coldPlaced))")
        #expect(live.totalHeight == cold.totalHeight)
    }

    /// At the turn's end the person's message stays in sight, and the answer over it with its footer: the turn's
    /// "Worked for" folds only the stretch after the message, timed from it, then the final reply and the turn's
    /// footer (turns.ts `foldSegments` in order, `steerDialogueIn`: React's rows for this chat ended).
    @Test(.timeLimit(.minutes(2)), arguments: [true, false])
    func theTurnsEndFoldsOnlyTheWorkAfterTheMessage(live: Bool) async throws {
        let ended = Replay.ended()
        let document = try await Replay.document(ended.records, live: live)
        let steerAt = try #require(Replay.record("user_message", "promptId", "p-steer")?["at"] as? Double)
        let seconds = Int(((ended.end - steerAt) / 1000).rounded(.down))
        let rows = Self.rows(document)
        #expect(rows.count == 7, "\(rows)")
        guard rows.count == 7 else { return }
        #expect(rows[0].hasPrefix("user:explain how"))
        #expect(rows[1].hasSuffix("\u{201C}Which"))
        #expect(rows[2] == "footer")
        #expect(rows[3] == "user:and chart the visits for each hour too")
        #expect(rows[4] == "fold:Worked for \(seconds)s")
        #expect(rows[5] == "agent:" + ended.final)
        #expect(rows[6] == "footer")
        let unfit = Replay.placed(document).filter { Replay.overflow($0.laid) > 0.5 }
        #expect(unfit.isEmpty, "\(unfit.map(\.item.id))")
    }

    /// A shell row is one line as React's `.cv-command__text` (`nowrap`, ellipsis): a multi-line heredoc command reads
    /// as its first line and "…", and no block's text draws past its own height, so no row draws over the next.
    @Test(.timeLimit(.minutes(2)), arguments: [true, false])
    func everyRowsTextFitsItsRow(live: Bool) async throws {
        let document = try await Replay.document(live: live)
        let placed = Replay.placed(document)
        let dump = Replay.dump(placed)
        let unfit = placed.filter { Replay.overflow($0.laid) > 0.5 }
        #expect(unfit.isEmpty, "text past its block: \(unfit.map(\.item.id))\n\(dump)")
        // The column's right edge at 462 (MacAgentPanePresenter `column`: 17.5 in from the side under 720 wide).
        let right: CGFloat = 462 - 17.5
        let shells = placed.filter { $0.item.id.hasPrefix("cexec-") && $0.item.title.hasPrefix("Run `") }
        #expect(shells.count == 8, "\(dump)")
        for row in shells {
            #expect(row.laid.lines.count == 1, "\(row.item.id): \(row.laid.text)")
            #expect(!row.laid.text.contains("\n"))
            // Nothing drawn past the column, the red tag included.
            let ink = row.laid.lines.map { $0.origin.x + CGFloat(CTLineGetTypographicBounds($0.line, nil, nil, nil)) }
            #expect(ink.allSatisfy { $0 <= right + 0.5 }, "\(row.item.id) runs past the column: \(row.laid.text)")
        }
        // React's words (commandActions.ts `wholeLine`): the first line, "…" for the steps after it, cut at the row.
        let chart = try #require(shells.first { $0.item.id == "cexec-a3" })
        #expect(chart.laid.text.hasPrefix("Ran install -d \"$PWD/charts/Honeybee"))
        #expect(chart.laid.text.contains("\u{2026}"))
        let failed = shells.filter { $0.item.status == .failed }
        #expect(failed.count == 5)
        #expect(failed.allSatisfy { $0.laid.text.hasSuffix("  failed") })
    }
}
