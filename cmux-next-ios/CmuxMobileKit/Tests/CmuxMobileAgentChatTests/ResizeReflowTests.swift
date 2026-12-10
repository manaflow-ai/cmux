#if os(iOS)
import Foundation
import QuartzCore
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// Leo, 2026-11-29 (c-1105ee4cc6): "We probably want stuff like that for iOS as well. But I mean,
/// like we're just still too fucking slow. ... we don't fucking adjust fast like Claude Code does
/// when the, you know, the pane is resized or whatever."
///
/// A width change (rotation, Split View, a Stage Manager drag) on a long transcript: what the main
/// thread spends per step, how long until every row has its height at the new width, and how many
/// rows were laid out for it. Prints `RESIZE-BENCH` lines (the before and after of the PR).
@MainActor
@Suite(.serialized) struct ResizeReflowTests {
    static let paragraph = "The resize path lays the transcript out again at the new width, and a long chat "
        + "has hundreds of turns, so whatever it does per row it does hundreds of times while the reader "
        + "waits for the rows on screen to settle at their new place."

    static func turn(_ n: Int) -> [AgentSessionEvent] {
        let answer = "Answer **\(n)**\n\n\(paragraph)\n\n\(paragraph) \(paragraph)\n\n- one \(paragraph)\n- two\n\n"
            + "```swift\nlet x = \(n)\nlet y = x * 2\n```\n\n\(paragraph)\n"
        return [
            .userMessage(text: "prompt \(n): \(paragraph)", promptId: "p\(n)", turnId: "t\(n)", attachments: [], at: SmoothChatTests.at),
            .turnStarted(turnId: "t\(n)", at: SmoothChatTests.at),
            .update(.agentMessageChunk(text: answer, messageId: "m\(n)")),
            .turnResult(turnId: "t\(n)", status: .completed, errorText: nil, at: SmoothChatTests.at),
        ]
    }

    static func list(turns: Int, width: CGFloat = 390) async -> ChatTranscriptList {
        let store = AgentChatStore(source: SmoothChatTests.Silent())
        store.nextFrame = nil
        store.apply(.batch((0..<turns).flatMap { turn($0) }))
        let list = ChatTranscriptList(store: store, surface: AgentChatSurface())
        list.collectionView.frame = CGRect(x: 0, y: 0, width: width, height: 800)
        list.boundsMayHaveChanged()
        list.collectionView.layoutIfNeeded()
        _ = await settle(list)
        atNewest(list)
        _ = await settle(list)
        return list
    }

    /// The list at its newest row, as the controller keeps a following reader. Left at offset 0 the
    /// reader sits at the oldest turn kept: the read-ahead brings spilled turns back from disk and the
    /// resting spill sends them out again, so a measured width change also lays those turns out
    /// (CI, 11-30: 2067 rows laid for 945; `session-start` and the oldest kept turn left at estimates).
    static func atNewest(_ list: ChatTranscriptList) {
        let view = list.collectionView
        view.layoutIfNeeded()
        view.contentOffset.y = max(view.contentSize.height + view.adjustedContentInset.bottom - view.bounds.height,
                                   -view.adjustedContentInset.top)
        view.layoutIfNeeded()
    }

    /// Runs the main queue until no native layout is on its way; the seconds that took.
    static func settle(_ list: ChatTranscriptList, limit: Double = 60) async -> Double {
        let start = CACurrentMediaTime()
        while list.layoutsPending > 0, CACurrentMediaTime() - start < limit {
            try? await Task.sleep(for: .milliseconds(2))
            list.collectionView.layoutIfNeeded()
        }
        return CACurrentMediaTime() - start
    }

    /// One width step as the controller takes it: the frame, the list's environment, a layout pass.
    static func step(_ list: ChatTranscriptList, to width: CGFloat) -> Double {
        let start = CACurrentMediaTime()
        list.collectionView.frame.size.width = width
        list.boundsMayHaveChanged()
        list.collectionView.layoutIfNeeded()
        let spent = CACurrentMediaTime() - start
        // The controller keeps a following reader at the newest row as heights change.
        atNewest(list)
        return spent
    }

    static func ms(_ seconds: Double) -> String { String(format: "%.2f", seconds * 1000) }

    static func percentile(_ values: [Double], _ p: Double) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        return sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded()))]
    }

    /// A rotation: one width step and back, at 100 and 400 turns.
    @Test(arguments: [100, 400]) func rotation(turns: Int) async {
        let list = await Self.list(turns: turns)
        let rows = list.layout.items.count
        for (label, width) in [("land", CGFloat(844)), ("port", CGFloat(390))] {
            let laid = list.layoutsLaidOffMain
            let main = Self.step(list, to: width)
            let settled = await Self.settle(list)
            print("RESIZE-BENCH rotate turns=\(turns) rows=\(rows) dir=\(label) main_ms=\(Self.ms(main)) "
                + "settle_ms=\(Self.ms(settled)) laid_off_main=\(list.layoutsLaidOffMain - laid)")
        }
    }

    /// A Stage Manager drag: 40 steps of 8 pt, one per 120 Hz frame, then the settle after the last.
    @Test(arguments: [100, 400]) func drag(turns: Int) async {
        let list = await Self.list(turns: turns)
        let rows = list.layout.items.count
        let laid = list.layoutsLaidOffMain
        var steps: [Double] = []
        for i in 1...40 {
            steps.append(Self.step(list, to: 390 + CGFloat(i) * 8))
            try? await Task.sleep(for: .milliseconds(8))
        }
        let settled = await Self.settle(list)
        print("RESIZE-BENCH drag turns=\(turns) rows=\(rows) steps=40 main_p50_ms=\(Self.ms(Self.percentile(steps, 0.5))) "
            + "main_p95_ms=\(Self.ms(Self.percentile(steps, 0.95))) main_max_ms=\(Self.ms(steps.max() ?? 0)) "
            + "settle_after_last_ms=\(Self.ms(settled)) laid_off_main=\(list.layoutsLaidOffMain - laid)")
    }

    // MARK: Guards

    /// The detector for whole-transcript layout per width step: ten width steps before any layout
    /// lands lay out the rows once at the last width, plus at most one batch for each width gone.
    /// Before, every step laid out every native row of the transcript off the main thread (eleven
    /// times the rows here), and the rows on screen waited behind that work.
    @Test func aSupersededWidthLaysOutOneBatchNotTheTranscript() async {
        let list = await Self.list(turns: 200)
        let laid = list.layoutsLaidOffMain
        for i in 1...10 { _ = Self.step(list, to: 390 + CGFloat(i) * 8) }
        _ = Self.step(list, to: 600)
        let laidForLast = list.layoutsPending
        _ = await Self.settle(list)
        let spent = list.layoutsLaidOffMain - laid
        #expect(laidForLast > 400, "the transcript has few native rows (\(laidForLast)): not a long transcript")
        #expect(spent <= laidForLast + 10 * ChatNativeLayouts.batch,
                "a width change laid out \(spent) rows off the main thread for \(laidForLast) rows at the last width (made now \(list.layoutsMadeNow), landed \(list.layoutsMadeOffMain))")
        #expect(list.layoutsPending == 0)
        let estimated = list.layout.items.filter { list.canLayOut($0.id) && !$0.exact }.map(\.id)
        #expect(estimated.isEmpty, "\(estimated.count) native rows kept their estimate: \(estimated.prefix(8).map(list.layoutState))")
    }

    /// The rows around the screen get their layout first: a width change's batches start at the
    /// rows nearest the middle of what the reader sees, not at the transcript's oldest row.
    @Test func nearestRowsComeFirst() {
        let ids = (0..<10).map { "r\($0)" }
        let order = ChatTranscriptList.nearestFirst(ids + ["gone"], center: 7) { Int($0.dropFirst()) }
        #expect(order == ["r7", "r6", "r8", "r5", "r9", "r4", "r3", "r2", "r1", "r0", "gone"])
    }
}
#endif
