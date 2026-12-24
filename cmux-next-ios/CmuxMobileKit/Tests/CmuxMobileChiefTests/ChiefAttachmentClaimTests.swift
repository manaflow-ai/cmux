import CmuxConversationCore
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileChief

/// The Mac keeps one record of a file's bytes in a conversation (the first upload's type and
/// size) and refuses a message whose attachment part names them otherwise
/// (`conversation_rejected: attachment_mismatch`). The phone's part is built in one place
/// (the upload) for a first send and for one sent again from the outbox, and names the record
/// the Mac answered `begin` with.
///
/// Before (real pair, 2026-12-12, 3 of 3): a picture sent as a PNG, then sent again from the
/// outbox after a relaunch (which named every picture a JPEG), ended Not Delivered; and the
/// other way round. The field that differed was `mime_type`.
@Suite struct ChiefAttachmentClaimTests {
    @Test(arguments: [["image/png", "image/jpeg"], ["image/jpeg", "image/png"], ["image/heic", "image/heic"]])
    func bytesTheChiefHoldsAreNamedAsItsRecord(types: [String]) async throws {
        let daemon = FakeDaemon(checksParts: true)
        let link = MockMacLink { _, request in daemon.respond(request) }
        let backend = try await ChiefDaemonBackend.open(link: link)

        let first = try await backend.uploadImage(tinyPNG, mimeType: types[0])
        _ = try await backend.send(ConversationOutgoingDraft(clientMessageID: "claim-1", text: "first", replyToID: nil, attachmentIDs: [first.id]))
        #expect(daemon.sentParts.last?.first?["mime_type"] as? String == types[0])

        // The same bytes under another type: the Mac answers `begin` with its record, no upload.
        let second = try await backend.uploadImage(tinyPNG, mimeType: types[1])
        let sent = try await backend.send(ConversationOutgoingDraft(clientMessageID: "claim-2", text: "again", replyToID: nil, attachmentIDs: [second.id]))
        let part = try #require(daemon.sentParts.last?.first)
        #expect(part["mime_type"] as? String == types[0], "the record's type, not this send's")
        #expect(part["byte_count"] as? Int == tinyPNG.count)
        #expect(sent.attachments.count == 1 && sent.text == "again")
        #expect(daemon.sentParts.count == 2, "both were taken")
    }
}
