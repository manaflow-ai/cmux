#if os(iOS)
@testable import CmuxMobileAgentChat
import CmuxMobileMarkdown
import CoreGraphics
import Testing
import UIKit

/// A tap that opens a long row lays nothing out on its frame: what it shows was laid out off the main
/// thread while the row rested on screen. A code card cut to its cap has its whole card ready
/// (`ChatNativeLayouts.prepareAlternate`), and a folded notice its first chunk in UIKit labels
/// (`ChatNativeMarkdownBody.warm`).
@MainActor
@Suite struct ChatExpandAheadTests {
    static let environment = ChatNativeEnvironment(width: 350, category: .large, wrapCode: false)

    static func codeRow(lines: Int) -> ChatRow {
        let code = (1...lines).map { "    let d\($0) = window.delay(\($0)).min(cap) + jitter(\($0)); // budget \($0 * 3) us" }
            .joined(separator: "\n")
        let block = MarkdownBlock(id: 0, kind: .code(language: "rust", code: code, isClosed: true))
        return ChatRow(id: "code", turnID: "t", kind: .block(messageID: "m", block: block), gap: 0)
    }

    @Test func aCappedCodeCardsWholeCardIsReadyBeforeTheTap() async throws {
        let layouts = ChatNativeLayouts()
        layouts.environment = Self.environment
        let row = Self.codeRow(lines: 420)
        let capped = try #require(layouts.makeNow(row, revision: 1, expanded: false))
        guard case .code(let card) = capped.content else { Issue.record("not a code card"); return }
        #expect(card.capped)
        #expect(layouts.madeNow == 1)

        layouts.prepareAlternate(ChatNativeLayouts.Job(id: row.id, revision: 1, kind: row.kind, expanded: true))
        // The kept (capped) layout stays what the row draws until the tap.
        #expect(layouts.has(row.id, revision: 1, expanded: false))
        for _ in 0..<400 where !layouts.hasAlternate(row.id) { try await Task.sleep(for: .milliseconds(5)) }
        #expect(layouts.hasAlternate(row.id))

        // The tap: the whole card comes from the alternate, nothing is laid out on the main thread.
        let whole = try #require(layouts.makeNow(row, revision: 1, expanded: true))
        #expect(layouts.madeNow == 1)
        #expect(layouts.alternatesTaken == 1)
        #expect(whole.height > capped.height + 1_000)
        guard case .code(let open) = whole.content else { Issue.record("not a code card"); return }
        #expect(!open.capped)

        // Show less: the capped card it left is the alternate now.
        _ = try #require(layouts.makeNow(row, revision: 1, expanded: false))
        #expect(layouts.madeNow == 1)
        #expect(layouts.alternatesTaken == 2)
    }

    @Test func anAlternateOfAnOlderRevisionIsNeverDrawn() async throws {
        let layouts = ChatNativeLayouts()
        layouts.environment = Self.environment
        let row = Self.codeRow(lines: 300)
        layouts.makeNow(row, revision: 1, expanded: false)
        layouts.prepareAlternate(ChatNativeLayouts.Job(id: row.id, revision: 1, kind: row.kind, expanded: true))
        for _ in 0..<400 where !layouts.hasAlternate(row.id) { try await Task.sleep(for: .milliseconds(5)) }
        // The row changed (a streaming block grew): its open state is laid out again, not taken.
        layouts.makeNow(row, revision: 2, expanded: true)
        #expect(layouts.madeNow == 2)
        #expect(layouts.alternatesTaken == 0)
    }

    /// The stress profile's notice (`StressAcpmuxProfile`) as the card's Markdown (`AgentIncoming.fencingOutput`):
    /// a command's title, then kilobytes of shell output full of `$VAR`, paths and `&&` in a code block.
    static func notice(bytes: Int) -> String { AgentIncoming.fencingOutput(rawNotice(bytes: bytes)) }

    static func rawNotice(bytes: Int) -> String {
        var out = "[notice from acpmux] Background command finished: Run the lte rows (exit 0) Task bg-1: cd ~/x && F=a/b.rs && mkdir -p v &&... "
            + "Last 20 lines of its output:\n"
        var line = 0
        while out.utf8.count < bytes {
            switch line % 5 {
            case 0: out += "('2', '\(line % 3)', 'v2') n 4 s [9.37, 9.39, 9.38, 9.38] med 9.38 p50 \(150 + line % 30) ok True\n"
            case 1: out += "cmux-ci test: bash -o pipefail -c 'set -uo pipefail; W=$PWD; F=cmux-tui/crates/cmux-wg/src/delay_window.rs; S=$(mktemp -d)'\n"
            case 2: out += "cmp -s $S/v2.rs $S/before.rs && exit 7; cd cmux-next-ios/rust; T=$HOME/.cache/wg-\(line); echo \"$T\" > /dev/null\n"
            case 3: out += "    Finished `release` profile [optimized] target(s) in \(line % 60).\(line % 10)s\n"
            default: out += "test delay_window::tests::jitter_bounds_\(line) ... ok (\(line % 97) ms)\n"
            }
            line += 1
        }
        return out
    }

    @Test func anOpenNoticesFirstChunkDrawsInLabelsAndTheChatsCodeCard() throws {
        let open = ChatLongFold.shown(Self.notice(bytes: 24_000), level: 1)
        #expect(!open.isWhole)
        // Its output is a code block: an agent's message with one stays SwiftUI (its card is capped there).
        #expect(ChatNativeMarkdownBody.draws(open.text, code: true))
        #expect(!ChatNativeMarkdownBody.draws(open.text))
        let drawn = ChatNativeMarkdownBody.makeLayout(open.text, width: 322, category: .large, code: true, wrapCode: false)
        // The command's head as text, then its output as the code card, whole, 12 pt under it.
        try #require(drawn.parts.count == 2)
        guard case .text(let head, let headY) = drawn.parts[0], case .code(let card, let cardY, let cardHeight) = drawn.parts[1] else {
            Issue.record("not text then code: \(drawn.parts)")
            return
        }
        #expect(headY == 0)
        #expect(abs(cardY - (head.height + ChatNativeMarkdownBody.blockSpacing)) < 0.5)
        #expect(!card.capped)
        #expect(card.code.contains("jitter_bounds_"))
        #expect(abs(drawn.height - ceil(cardY + cardHeight)) < 0.5)
        #expect(cardHeight > 1_000)
    }

    @Test func aNoticesFirstChunkIsLaidOutBeforeItOpens() async throws {
        let text = ChatLongFold.shown(Self.notice(bytes: 90_000), level: 1).text
        ChatNativeMarkdownBody.warm(text, width: 322, category: .large, code: true)
        for _ in 0..<400 where !ChatNativeMarkdownBody.isLaidOut(text, width: 322, category: .large, code: true) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(ChatNativeMarkdownBody.isLaidOut(text, width: 322, category: .large, code: true))
        #expect(ChatNativeMarkdownBody.draws(text, code: true))
        // At another width (a rotation) it is laid out when asked, never drawn at the warmed one.
        #expect(!ChatNativeMarkdownBody.isLaidOut(text, width: 500, category: .large, code: true))
        let layout = ChatNativeMarkdownBody.layout(text, width: 322, category: .large, code: true)
        #expect(layout.height > 1_000)
    }

    /// A long card's code labels get their text a few at a time: the ones in view at once, the rest a frame
    /// at a time, so the frame that shows it whole never draws 9,000 pt of code.
    @Test func aWholeCardsCodeIsDrawnInViewFirstThenAFrameAtATime() async throws {
        let layout = try #require(ChatNativeLayout.make(Self.codeRow(lines: 420).kind, id: "code", expanded: true, environment: Self.environment))
        guard case .code(let code) = layout.content else { Issue.record("not a code card"); return }
        #expect(code.pieces.count == 7)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let card = ChatCodeCardView()
        card.frame = CGRect(x: 20, y: 100, width: 350, height: layout.height)
        window.addSubview(card)
        window.isHidden = false
        card.apply(code, showAll: {})
        card.layoutIfNeeded()
        // The first pieces (in view, and a screen below) now; the far ones wait.
        #expect(card.unfilledPieces > 0)
        #expect(card.unfilledPieces < 7)
        #expect((card.codeLabels.first?.attributedText?.length ?? 0) > 0)
        for _ in 0..<200 where card.unfilledPieces > 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(card.unfilledPieces == 0)
        #expect(card.codeLabels.allSatisfy { ($0.attributedText?.length ?? 0) > 0 })
        window.isHidden = true
    }

    /// The view draws the head's labels and the card, and a hold selects in both.
    @Test func anOpenNoticeDrawsItsCardAndSelectsInIt() throws {
        let text = ChatLongFold.shown(Self.notice(bytes: 6_000), level: 1).text
        let view = ChatNativeMarkdownBodyView()
        view.frame = CGRect(x: 0, y: 0, width: 322, height: ChatNativeMarkdownBody.layout(text, width: 322, category: .large, code: true).height)
        view.show(text, category: .large, code: true)
        view.layoutIfNeeded()
        let cards = view.subviews.compactMap { $0 as? ChatCodeCardView }.filter { !$0.isHidden }
        #expect(cards.count == 1)
        #expect(cards.first?.codeLabels.isEmpty == false)
        #expect(view.subviews.contains { $0 is NativeMarkdownView && !$0.isHidden })
    }
}
#endif
