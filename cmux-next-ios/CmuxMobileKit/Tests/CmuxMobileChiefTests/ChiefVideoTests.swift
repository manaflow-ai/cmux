import CmuxConversationCore
import CmuxMobileTransport
import CryptoKit
import Foundation
import Testing
@testable import CmuxMobileChief

/// Videos in Chief (Aziz, 2026-12-06: "i want to also be able to select videos in the photos
/// selection of Chief"): a video goes to the Mac's owner as the Mac's Home sends one, its bytes, its
/// length and size, and its poster as the owner's derived image; a received one draws from its
/// poster and reads its bytes only when it is played.
@Suite struct ChiefVideoTests {
    /// Larger than one 4 MiB chunk would be slow here; two chunks of a small size are not needed:
    /// the chunking is the photo path's, tested beside it.
    private static let movie = Data((0..<10_000).map { UInt8($0 % 251) })
    private static let poster = Data([0xFF, 0xD8, 0xFF, 0xE0] + Array(repeating: 0x42, count: 60))
    private static let info = ConversationFileInfo(name: "CMUX-SCENES.mov", mimeType: "video/quicktime", byteCount: Int64(movie.count))
    private static let video = ConversationVideoInfo(durationMs: 6_000, width: 1080, height: 1920, poster: poster)

    private static func hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    @Test func wireReadsAVideoPartAsAVideoDrawnFromItsPoster() throws {
        let wire = ChiefWire(identity: .standard)
        let part: [String: Any] = [
            "type": "attachment", "hash": "abc", "name": "clip.mov", "mime_type": "video/quicktime", "byte_count": 2048,
            "width": 1920, "height": 1080, "duration_ms": 8_000,
            "poster": ["hash": "def", "mime_type": "image/jpeg", "byte_count": 4],
        ]
        #expect(ChiefWire.posterHash(part) == "def")
        let attachment = try #require(wire.attachment(part, bytes: nil, poster: Data([1, 2, 3, 4])))
        #expect(attachment.kind == .video)
        #expect(attachment.id == "att:abc")
        #expect(attachment.video == ConversationVideoInfo(durationMs: 8_000, width: 1920, height: 1080, poster: Data([1, 2, 3, 4])))
        #expect(attachment.file?.name == "clip.mov")
        #expect(attachment.file?.byteCount == 2048)
        #expect(attachment.localData == nil)

        // A message finds the poster's bytes by the poster's own hash.
        let message = try #require(wire.message([
            "id": "msg_v", "conversation": "conv_1", "seq": 4, "client_msg_id": "v", "author": "agent_mux",
            "parts": [part], "created_at": "2026-12-06T20:00:00.000Z", "reactions": [],
        ], peerReadSeq: 0, bytes: ["def": Data([1, 2, 3, 4])]))
        #expect(message.videoAttachments.first?.video?.poster == Data([1, 2, 3, 4]))
        #expect(message.videoAttachments.first?.video?.clock == "0:08")

        // A video part without a poster or a length still reads as a video.
        let bare = try #require(wire.attachment(["type": "attachment", "hash": "x", "mime_type": "video/mp4"], bytes: nil))
        #expect(bare.kind == .video)
        #expect(bare.video?.poster == nil)
        #expect(bare.video?.durationMs == 0)
        // Photos and documents are as before.
        #expect(wire.attachment(["type": "attachment", "hash": "p", "mime_type": "image/png"], bytes: nil)?.kind == .image)
        #expect(wire.attachment(["type": "attachment", "hash": "f", "mime_type": "application/pdf"], bytes: nil)?.kind == .file)
    }

    /// The begin declares the length and the poster, the owner's `needs` asks for both pieces, and
    /// the sent part names the poster the owner kept.
    @Test func daemonUploadsTheVideoAndItsPosterAndSendsTheirPart() async throws {
        let daemon = FakeDaemon()
        let link = MockMacLink { _, request in daemon.respond(request) }
        let backend = try await ChiefDaemonBackend.open(link: link)
        var events = backend.events().makeAsyncIterator()
        _ = await events.next()

        let uploaded = try await backend.uploadVideoAttachment(Self.movie, info: Self.info, video: Self.video)
        let hash = Self.hex(Self.movie)
        let posterHash = Self.hex(Self.poster)
        #expect(uploaded.id == "att:\(hash)")
        #expect(uploaded.kind == .video)
        #expect(uploaded.video?.poster == Self.poster)

        let begin = try #require(daemon.begins.last)
        #expect(begin["mime_type"] as? String == "video/quicktime")
        #expect(begin["name"] as? String == "CMUX-SCENES.mov")
        #expect(begin["duration_ms"] as? Int == 6_000)
        #expect(begin["width"] as? Int == 1080)
        #expect(begin["height"] as? Int == 1920)
        let declared = try #require(begin["poster"] as? [String: Any])
        #expect(declared["sha256"] as? String == posterHash)
        #expect(declared["byte_count"] as? Int == Self.poster.count)
        #expect(declared["mime_type"] as? String == "image/jpeg")
        #expect(Set(daemon.chunks.map(\.piece)) == ["original", "poster"])
        #expect(daemon.stored[hash] == Self.movie)
        #expect(daemon.storedPosters[hash] == Self.poster)

        _ = try await backend.send(ConversationOutgoingDraft(clientMessageID: "v-1", text: "what happens in this?", replyToID: nil,
                                                             attachmentIDs: [uploaded.id]))
        let parts = try #require(daemon.sentParts.last)
        let part = try #require(parts.first { $0["type"] as? String == "attachment" })
        #expect(part["hash"] as? String == hash)
        #expect(part["mime_type"] as? String == "video/quicktime")
        #expect(part["byte_count"] as? Int == Self.movie.count)
        #expect(part["duration_ms"] as? Int == 6_000)
        let named = try #require(part["poster"] as? [String: Any])
        #expect(named["hash"] as? String == posterHash)
        #expect(named["byte_count"] as? Int == Self.poster.count)
        backend.close()
    }

    /// The first record of a hash wins: a video the owner already holds uploads nothing and its
    /// part names the poster the owner kept, not the one made again here.
    @Test func aVideoTheOwnerHoldsNamesTheKeptPoster() async throws {
        let daemon = FakeDaemon()
        let link = MockMacLink { _, request in daemon.respond(request) }
        let backend = try await ChiefDaemonBackend.open(link: link)
        var events = backend.events().makeAsyncIterator()
        _ = await events.next()

        _ = try await backend.uploadVideoAttachment(Self.movie, info: Self.info, video: Self.video)
        let chunksBefore = daemon.chunks.count
        var other = Self.video
        other.poster = Data([0xFF, 0xD8, 0x00, 0x01])
        let again = try await backend.uploadVideoAttachment(Self.movie, info: Self.info, video: other)
        #expect(daemon.chunks.count == chunksBefore)
        #expect(again.video?.poster == Self.poster)

        _ = try await backend.send(ConversationOutgoingDraft(clientMessageID: "v-2", text: "", replyToID: nil, attachmentIDs: [again.id]))
        let part = try #require(daemon.sentParts.last?.first { $0["type"] as? String == "attachment" })
        #expect((part["poster"] as? [String: Any])?["hash"] as? String == Self.hex(Self.poster))
        backend.close()
    }

    /// A video from Chief reads its poster with the page, and its bytes only when it is played.
    @Test func aReceivedVideoReadsItsPosterNowAndItsBytesOnPlay() async throws {
        let daemon = FakeDaemon()
        let recording = Data((0..<5_000).map { UInt8($0 % 13) })
        let hash = daemon.seedChiefVideo(recording, poster: Self.poster)
        let link = MockMacLink { _, request in daemon.respond(request) }
        let backend = try await ChiefDaemonBackend.open(link: link)
        var events = backend.events().makeAsyncIterator()
        _ = await events.next()

        let page = try await backend.history(beforeSeq: nil, limit: 50)
        let shown = try #require(page.messages.flatMap(\.videoAttachments).first)
        #expect(shown.id == "att:\(hash)")
        // The bubble shows at once; its poster is read behind it and the message is drawn again.
        var drawn: ConversationAttachment?
        while drawn == nil, let event = await events.next() {
            if case .message(let message, _) = event, let video = message.videoAttachments.first, video.video?.poster != nil {
                drawn = video
            }
        }
        let received = try #require(drawn)
        #expect(received.video?.poster == Self.poster)
        #expect(received.video?.clock == "0:12")
        #expect(received.localData == nil)
        #expect(daemon.reads.contains { $0.hash == hash && $0.variant == "poster" })
        #expect(!daemon.reads.contains { $0.hash == hash && $0.variant == "original" })

        let played = try await backend.videoData(for: received)
        #expect(played == recording)
        #expect(daemon.reads.contains { $0.hash == hash && $0.variant == "original" })
        // An id the owner never stored fails at once (the store retries every other failure).
        await #expect(throws: ConversationVideoUnavailable.self) {
            _ = try await backend.videoData(for: ConversationAttachment(id: "local:1", kind: .video, width: 0, height: 0, url: nil))
        }
        backend.close()
    }

    /// The demo Chief answers with what arrived, so a simulator run shows the video came whole.
    @Test func mockReceivesTheVideoWithItsPosterAndSaysSo() async throws {
        let backend = ChiefMockBackend(sleep: { _ in })
        var events = backend.events().makeAsyncIterator()
        _ = await events.next()
        let uploaded = try await backend.uploadVideoAttachment(Self.movie, info: Self.info, video: Self.video)
        #expect(uploaded.kind == .video)
        let sent = try await backend.send(ConversationOutgoingDraft(clientMessageID: "mv", text: "", replyToID: nil, attachmentIDs: [uploaded.id]))
        #expect(sent.videoAttachments.first?.video?.poster == Self.poster)
        var reply: ConversationMessage?
        while reply == nil, let event = await events.next() {
            if case .message(let message, _) = event, message.senderID == ChiefIdentity.standard.chiefID { reply = message }
        }
        let text = try #require(reply?.text)
        #expect(text.hasPrefix("Got the video."))
        #expect(text.contains("CMUX-SCENES.mov: 0:06, 1080×1920"))
        #expect(text.contains("poster frame included"))
    }

    @Test func mockReplyNamesEveryVideoAndThePhotos() {
        let one = ConversationAttachment(id: "a", kind: .video, width: 1920, height: 1080, url: nil,
                                         file: ConversationFileInfo(name: "a.mov", mimeType: "video/quicktime", byteCount: 2_000_000),
                                         video: ConversationVideoInfo(durationMs: 8_000, width: 1920, height: 1080))
        var two = one
        two.file?.name = "b.mp4"
        let reply = ChiefMockScript.videoReply([one, two], photos: 2)
        #expect(reply.hasPrefix("Got the 2 videos and the 2 photos.\n"))
        #expect(reply.contains("a.mov: 0:08, 1920×1080"))
        #expect(reply.contains("b.mp4: 0:08"))
        #expect(!reply.contains("poster frame included"))
        #expect(ChiefMockScript.videoReply([one], photos: 1).hasPrefix("Got the video and the photo."))
    }

    /// Try Again after a failed turn sends the video again as a video, poster and length kept.
    @Test func retryKeepsTheVideoAVideo() throws {
        let attachment = ConversationAttachment(id: "att:v", kind: .video, width: 1080, height: 1920, url: nil,
                                                localData: Self.movie, file: Self.info, video: Self.video)
        let message = ConversationMessage(id: "input", seq: 1, clientMessageID: nil, senderID: "me", sentAt: Date(),
                                          text: "what is this?", attachments: [attachment])
        let retry = try #require(ChiefRetryMessage(message))
        #expect(retry.files.count == 1)
        #expect(retry.files.first?.video == Self.video)
        #expect(retry.files.first?.data == Self.movie)
        // Without its bytes (a video from history that was never played) nothing partial is sent.
        var unread = attachment
        unread.localData = nil
        #expect(ChiefRetryMessage(ConversationMessage(id: "i", seq: 1, clientMessageID: nil, senderID: "me", sentAt: Date(),
                                                      text: "x", attachments: [unread])) == nil)
    }
}
