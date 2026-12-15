import AppKit
import Foundation
import Testing
@testable import CmuxConversationCore
@testable import CmuxConversationMacUI

/// On the Mac too a message's words come before its pictures, in the order they were written
/// (ConversationMessage.bubbleParts; Lawrence, 2026-12-07: "recorded on mac: should be before the video right"),
/// and the picture that ends the row carries the tail.
@MainActor
@Suite struct MacBubbleOrderTests {
    static func row(_ text: String, images: Int) -> MacMessageRowModel {
        let message = ConversationMessage(
            id: "m1", seq: 1, clientMessageID: nil, senderID: "chief", sentAt: Date(timeIntervalSince1970: 0), text: text,
            attachments: (0..<images).map { ConversationAttachment(id: "p\($0)", kind: .image, width: 16, height: 9, url: nil) }
        )
        return MacMessageRowModel(
            rowID: "m1", message: message, isOutgoing: false, isGroup: false, senderName: "Chief", senderInitials: "C",
            senderColorHex: nil, showsSenderName: false, showsAvatar: false, showsTail: true, isFirstInRun: true,
            footer: .none, replyQuote: nil, isEmojiOnly: false, reactionKinds: [], hasMyReaction: false
        )
    }

    static func layout(_ model: MacMessageRowModel) -> MacMessageLayout {
        let text = NSAttributedString(string: model.message.text, attributes: [.font: NSFont.systemFont(ofSize: 13)])
        return MacMessageLayout.compute(model, width: 600, text: text)
    }

    @Test func theWordsSitAboveTheirPicture() throws {
        let layout = Self.layout(Self.row("Recorded it on the Mac:", images: 1))
        let words = try #require(layout.bubbleFrame)
        let picture = try #require(layout.imageFrames.first)
        #expect(words.maxY <= picture.minY, "the words end before the picture starts: \(words) \(picture)")
    }

    @Test func thePictureThatEndsTheRowIsItsBottom() throws {
        let layout = Self.layout(Self.row("Two shots:", images: 2))
        let last = try #require(layout.imageFrames.last)
        let words = try #require(layout.bubbleFrame)
        #expect(layout.imageFrames.allSatisfy { $0.minY >= words.maxY })
        #expect(layout.height >= last.maxY, "the row holds its last picture")
    }
}
