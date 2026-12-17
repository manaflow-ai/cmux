import Foundation
import Testing
@testable import CmuxMobileAgentChat

/// Every acpmux notice that takes more than one line folds to its one line (`NoticeFoldLine`), however short
/// (Aziz, 2026-12-16: a 600-byte "Background command finished …" notice drew as a card half the screen tall).
/// An agent's own message never folds, however long (`AgentIncoming.notice`, Aziz, 2026-12-15).
@Suite struct NoticeOneLineFoldTests {
    /// The notice from the screenshot: about 600 bytes over five lines, far under the long-body fold.
    static let screenshotNotice = """
    [notice from acpmux] Background command finished: Commit #82647's merge and push it once (exit 0)
    Task bg-5c1f0e2a9d34: cd /Users/me/Development/cmuxterm-hq/wt/notice-fold && git status --short && git log --oneline -3 && git push origin HEAD
    Last 2 lines of its output:
    To github.com:manaflow-ai/cmux.git
       ff803da72cf..08ca583d815  ios-chat-notice-one-line -> ios-chat-notice-one-line
    (bg_output reads all of it.)
    This task end is for your fork subagent; it has already been told, so you need not act on it unless you are waiting on it.
    """

    static func incoming(_ text: String, notice: Bool) -> AgentIncoming {
        var incoming = AgentIncoming(messages: [.init(sender: "acpmux", text: text)], raw: text)
        incoming.notice = notice
        return incoming
    }

    @Test func aMultiLineNoticeUnderTheLongFoldFolds() {
        let text = Self.screenshotNotice
        #expect(text.utf8.count > 400 && text.utf8.count < ChatLongFold.foldBytes)
        #expect(!ChatLongFold.folds(text), "the generic long-body fold stays as it was")
        #expect(ChatLongFold.foldsNotice(text))
        #expect(ChatLongFold.foldsLine(Self.incoming(text, notice: true)))
        // Two short lines are more than one line.
        #expect(ChatLongFold.foldsNotice("Background command finished: make (exit 0)\n(bg_output reads all of it.)"))
    }

    @Test func aShortOneLineNoticeDoesNotFold() {
        #expect(!ChatLongFold.foldsNotice("Task bg-1 finished."))
        #expect(!ChatLongFold.foldsNotice("  Task bg-1 finished.\n"), "a trailing line break is not a second line")
        #expect(!ChatLongFold.foldsLine(Self.incoming("Task bg-1 finished.", notice: true)))
        // Longer than one line on an iPhone SE: it would wrap, so it folds.
        #expect(ChatLongFold.foldsNotice(String(repeating: "a", count: ChatLongFold.noticeLineCharacters + 1)))
        #expect(!ChatLongFold.foldsNotice(String(repeating: "a", count: ChatLongFold.noticeLineCharacters)))
    }

    @Test func anAgentsLongMessageNeverFolds() {
        for text in [Self.screenshotNotice, String(repeating: "word ", count: 20_000)] {
            #expect(!ChatLongFold.foldsLine(Self.incoming(text, notice: false)))
        }
        // Several messages in one turn draw as their stack, never one notice's line.
        var stack = Self.incoming(Self.screenshotNotice, notice: true)
        stack.messages.append(.init(sender: "acpmux", text: Self.screenshotNotice))
        #expect(!ChatLongFold.foldsLine(stack))
    }
}

#if DEBUG && os(iOS)
import SwiftUI
import UIKit

/// The card and the bench decide "this notice row is folded" with the same predicate: a row the bench
/// counts as foldable is the one the card draws as its line, so no row is measured at one height and
/// drawn at another.
@MainActor @Suite struct NoticeFoldAgreementTests {
    static let texts = [
        NoticeOneLineFoldTests.screenshotNotice,
        "Task bg-1 finished.",
        "Background command finished: make (exit 0)\n(bg_output reads all of it.)",
        String(repeating: "word ", count: 600),
    ]

    /// The card's height in a transcript (disclosures around it), folded.
    static func height(_ incoming: AgentIncoming, rowID: String, disclosures: ChatDisclosures) -> CGFloat {
        let view = AgentIncomingCard(incoming: incoming, at: Date(timeIntervalSince1970: 0), foldRowID: rowID)
            .environment(\.chatDisclosures, disclosures)
        let host = UIHostingController(rootView: view)
        let size = host.sizeThatFits(in: CGSize(width: 375, height: CGFloat.greatestFiniteMagnitude))
        host.view.frame = CGRect(origin: .zero, size: CGSize(width: 375, height: size.height))
        host.view.layoutIfNeeded()
        return size.height
    }

    @Test func theBenchAndTheCardAgree() {
        for text in Self.texts {
            for notice in [true, false] {
                let incoming = NoticeOneLineFoldTests.incoming(text, notice: notice)
                let folds = ChatLongFold.foldsLine(incoming)
                let row = ChatRow(id: "r", turnID: "t", kind: .incoming(incoming, attachments: [], at: Date()), gap: 0)
                let steer = ChatRow(id: "s", turnID: "t", kind: .steer(SteeredMessage(promptID: "p", text: text, at: Date(), incoming: incoming)), gap: 0)
                #expect(ChatScrollBench.isLongBody(row) == folds, "\(notice) \(text.prefix(40))")
                #expect(ChatScrollBench.isLongBody(steer) == folds, "\(notice) \(text.prefix(40))")
                // Folded, the card is its one line (44 pt with its hit target); otherwise a card.
                let height = Self.height(incoming, rowID: "r", disclosures: ChatDisclosures())
                if folds {
                    #expect(height <= 44, "folded notice drew \(height) pt: \(text.prefix(40))")
                } else {
                    #expect(height > 44, "unfolded card drew \(height) pt: \(text.prefix(40))")
                }
            }
        }
    }

    /// Opened, a short notice draws as the whole card with Show less, so the person can fold it back.
    @Test func anOpenedShortNoticeShowsTheCard() {
        let incoming = NoticeOneLineFoldTests.incoming(NoticeOneLineFoldTests.screenshotNotice, notice: true)
        let disclosures = ChatDisclosures()
        let folded = Self.height(incoming, rowID: "r", disclosures: disclosures)
        disclosures.set(ChatLongFold.key(rowID: "r"), true)
        let open = Self.height(incoming, rowID: "r", disclosures: disclosures)
        #expect(open > folded + 100, "open \(open) pt, folded \(folded) pt")
    }
}
#endif
