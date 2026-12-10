import CmuxMobileMarkdown
import Foundation
import Testing
@testable import CmuxMobileAgentChat
#if os(iOS)
import UIKit

/// The work one streamed token costs the transcript is the rows it changed, not the rows of the
/// turn it grows. The energy bench's stream-chat case (one long answer, 40 turns above it) read
/// 8 to 25% of a core in the simulator: every token made, compared and estimated every block of
/// the answer again (about 150 of them by its end) and offered every row of the chat to the
/// warm-up. Counted here per 1,000 tokens of that answer.
@MainActor
@Suite struct StreamingWorkTests {
    static let tokens = 1_000
    static let tokenSize = 6

    /// 40 finished turns, then a running turn whose answer holds all of the bench's long answer
    /// but its last 1,000 tokens; the reader scrolled up, as the bench leaves it.
    static func streamingChat() -> (store: AgentChatStore, list: ChatTranscriptList, rest: [String]) {
        let answer = Array(MockStressContent.streamedAnswer)
        let split = answer.count - tokens * tokenSize
        let rest = stride(from: split, to: answer.count, by: tokenSize).map { String(answer[$0..<min($0 + tokenSize, answer.count)]) }
        let store = AgentChatStore(source: SmoothChatTests.Silent())
        store.nextFrame = nil
        store.apply(.batch((0..<40).flatMap { SmoothChatTests.turn($0) } + [
            .userMessage(text: "stream", promptId: "p40", turnId: "t40", attachments: [], at: SmoothChatTests.at),
            .turnStarted(turnId: "t40", at: SmoothChatTests.at),
            .update(.agentMessageChunk(text: String(answer[..<split]), messageId: "m40")),
        ]))
        let surface = AgentChatSurface()
        let list = ChatTranscriptList(store: store, surface: surface)
        list.collectionView.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
        list.boundsMayHaveChanged()
        list.collectionView.layoutIfNeeded()
        surface.following = false
        list.collectionView.contentOffset = .zero
        return (store, list, rest)
    }

    /// What a list built from scratch shows for `store`: the streamed list must match it.
    static func freshRows(_ store: AgentChatStore) -> (ids: [String], rows: [ChatRow?]) {
        let fresh = ChatTranscriptList(store: store, surface: AgentChatSurface())
        fresh.collectionView.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
        fresh.boundsMayHaveChanged()
        let ids = fresh.layout.items.map(\.id)
        return (ids, ids.map { fresh.row($0) })
    }

    @Test func aTokenWeighsTheRowsItChangedNotItsTurn() {
        let (store, list, rest) = Self.streamingChat()
        #expect(rest.count == Self.tokens)
        let answerBlocks = list.layout.items.filter { $0.id.hasPrefix("m-m40#") }.count
        #expect(answerBlocks > 80, "the answer has \(answerBlocks) blocks")
        let made = list.builder.rowsMade, weighed = list.rowsWeighed, offered = list.warmUpOffers
        for (index, token) in rest.enumerated() {
            store.apply(.update(.agentMessageChunk(text: token, messageId: "m40")))
            list.reload()
            if index % 250 == 249 {
                // Nothing lost or stale: the streamed list shows what a list built now shows.
                let fresh = Self.freshRows(store)
                let ids = list.layout.items.map(\.id)
                #expect(ids == fresh.ids, "after \(index + 1) tokens")
                #expect(ids.map { list.row($0) } == fresh.rows, "after \(index + 1) tokens")
            }
        }
        let rowsMade = list.builder.rowsMade - made
        let rowsWeighed = list.rowsWeighed - weighed
        let warmUpOffers = list.warmUpOffers - offered
        // The prompt, the working line and the one or two blocks the token changed.
        #expect(rowsMade <= 5 * Self.tokens, "rows made per \(Self.tokens) tokens: \(rowsMade)")
        #expect(rowsWeighed <= 5 * Self.tokens, "rows weighed per \(Self.tokens) tokens: \(rowsWeighed)")
        // The rows the token changed, not every row of the chat on every token.
        #expect(warmUpOffers <= 5 * Self.tokens, "rows offered to the warm-up per \(Self.tokens) tokens: \(warmUpOffers)")
        #expect(store.turns.last?.lastAnswerMarkdown == MockStressContent.streamedAnswer)
    }
}

/// A table that streams in is one block that grows: each stretch of text laid the whole table out
/// again, and every cell of it was parsed as markdown, measured and had its lines counted again.
/// On a phone a stretch of a 240-row table stalled the main thread 100 to 230 ms (Aziz's iPhone 16
/// Plus, 2026-12-07: `ChatInlineText.make`, `lineCount` and `tableLayout` under `reload`). Counted
/// here through the store and the list: a row that arrives builds its own cells' texts.
@MainActor
@Suite(.serialized) struct StreamingTableWorkTests {
    @Test func aRowOfAStreamingTableBuildsItsOwnCellsNotTheTables() {
        let store = AgentChatStore(source: SmoothChatTests.Silent())
        store.nextFrame = nil
        var table = "Numbers:\n\n| File | Before | After | Note |\n| --- | ---: | ---: | --- |\n"
        for row in 1...120 { table += "| `src/row\(row).rs` | \(row * 3) ms | \(row) ms | **kept**, *table work \(row)* |\n" }
        store.apply(.batch(SmoothChatTests.turn(0) + [
            .userMessage(text: "stream", promptId: "p1", turnId: "t1", attachments: [], at: SmoothChatTests.at),
            .turnStarted(turnId: "t1", at: SmoothChatTests.at),
            .update(.agentMessageChunk(text: table, messageId: "m1")),
        ]))
        let surface = AgentChatSurface()
        let list = ChatTranscriptList(store: store, surface: surface)
        list.collectionView.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
        list.boundsMayHaveChanged()
        list.collectionView.layoutIfNeeded()
        list.reload()
        // The answer's table as the list holds it, laid out as the list lays a row out.
        let environment = ChatNativeEnvironment(width: 350, category: .large, wrapCode: false)
        func layTableOut() -> ChatNativeLayout.Table? {
            let row = list.layout.items.compactMap { list.row($0.id) }.last {
                if case .block(_, let block) = $0.kind, case .table = block.kind { true } else { false }
            }
            guard let row, case .table(let table)? = ChatNativeLayout.make(row.kind, id: row.id, expanded: false, environment: environment)?.content
            else { return nil }
            return table
        }
        #expect(layTableOut()?.cells.count == 121 * 4)
        let before = ChatLayoutCache.textsBuilt.value
        let rows = 40
        for row in 121...(120 + rows) {
            store.apply(.update(.agentMessageChunk(text: "| `src/row\(row).rs` | \(row * 3) ms | \(row) ms | **kept**, *table work \(row)* |\n",
                                                   messageId: "m1")))
            list.reload()
            #expect(layTableOut()?.cells.count == (row + 1) * 4, "the table with \(row) rows")
        }
        let built = ChatLayoutCache.textsBuilt.value - before
        // Four cells a row; every cell of the table again was 500 to 640 a row.
        #expect(built <= 6 * rows, "inline texts built for \(rows) rows of a streaming table: \(built)")
        // The table shown is the table a list built now shows.
        let fresh = StreamingWorkTests.freshRows(store)
        let ids = list.layout.items.map(\.id)
        #expect(ids == fresh.ids)
        #expect(ids.map { list.row($0) } == fresh.rows)
        let tableRow = ids.compactMap { list.row($0) }.last { if case .block(_, let block) = $0.kind, case .table = block.kind { true } else { false } }
        guard let tableRow, case .block(_, let block) = tableRow.kind, case .table(let shown) = block.kind else {
            Issue.record("the answer's table is a row of the list")
            return
        }
        #expect(shown.rows.count == 120 + rows)
        #expect(shown.rows.last == ["`src/row\(120 + rows).rs`", "\((120 + rows) * 3) ms", "\(120 + rows) ms", "**kept**, *table work \(120 + rows)*"])
    }
}

/// A streamed token whose rows keep their ids touches only the changed row's cell. The energy
/// bench's stream-chat case (the reader scrolled up, the streaming answer off screen) spent most
/// of its main thread in `reload`: a snapshot apply per token, which ran UIKit's batch update over
/// every visible cell, and the streaming block's text layout made on the main thread per token,
/// for a row nobody could see. Counted per 1,000 tokens, in a window, with every token laid out.
@MainActor
@Suite struct StreamingOffScreenTests {
    /// The bench's chat in a window, laid out.
    static func shownChat() -> (store: AgentChatStore, list: ChatTranscriptList, surface: AgentChatSurface, window: UIWindow, rest: [String]) {
        let (store, list, rest) = StreamingWorkTests.streamingChat()
        let surface = list.surface
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.addSubview(list.collectionView)
        list.collectionView.frame = host.view.bounds
        list.boundsMayHaveChanged()
        list.collectionView.layoutIfNeeded()
        return (store, list, surface, window, rest)
    }

    /// The answer's last block and whether its cell on screen draws its current state.
    static func lastBlockDrawn(_ list: ChatTranscriptList) -> (id: String, drawn: Bool)? {
        guard let id = list.layout.items.last(where: { $0.id.hasPrefix("m-m40#") })?.id else { return nil }
        let shown = (list.cell(for: id) as? ChatNativeRowCell)?.shown ?? (list.cell(for: id) as? ChatRowCell)?.shown
        return (id, shown != nil && shown?.revision == list.layout.shownState(of: id)?.revision)
    }

    static func scrollToBottom(_ list: ChatTranscriptList) {
        let view = list.collectionView
        view.layoutIfNeeded()
        view.contentOffset.y = max(0, view.contentSize.height - view.bounds.height)
        view.layoutIfNeeded()
    }

    @Test func aTokenOffScreenAppliesNoSnapshotAndLaysOutNothing() throws {
        let (store, list, surface, window, rest) = Self.shownChat()
        defer { window.isHidden = true }
        surface.following = false
        list.collectionView.contentOffset = .zero
        list.collectionView.layoutIfNeeded()
        let applies = list.snapshotApplies, made = list.layoutsMadeNow
        var newRows = 0
        for token in rest {
            let before = list.layout.items.count
            store.apply(.update(.agentMessageChunk(text: token, messageId: "m40")))
            list.reload()
            list.collectionView.layoutIfNeeded()
            if list.layout.items.count != before { newRows += 1 }
        }
        let snapshotApplies = list.snapshotApplies - applies
        let layoutsMadeNow = list.layoutsMadeNow - made
        // A token that starts a block adds a row (an apply); the rest touch no snapshot.
        #expect(snapshotApplies <= newRows + 5, "snapshot applies per \(rest.count) tokens: \(snapshotApplies) (\(newRows) added a row)")
        #expect(layoutsMadeNow <= 5, "main-thread layouts per \(rest.count) tokens off screen: \(layoutsMadeNow)")
        // Nothing lost: scrolled back down, the answer's last block draws what streamed.
        surface.following = true
        Self.scrollToBottom(list)
        let last = try #require(Self.lastBlockDrawn(list))
        #expect(last.drawn, "\(last.id) draws an old state")
    }

    @Test func aTokenOnScreenRedrawsTheStreamingRow() throws {
        let (store, list, surface, window, rest) = Self.shownChat()
        defer { window.isHidden = true }
        surface.following = true
        Self.scrollToBottom(list)
        for (index, token) in rest.prefix(300).enumerated() {
            store.apply(.update(.agentMessageChunk(text: token, messageId: "m40")))
            list.reload()
            Self.scrollToBottom(list)
            let last = try #require(Self.lastBlockDrawn(list))
            #expect(last.drawn, "after \(index + 1) tokens \(last.id) draws an old state")
        }
    }
}
#endif

/// `MarkdownStreamParse.unchangedDisplayed` never claims a block that changed: the rows it lets
/// the transcript keep are the rows a full build makes.
@Suite struct MarkdownStreamUnchangedTests {
    @Test func theUnchangedBlocksAreTheOnesShownBefore() {
        let answer = (0..<6).map { n in
            "## Part \(n)\n\nSome *text* with `code` and a [link](https://x.y) and **bold\n\n```swift\nfunc f\(n)() {\n    return\n}\n```\n\n| A | B |\n| --- | --- |\n| 1 | 2 |\n\n- a\n- b\n  continued\n\n> quote \(n)\n\n---"
        }.joined(separator: "\n\n")
        var parse = MarkdownStreamParse()
        var shown = ""
        var index = answer.startIndex
        var step = 1
        var kept = 0
        while index < answer.endIndex {
            let before = parse.displayed
            let end = answer.index(index, offsetBy: step % 9 + 1, limitedBy: answer.endIndex) ?? answer.endIndex
            shown += answer[index..<end]
            index = end
            step += 1
            parse.update(shown, isStreaming: true)
            #expect(parse.unchangedDisplayed <= min(before.count, parse.displayed.count))
            #expect(Array(parse.displayed.prefix(parse.unchangedDisplayed)) == Array(before.prefix(parse.unchangedDisplayed)),
                    "after \(shown.count) characters")
            kept += parse.unchangedDisplayed
        }
        #expect(kept > 0)
        // The turn ends: the tail's hidden markers show again.
        let before = parse.displayed
        parse.update(answer, isStreaming: false)
        #expect(Array(parse.displayed.prefix(parse.unchangedDisplayed)) == Array(before.prefix(parse.unchangedDisplayed)))
        #expect(parse.displayed == MarkdownDocument(parsing: answer).blocks)
        // A rewritten message keeps nothing.
        parse.update("other text", isStreaming: false)
        #expect(parse.unchangedDisplayed == 0)
    }
}
