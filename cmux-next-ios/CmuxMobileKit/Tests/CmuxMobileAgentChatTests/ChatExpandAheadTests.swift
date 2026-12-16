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

    /// The stress profile's notice (`StressAcpmuxProfile`): a command's title, then kilobytes of shell output
    /// full of `$VAR`, paths and `&&`.
    static func notice(bytes: Int) -> String {
        var out = "[notice from acpmux] Background command finished: Run the lte rows (exit 0) Task bg-1: cd ~/x && F=a/b.rs && mkdir -p v &&... "
            + "Last 20 lines of its output:\n"
        var line = 0
        while out.utf8.count < bytes {
            switch line % 4 {
            case 0: out += "('2', '\(line % 3)', 'v2') n 4 s [9.37, 9.39, 9.38, 9.38] med 9.38 p50 \(150 + line % 30) ok True\n"
            case 1: out += "cmux-ci test: bash -o pipefail -c 'set -uo pipefail; W=$PWD; F=cmux-tui/crates/cmux-wg/src/delay_window.rs; S=$(mktemp -d)'\n"
            case 2: out += "cmp -s $S/v2.rs $S/before.rs && exit 7; cd cmux-next-ios/rust; T=$HOME/.cache/wg-\(line); echo \"$T\" > /dev/null\n"
            default: out += "test delay_window::tests::jitter_bounds_\(line) ... ok (\(line % 97) ms)\n"
            }
            line += 1
        }
        return out
    }

    @Test func anOpenNoticesFirstChunkDrawsInLabels() {
        let open = ChatLongFold.shown(Self.notice(bytes: 24_000), level: 1)
        #expect(!open.isWhole)
        #expect(ChatNativeMarkdownBody.draws(open.text))
    }

    @Test func aNoticesFirstChunkIsLaidOutBeforeItOpens() async throws {
        let text = ChatLongFold.shown(Self.notice(bytes: 90_000), level: 1).text
        ChatNativeMarkdownBody.warm(text, width: 322, category: .large)
        for _ in 0..<400 where !ChatNativeMarkdownBody.isLaidOut(text, width: 322, category: .large) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(ChatNativeMarkdownBody.isLaidOut(text, width: 322, category: .large))
        // At another width (a rotation) it is laid out when asked, never drawn at the warmed one.
        #expect(!ChatNativeMarkdownBody.isLaidOut(text, width: 500, category: .large))
        let layout = ChatNativeMarkdownBody.layout(text, width: 322, category: .large)
        #expect(layout.height > 1_000)
    }
}
#endif
