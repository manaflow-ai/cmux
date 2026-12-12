#if os(iOS)
import Foundation
import Testing
import UIKit
@testable import CmuxConversationCore
@testable import CmuxConversationUI

/// A message cell builds the views its rows show, when a row first shows them. Every cell used to
/// build all of them (the reply arrow, the not-delivered badge, a poll card and its button, the
/// quote, the avatar), and a cell is built in the frame its row scrolls in whenever no spare one
/// of its size is queued: three fifths of a cell's construction went to views most rows never
/// show, in frames that were already at their budget (Chief bench, 2026-12-12: nine of its
/// fourteen late frames built a cell).
@MainActor
@Suite(.serialized)
struct ConversationCellPartsTests {
    @Test func aRowOfPlainTextBuildsOnlyWhatItShows() async throws {
        let host = try await Host(messages: [Host.text(1, "one"), Host.text(2, "two", mine: true)])
        defer { host.close() }
        let cells = host.cells()
        #expect(cells.count == 2)
        for cell in cells {
            #expect(cell.quoteIfLoaded == nil)
            #expect(cell.avatarIfLoaded == nil)
            #expect(cell.failedBadgeIfLoaded == nil)
            #expect(cell.replyIndicatorIfLoaded == nil)
            #expect(!cell.hasPollViews)
            #expect(cell.emojiLabelIfLoaded == nil && cell.editedLabelIfLoaded == nil)
            #expect(cell.repliesLabelIfLoaded == nil && cell.translationLabelIfLoaded == nil)
            #expect(cell.timeLabelIfLoaded == nil)
            // The bubble, its text and the tapback badge, back to front, and nothing else.
            #expect(cell.shiftable.subviews.map(ObjectIdentifier.init)
                == [cell.replyPinned, cell.bubble, cell.textLabel, cell.reactionBadge].map(ObjectIdentifier.init))
            // What a text row shows is there and showing.
            #expect(!cell.bubble.isHidden && !cell.textLabel.isHidden)
            #expect(cell.textLabel.attributedText?.string.contains(cell.model?.message.text ?? "?") == true)
        }
    }

    @Test func aReplyShowsItsQuoteAboveTheSendersNameAndUnderTheAvatar() async throws {
        var reply = Host.text(2, "the reply")
        reply.replyToID = "m1"
        let host = try await Host(messages: [Host.text(1, "the first message", mine: true), reply], group: true)
        defer { host.close() }
        let cell = try #require(host.cell("m2"))
        let quote = try #require(cell.quoteIfLoaded)
        #expect(!quote.bubble.isHidden && !quote.label.isHidden)
        #expect(quote.label.text == "the first message")
        #expect(quote.label.frame.width > 0 && quote.bubble.frame.intersects(quote.label.frame))
        // The order `init` used to add them in: name, outline, line, "N Replies", avatar.
        let avatar = try #require(cell.avatarIfLoaded)
        #expect(!avatar.isHidden)
        #expect(cell.replyPinned.subviews.map(ObjectIdentifier.init)
            == [cell.senderLabel, quote.bubble, quote.label, quote.replies, avatar].map(ObjectIdentifier.init))
    }

    @Test func aCellThatShowedAReplyHidesTheQuoteForARowWithoutOne() async throws {
        var reply = Host.text(2, "the reply")
        reply.replyToID = "m1"
        let host = try await Host(messages: [Host.text(1, "the first message", mine: true), reply])
        defer { host.close() }
        let cell = try #require(host.cell("m2"))
        let plain = try #require(host.cell("m1")), model = try #require(plain.model), layout = try #require(plain.cellLayout)
        // The cell is reused for the row without a quote.
        cell.prepareForReuse()
        cell.configure(model: model, layout: layout, text: plain.textLabel.attributedText ?? NSAttributedString())
        let quote = try #require(cell.quoteIfLoaded)
        #expect(quote.bubble.isHidden && quote.label.isHidden && quote.replies.isHidden)
    }

    @Test func aMessageThatWasNotDeliveredShowsItsBadgeBetweenTheStatusAndTheSwipesTime() async throws {
        var failed = Host.text(2, "did not go", mine: true)
        failed.delivery = .failed("Not Delivered")
        let host = try await Host(messages: [Host.text(1, "one"), failed])
        defer { host.close() }
        let cell = try #require(host.cell("m2"))
        let badge = try #require(cell.failedBadgeIfLoaded)
        #expect(!badge.isHidden && badge.frame.width > 0 && badge.image != nil)
        // A swipe to the left makes the row's time, in front of the badge.
        #expect(cell.timeLabelIfLoaded == nil)
        cell.timestampReveal = 0.5
        let time = try #require(cell.timeLabelIfLoaded)
        #expect(time.text?.isEmpty == false && time.bounds.width > 0 && time.alpha > 0)
        #expect(cell.contentView.subviews.map(ObjectIdentifier.init)
            == [cell.shiftable, cell.footerLabel, badge, time].map(ObjectIdentifier.init))
        cell.prepareForReuse()
        #expect(time.alpha == 0)
        // The delivered message's cell has none.
        #expect(host.cell("m1")?.failedBadgeIfLoaded == nil)
    }

    @Test func anEditedEmojiMessageShowsItsLabelsInFrontOfTheTextAndBehindTheBadge() async throws {
        var emoji = Host.text(2, "\u{1F389}")
        emoji.editedAt = Date(timeIntervalSince1970: 1_780_000_500)
        emoji.editCount = 1
        emoji.replyCount = 2
        let host = try await Host(messages: [Host.text(1, "one", mine: true), emoji])
        defer { host.close() }
        let cell = try #require(host.cell("m2"))
        let large = try #require(cell.emojiLabelIfLoaded), replies = try #require(cell.repliesLabelIfLoaded)
        #expect(!large.isHidden && large.text == "\u{1F389}" && large.frame.height > 0)
        #expect(!replies.isHidden && replies.text == "2 Replies")
        var expected: [UIView] = [cell.replyPinned, cell.bubble, cell.textLabel, large]
        if let edited = cell.editedLabelIfLoaded {
            #expect(!edited.isHidden && edited.text == "Edited")
            expected.append(edited)
        }
        expected += [replies, cell.reactionBadge]
        #expect(cell.shiftable.subviews.map(ObjectIdentifier.init) == expected.map(ObjectIdentifier.init))
        // The plain row's cell made none of them; reused for it, this cell hides them.
        let plain = try #require(host.cell("m1")), model = try #require(plain.model), layout = try #require(plain.cellLayout)
        cell.prepareForReuse()
        cell.configure(model: model, layout: layout, text: plain.textLabel.attributedText ?? NSAttributedString())
        #expect(large.isHidden && replies.isHidden && cell.editedLabelIfLoaded?.isHidden != false)
    }

    @Test func theReplyArrowIsMadeBehindTheBubbleAtItsPlaceWhenASwipeAsksForIt() async throws {
        let host = try await Host(messages: [Host.text(1, "one")])
        defer { host.close() }
        let cell = try #require(host.cell("m1"))
        #expect(cell.replyIndicatorIfLoaded == nil)
        let arrow = cell.replyIndicator
        #expect(cell.replyIndicatorIfLoaded === arrow)
        #expect(cell.contentView.subviews.first === arrow, "behind the bubble")
        #expect(arrow.alpha == 0, "clear until the swipe uncovers it")
        let bubble = try #require(cell.cellLayout?.bubbleFrame)
        #expect(abs(arrow.center.y - bubble.midY) < bubble.height, "parked beside the bubble, not at the cell's corner")
        #expect(arrow.center != .zero)
        // Laying the cell out again keeps it there, and reuse clears it.
        let center = arrow.center
        cell.setNeedsLayout()
        cell.layoutIfNeeded()
        #expect(arrow.center == center)
        arrow.alpha = 1
        cell.prepareForReuse()
        #expect(arrow.alpha == 0)
    }

    /// A conversation on an iPhone 17 Pro sized screen, in a window, showing `messages`.
    @MainActor
    final class Host {
        let controller: ConversationViewController
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))

        init(messages: [ConversationMessage], group: Bool = false) async throws {
            let backend = PageBackend(messages: messages)
            let store = ConversationStore(backend: backend)
            controller = ConversationViewController(store: store)
            window.rootViewController = controller
            window.isHidden = false
            controller.view.layoutIfNeeded()
            var people = [
                ConversationParticipant(id: "me", name: "Me", initials: "M", colorHex: "#636366", isMe: true),
                ConversationParticipant(id: "lc", name: "Lawrence Chen", initials: "LC", colorHex: "#636366", isMe: false),
            ]
            if group { people.append(ConversationParticipant(id: "jd", name: "John Doe", initials: "JD", colorHex: "#636366", isMe: false)) }
            store.apply(.connected(
                info: ConversationInfo(id: "c", title: "Lawrence", kind: group ? .group : .direct, participants: people),
                meID: "me", lagged: false
            ))
            let deadline = ContinuousClock.now + .seconds(5)
            while !(store.hasLoadedNewest && cells().count == messages.count), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
                controller.view.layoutIfNeeded()
            }
            try #require(cells().count == messages.count, "the transcript shows the messages")
        }

        func close() {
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

        static func text(_ seq: Int, _ text: String, mine: Bool = false) -> ConversationMessage {
            ConversationMessage(
                id: "m\(seq)", seq: seq, clientMessageID: nil, senderID: mine ? "me" : "lc",
                sentAt: Date(timeIntervalSince1970: 1_780_000_000 + Double(seq) * 60), text: text,
                delivery: mine ? .delivered : nil
            )
        }
    }
}

/// A conversation whose whole history is one page.
private final class PageBackend: ConversationBackend, Sendable {
    let messages: [ConversationMessage]
    init(messages: [ConversationMessage]) { self.messages = messages }

    func events() -> AsyncStream<ConversationBackendEvent> { AsyncStream { _ in } }
    func history(beforeSeq: Int?, limit: Int) async throws -> ConversationHistoryPage {
        .init(messages: beforeSeq == nil ? messages : [], hasMore: false)
    }
    private var unsupported: ConversationBackendError { .init(code: -1, message: "No writes in cell parts tests") }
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
