#if os(iOS)
import Foundation
import Testing
import UIKit
@testable import CmuxConversationCore
@testable import CmuxConversationUI

/// Aziz, 2026-12-21, on Chief: "the end of the curve moving up shouldnt be precisely attached to
/// the bubble". Under a quote of theirs the reply line started 1.33 pt below the quote, so its
/// round cap drew over the quote's outline. Messages leaves a gap there: it labels every quote it
/// draws above a reply ("1 Reply" from the first) and the line starts beside that label, its ink
/// 7.0 pt under the quote (simulator Messages, iOS 26.5 and 27.2, 2026-12-21: `CKReplyLineView`
/// from y 417.667 under a quote whose balloon ends at 410.667, beside
/// `CKTranscriptReplyCountCell`). Chief's backend counts no replies, so its quotes drew no label
/// and took the touching start.
@MainActor
@Suite(.serialized)
struct ReplyQuoteRepliesLabelTests {
    /// The ink under the quote, as Messages draws it.
    static let inkGap: CGFloat = 7.0

    @Test(arguments: [ConversationTextSize.large, .extraSmall, .accessibilityLarge], [UIUserInterfaceStyle.light, .dark])
    func myReplyToTheirQuoteStartsItsLineSevenPointsUnderTheQuote(size: ConversationTextSize, style: UIUserInterfaceStyle) async throws {
        var reply = Self.text(3, "yeah exactly", mine: true)
        reply.replyToID = "m1"
        let host = try await Host(messages: [
            Self.text(1, "Dropped it. Browser Dark Mode now only fixes pages so they follow cmux's System and Dark settings."),
            Self.text(2, "lets just make cmux's appearance reach it", mine: true),
            reply,
        ], size: size, style: style)
        defer { host.close() }
        let cell = try #require(host.cell("m3"))
        #expect(!cell.quoteBubble.isHidden, "the reply shows its quote")
        // The label Messages draws under the quote, counting this reply.
        #expect(!cell.quoteRepliesLabel.isHidden, "\(size) \(style): the quote is labelled")
        #expect(cell.quoteRepliesLabel.text == "1 Reply")
        // The line drops from under the quote, beside the label: its round cap's top is 7 pt under the quote.
        let start = try #require(Self.firstPoint(of: cell.threadLine.path))
        let inkTop = start.y - cell.threadLine.lineWidth / 2
        let gap = inkTop - cell.quoteBubble.frame.maxY
        #expect(abs(gap - Self.inkGap) < 0.01, "\(size) \(style): the line's ink starts \(gap) pt under the quote; Messages leaves 7.0")
        #expect(cell.threadLine.lineCap == .round && cell.threadLine.lineWidth == 4)
        let label = cell.quoteRepliesLabel.frame
        #expect(label.minX > start.x + cell.threadLine.lineWidth / 2, "the label sits right of the line")
        #expect(label.minY >= cell.quoteBubble.frame.maxY, "under the quote")
        // ChatKit's replyLineColor: black 8 % light, white 16 % dark.
        let expected = style == .dark ? UIColor(white: 1, alpha: 0.16) : UIColor(white: 0, alpha: 0.08)
        let stroke = UIColor(cgColor: try #require(cell.threadLine.strokeColor))
        var w1: CGFloat = 0, a1: CGFloat = 0, w2: CGFloat = 0, a2: CGFloat = 0
        _ = stroke.getWhite(&w1, alpha: &a1)
        _ = expected.getWhite(&w2, alpha: &a2)
        #expect(abs(w1 - w2) < 0.01 && abs(a1 - a2) < 0.01, "\(style): the line's colour")
        // And the line still turns into the reply's arm (Messages: 2 pt under its middle).
        let end = try #require(Self.lastPoint(of: cell.threadLine.path))
        let bubble = try #require(cell.cellLayout?.bubbleFrame)
        #expect(abs(end.y - (bubble.midY + 2)) < 0.5)
    }

    /// The label counts the thread's replies the transcript holds, and VoiceOver reads the same words.
    @Test func aQuoteCountsEveryReplyOfItsThread() async throws {
        var first = Self.text(3, "first answer", mine: true)
        first.replyToID = "m1"
        var second = Self.text(5, "second answer", mine: true)
        second.replyToID = "m1"
        let host = try await Host(messages: [
            Self.text(1, "Dropped it. Browser Dark Mode now only fixes pages."),
            Self.text(2, "something else", mine: true),
            first,
            Self.text(4, "and another thing"),
            second,
        ])
        defer { host.close() }
        let cell = try #require(host.cell("m5"))
        #expect(!cell.quoteRepliesLabel.isHidden)
        #expect(cell.quoteRepliesLabel.text == "2 Replies")
        #expect(MessageCell.repliesText(1) == "1 Reply" && MessageCell.repliesText(2) == "2 Replies")
        let quoteElement = try #require((cell.contentView.accessibilityElements ?? cell.accessibilityElements)?.compactMap { $0 as? UIAccessibilityElement }
            .first { $0.accessibilityLabel?.hasPrefix("Dropped it.") == true })
        #expect(quoteElement.accessibilityLabel?.hasSuffix(", 2 Replies") == true, "VoiceOver reads the label's words")
    }

    static func text(_ seq: Int, _ text: String, mine: Bool = false) -> ConversationMessage {
        ConversationMessage(
            id: "m\(seq)", seq: seq, clientMessageID: nil, senderID: mine ? "me" : "chief",
            sentAt: Date(timeIntervalSince1970: 1_780_000_000 + Double(seq) * 60), text: text,
            delivery: mine ? .delivered : nil
        )
    }

    static func firstPoint(of path: CGPath?) -> CGPoint? {
        var point: CGPoint?
        path?.applyWithBlock { element in
            if point == nil, element.pointee.type == .moveToPoint { point = element.pointee.points[0] }
        }
        return point
    }

    static func lastPoint(of path: CGPath?) -> CGPoint? {
        var point: CGPoint?
        path?.applyWithBlock { element in
            switch element.pointee.type {
            case .moveToPoint, .addLineToPoint: point = element.pointee.points[0]
            case .addQuadCurveToPoint: point = element.pointee.points[1]
            case .addCurveToPoint: point = element.pointee.points[2]
            default: break
            }
        }
        return point
    }

    /// A Chief-like conversation (no reply counts from the backend) on screen in a window.
    @MainActor
    final class Host {
        let controller: ConversationViewController
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))

        init(messages: [ConversationMessage], size: ConversationTextSize? = nil, style: UIUserInterfaceStyle = .light) async throws {
            let store = ConversationStore(backend: RepliesPageBackend(messages: messages))
            controller = ConversationViewController(store: store)
            window.overrideUserInterfaceStyle = style
            window.rootViewController = controller
            window.isHidden = false
            controller.textSize = size
            controller.view.layoutIfNeeded()
            store.apply(.connected(
                info: ConversationInfo(id: "c", title: "Chief", kind: .direct, participants: [
                    ConversationParticipant(id: "me", name: "Me", initials: "M", colorHex: "#636366", isMe: true),
                    ConversationParticipant(id: "chief", name: "Chief", initials: "C", colorHex: "#636366", isMe: false),
                ]),
                meID: "me", lagged: false
            ))
            // A whole-target run starts every suite at once on a busy simulator; give the first page time.
            let deadline = ContinuousClock.now + .seconds(30)
            while !(store.hasLoadedNewest && cells().count == messages.count), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
                controller.view.layoutIfNeeded()
            }
            guard cells().count == messages.count else {
                close()
                try #require(cells().count == messages.count, "the transcript shows the messages")
                return
            }
            // The theme's owners are the whole process's and the wait above awaits: another suite's
            // conversation may have come to the front meanwhile. This one is the front one from here.
            ConversationThemeOwners.appeared(controller)
            controller.view.layoutIfNeeded()
        }

        /// Gives the theme back: the size this test asked for is global while this conversation is in
        /// front, and other suites read the theme's size (ChiefConversationHooksTests expects none).
        func close() {
            controller.textSize = nil
            ConversationThemeOwners.disappeared(controller)
            controller.store.stop()
            window.isHidden = true
        }

        func cells() -> [MessageCell] {
            controller.collectionView.layoutIfNeeded()
            return controller.collectionView.visibleCells.compactMap { $0 as? MessageCell }
        }

        func cell(_ messageID: String) -> MessageCell? {
            cells().first { $0.model?.message.id == messageID }
        }
    }
}

/// One page of history and nothing else, as Chief's backend: no message carries a reply count.
private final class RepliesPageBackend: ConversationBackend, Sendable {
    let messages: [ConversationMessage]
    init(messages: [ConversationMessage]) { self.messages = messages }

    func events() -> AsyncStream<ConversationBackendEvent> { AsyncStream { _ in } }
    func history(beforeSeq: Int?, limit: Int) async throws -> ConversationHistoryPage {
        .init(messages: beforeSeq == nil ? messages : [], hasMore: false)
    }
    private var unsupported: ConversationBackendError { .init(code: -1, message: "No writes in reply label tests") }
    func send(_ draft: ConversationOutgoingDraft) async throws -> ConversationMessage { throw unsupported }
    func react(messageID: String, reaction: ConversationReaction?) async throws -> ConversationMessage { throw unsupported }
    func edit(messageID: String, text: String) async throws -> ConversationMessage { throw unsupported }
    func unsend(messageID: String) async throws -> ConversationMessage { throw unsupported }
    func setTyping(_ isTyping: Bool) async {}
    func markRead(upToSeq: Int) async {}
    func uploadImage(_ data: Data, mimeType: String) async throws -> ConversationAttachment { throw unsupported }
    func close() {}
}
#endif
