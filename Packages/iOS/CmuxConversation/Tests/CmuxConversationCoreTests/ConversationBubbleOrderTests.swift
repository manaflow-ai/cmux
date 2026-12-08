import Foundation
import Testing
@testable import CmuxConversationCore

/// A message's text comes before its attachments, in the order it was written: Chief writes "Recorded it on the
/// Mac:" and then the recording, so the words lead to the video (Lawrence, 2026-12-07, on the phone's shot:
/// "recorded on mac: should be before the video right"). The bubble stacks its parts in this order and VoiceOver
/// reads them in it.
@Suite struct ConversationBubbleOrderTests {
    private func message(_ text: String, _ attachments: [ConversationAttachment]) -> ConversationMessage {
        var message = ConversationMessage(id: "m", seq: 1, clientMessageID: nil, senderID: "chief", sentAt: Date(timeIntervalSince1970: 0), text: text)
        message.attachments = attachments
        return message
    }

    private let video = ConversationAttachment(
        id: "v", kind: .video, width: 1280, height: 720, url: nil,
        video: ConversationVideoInfo(durationMs: 3_000, width: 1280, height: 720)
    )
    private let photo = ConversationAttachment(id: "p", kind: .image, width: 4, height: 3, url: nil)
    private let document = ConversationAttachment(
        id: "f", kind: .file, width: 0, height: 0, url: nil,
        file: ConversationFileInfo(name: "notes.txt", uti: "public.plain-text", byteCount: 2048)
    )

    @Test func aTextAndVideoMessagePutsTheTextFirst() {
        let reply = message("Recorded it on the Mac:", [video])
        #expect(reply.bubbleParts == [.text, .media])
        let label = ConversationAccessibilityText.messageLabel(reply, isOutgoing: false, senderName: "Chief", reactorName: { _ in nil }, time: "9:41")
        #expect(label == "Chief, Recorded it on the Mac:, Video, 0:03, 9:41")
    }

    @Test func theTextLeadsThenPicturesThenDocuments() {
        #expect(message("Both", [document, photo]).bubbleParts == [.text, .media, .files])
        #expect(message("", [photo, document]).bubbleParts == [.media, .files])
        #expect(message("Only words", []).bubbleParts == [.text])
        #expect(message("\n", []).bubbleParts == [.text], "a reply of only a blank line keeps its bubble")
    }
}
