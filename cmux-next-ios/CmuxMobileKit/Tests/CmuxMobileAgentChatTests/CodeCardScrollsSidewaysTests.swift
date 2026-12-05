import CmuxMobileMarkdown
import Foundation
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// A code card scrolls its code sideways only. A capped card ("Show all N lines") holds code taller
/// than its window; when its scroll area was as tall as the code, a vertical drag that started on the
/// card scrolled the code (or rubber-banded at its top) and the transcript did not move: the chat
/// engines bench's loadOlder flings stopped on an 80-line card for good (2026-12-04).
@MainActor
@Suite struct CodeCardScrollsSidewaysTests {
    static let environment = ChatNativeEnvironment(width: 350, category: .large, wrapCode: false)

    static func card(lines: Int) throws -> (card: ChatCodeCardView, scroll: UIScrollView, capped: Bool) {
        let code = (0..<lines).map { "    let value\($0) = compute(\($0), seed: 7) // keeps the frame header at 9 bytes, retried on a drop" }
            .joined(separator: "\n")
        let kind = MarkdownBlock.Kind.code(language: "swift", code: code, isClosed: true)
        let layout = try #require(ChatNativeLayout.make(.block(messageID: "m", block: MarkdownBlock(id: 0, kind: kind)), id: "m#0",
                                                        expanded: false, environment: environment))
        var capped = false
        if case .code(let code) = layout.content { capped = code.capped } else { Issue.record("a code block lays out as a code card") }
        let cell = ChatNativeRowCell(frame: CGRect(x: 0, y: 0, width: 390, height: layout.height))
        cell.apply(layout, actions: ChatNativeActions())
        cell.layoutIfNeeded()
        let card = try #require(Self.first(ChatCodeCardView.self, in: cell))
        card.layoutIfNeeded()
        let scroll = try #require(card.subviews.compactMap { $0 as? UIScrollView }.first)
        return (card, scroll, capped)
    }

    static func first<T: UIView>(_ type: T.Type, in view: UIView) -> T? {
        if let match = view as? T { return match }
        for subview in view.subviews {
            if let match = first(type, in: subview) { return match }
        }
        return nil
    }

    @Test func aCappedCardsCodeDoesNotScrollVertically() throws {
        let (_, scroll, capped) = try Self.card(lines: 80)
        #expect(capped, "80 lines are capped with Show all")
        #expect(scroll.contentSize.height <= scroll.bounds.height + 0.5,
                "content \(scroll.contentSize.height) pt in a \(scroll.bounds.height) pt window: a vertical drag would scroll the code")
        #expect(scroll.contentSize.width > scroll.bounds.width, "long lines still scroll sideways")
    }

    @Test func aShortCardsCodeDoesNotScrollVertically() throws {
        let (_, scroll, capped) = try Self.card(lines: 6)
        #expect(!capped)
        #expect(scroll.contentSize.height <= scroll.bounds.height + 0.5)
        #expect(scroll.contentSize.width > scroll.bounds.width, "long lines still scroll sideways")
    }
}
