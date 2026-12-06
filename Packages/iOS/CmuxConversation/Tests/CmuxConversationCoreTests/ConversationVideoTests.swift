import Foundation
import Testing
@testable import CmuxConversationCore

/// Records video uploads made through `ScriptedBackend` (video-capable for every suite; the other
/// suites never send a video).
private let videoUploads = VideoUploadLog()

private final class VideoUploadLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _uploads: [(info: ConversationFileInfo, video: ConversationVideoInfo, bytes: Int)] = []
    var uploads: [(info: ConversationFileInfo, video: ConversationVideoInfo, bytes: Int)] { lock.withLock { _uploads } }
    func append(_ info: ConversationFileInfo, _ video: ConversationVideoInfo, bytes: Int) {
        lock.withLock { _uploads.append((info, video, bytes)) }
    }
}

extension ScriptedBackend: ConversationVideoBackend {
    func uploadVideoAttachment(_ data: Data, info: ConversationFileInfo, video: ConversationVideoInfo) async throws -> ConversationAttachment {
        videoUploads.append(info, video, bytes: data.count)
        return ConversationAttachment(id: "video-\(info.name)", kind: .video, width: video.width, height: video.height, url: nil,
                                      file: info, video: video)
    }
}

/// A backend that takes files and no videos, or neither (`acceptsFiles`): what a video becomes there.
private final class FilesOnlyBackend: ConversationFileBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var _fileNames: [String] = []
    var fileNames: [String] { lock.withLock { _fileNames } }

    func events() -> AsyncStream<ConversationBackendEvent> { AsyncStream { _ in } }
    func history(beforeSeq: Int?, limit: Int) async throws -> ConversationHistoryPage { ConversationHistoryPage(messages: [], hasMore: false) }
    func send(_ draft: ConversationOutgoingDraft) async throws -> ConversationMessage { throw ConversationBackendError(code: -1, message: "unused") }
    func react(messageID: String, reaction: ConversationReaction?) async throws -> ConversationMessage { throw ConversationBackendError(code: -1, message: "unused") }
    func edit(messageID: String, text: String) async throws -> ConversationMessage { throw ConversationBackendError(code: -1, message: "unused") }
    func unsend(messageID: String) async throws -> ConversationMessage { throw ConversationBackendError(code: -1, message: "unused") }
    func setTyping(_ isTyping: Bool) async {}
    func markRead(upToSeq: Int) async {}
    func uploadImage(_ data: Data, mimeType: String) async throws -> ConversationAttachment { throw ConversationBackendError(code: -1, message: "unused") }
    func close() {}
    func uploadFileAttachment(_ data: Data, info: ConversationFileInfo) async throws -> ConversationAttachment {
        lock.withLock { _fileNames.append(info.name) }
        return ConversationAttachment(id: "file-\(info.name)", kind: .file, width: 0, height: 0, url: nil, file: info)
    }
}

private final class PlainBackend: ConversationBackend, @unchecked Sendable {
    func events() -> AsyncStream<ConversationBackendEvent> { AsyncStream { _ in } }
    func history(beforeSeq: Int?, limit: Int) async throws -> ConversationHistoryPage { ConversationHistoryPage(messages: [], hasMore: false) }
    func send(_ draft: ConversationOutgoingDraft) async throws -> ConversationMessage { throw ConversationBackendError(code: -1, message: "unused") }
    func react(messageID: String, reaction: ConversationReaction?) async throws -> ConversationMessage { throw ConversationBackendError(code: -1, message: "unused") }
    func edit(messageID: String, text: String) async throws -> ConversationMessage { throw ConversationBackendError(code: -1, message: "unused") }
    func unsend(messageID: String) async throws -> ConversationMessage { throw ConversationBackendError(code: -1, message: "unused") }
    func setTyping(_ isTyping: Bool) async {}
    func markRead(upToSeq: Int) async {}
    func uploadImage(_ data: Data, mimeType: String) async throws -> ConversationAttachment { throw ConversationBackendError(code: -1, message: "unused") }
    func close() {}
}

@MainActor
@Suite struct ConversationVideoTests {
    private static let poster = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x01, 0x02])

    private static func pendingVideo(_ name: String, bytes: Int = 64) -> ConversationPendingFile {
        ConversationPendingFile(
            data: Data(repeating: 7, count: bytes),
            info: ConversationFileInfo(name: name, mimeType: "video/quicktime", byteCount: Int64(bytes)),
            video: ConversationVideoInfo(durationMs: 6_000, width: 1080, height: 1920, poster: poster)
        )
    }

    @Test func clockReadsAsPhotosWritesAVideosLength() {
        #expect(ConversationVideoInfo.clock(ms: 0) == "0:00")
        // Under half a second is still a second: a video never reads 0:00.
        #expect(ConversationVideoInfo.clock(ms: 300) == "0:01")
        #expect(ConversationVideoInfo.clock(ms: 7_400) == "0:07")
        #expect(ConversationVideoInfo.clock(ms: 7_600) == "0:08")
        #expect(ConversationVideoInfo.clock(ms: 59_600) == "1:00")
        #expect(ConversationVideoInfo.clock(ms: 723_000) == "12:03")
        #expect(ConversationVideoInfo.clock(ms: 3_723_000) == "1:02:03")
        #expect(ConversationVideoInfo(durationMs: 8_000, width: 1920, height: 1080).clock == "0:08")
    }

    @Test func planSendsWhatFitsShrinksWhatCanAndRefusesTheRest() {
        let limit = ConversationVideoPolicy.ownerMaxBytes
        #expect(ConversationVideoPolicy.maxBytes == limit)
        // An unknown size is tried: the copy is measured before it is sent.
        #expect(ConversationVideoPolicy.plan(originalBytes: nil, compressedEstimate: nil) == .original)
        #expect(ConversationVideoPolicy.plan(originalBytes: 40_000_000, compressedEstimate: nil) == .original)
        #expect(ConversationVideoPolicy.plan(originalBytes: limit, compressedEstimate: nil) == .original)
        // Over the limit: made again at 720p, unless the 720p copy is over it too.
        #expect(ConversationVideoPolicy.plan(originalBytes: limit + 1, compressedEstimate: 60_000_000) == .compressed)
        #expect(ConversationVideoPolicy.plan(originalBytes: 250_000_000, compressedEstimate: nil) == .compressed)
        #expect(ConversationVideoPolicy.plan(originalBytes: 900_000_000, compressedEstimate: limit + 1) == .tooLarge)

        #expect(!ConversationVideoPolicy.accepts(byteCount: 0))
        #expect(ConversationVideoPolicy.accepts(byteCount: 1))
        #expect(ConversationVideoPolicy.accepts(byteCount: limit))
        #expect(!ConversationVideoPolicy.accepts(byteCount: limit + 1))
        #expect(ConversationVideoPolicy.posterMaxBytes == 2_000_000)
    }

    @Test func mimeTypesAreTheTwoTheOwnersTake() {
        #expect(ConversationVideoPolicy.mimeType(forExtension: "MOV") == "video/quicktime")
        #expect(ConversationVideoPolicy.mimeType(forExtension: "qt") == "video/quicktime")
        #expect(ConversationVideoPolicy.mimeType(forExtension: "mp4") == "video/mp4")
        #expect(ConversationVideoPolicy.mimeType(forExtension: "m4v") == "video/mp4")
        #expect(ConversationVideoPolicy.mimeType(forExtension: "gif") == nil)
        #expect(ConversationFileInfo(name: "clip.mov", mimeType: nil, byteCount: 1).isVideo)
        #expect(ConversationFileInfo(name: "clip.mp4", mimeType: nil, byteCount: 1).isVideo)
        #expect(!ConversationFileInfo(name: "notes.pdf", mimeType: nil, byteCount: 1).isVideo)
    }

    @Test func sendShowsTheVideosPosterAtOnceThenUploadsItAsAVideo() async throws {
        let backend = ScriptedBackend(total: 5)
        let store = ConversationStore(backend: backend, pageSize: 30, makeClientMessageID: { "video-send-1" })
        store.apply(.connected(info: backend.info, meID: "me", lagged: false))
        try await waitUntil { store.hasLoadedNewest }

        backend.holdSend = true
        let video = Self.pendingVideo("Scenes-\(UUID().uuidString.prefix(6)).mov")
        let photo = (data: Data([1, 2, 3]), width: 4, height: 3, mimeType: "image/jpeg")
        let rowID = try #require(store.send(text: "what happens here?", images: [photo], files: [video]))
        let pending = try #require(store.message(rowID: rowID))
        #expect(pending.delivery == .sending)
        // The photo first, then the video, as the composer showed them.
        #expect(pending.attachments.map(\.kind) == [.image, .video])
        #expect(pending.mediaAttachments.count == 2)
        let shown = try #require(pending.videoAttachments.first)
        #expect(shown.video?.poster == Self.poster)
        #expect(shown.video?.clock == "0:06")
        #expect(shown.width == 1080 && shown.height == 1920)
        #expect(shown.localData == video.data)
        #expect(shown.file == video.info)
        #expect(pending.fileAttachments.isEmpty)

        backend.releaseSend()
        try await waitUntil { store.message(rowID: rowID)?.seq != nil }
        let upload = try #require(videoUploads.uploads.last { $0.info == video.info })
        #expect(upload.video == video.video)
        #expect(upload.bytes == video.data.count)
        let draft = try #require(backend.sentDrafts.last)
        #expect(draft.attachmentIDs == ["up", "video-\(video.info.name)"])
    }

    @Test func retrySendsTheVideoAgainAsAVideo() async throws {
        let backend = ScriptedBackend(total: 1)
        let store = ConversationStore(backend: backend, pageSize: 30, makeClientMessageID: { "video-retry-1" })
        store.apply(.connected(info: backend.info, meID: "me", lagged: false))
        try await waitUntil { store.hasLoadedNewest }

        backend.failNextSend = true
        let video = Self.pendingVideo("Retry-\(UUID().uuidString.prefix(6)).mov")
        let rowID = try #require(store.send(text: "", files: [video]))
        try await waitUntil { store.message(rowID: rowID)?.delivery?.isFailed == true }
        let before = videoUploads.uploads.filter { $0.info == video.info }.count

        store.retry(rowID: rowID)
        try await waitUntil { store.message(rowID: rowID)?.seq != nil }
        let uploads = videoUploads.uploads.filter { $0.info == video.info }
        #expect(uploads.count == before + 1)
        #expect(uploads.last?.video.poster == Self.poster)
        #expect(backend.sentDrafts.last?.attachmentIDs == ["video-\(video.info.name)"])
    }

    @Test func theOwnersEchoKeepsThePosterMadeHere() async throws {
        let backend = ScriptedBackend(total: 5)
        let store = ConversationStore(backend: backend, pageSize: 30, makeClientMessageID: { "video-echo-1" })
        store.apply(.connected(info: backend.info, meID: "me", lagged: false))
        try await waitUntil { store.hasLoadedNewest }

        backend.holdSend = true
        let video = Self.pendingVideo("Echo-\(UUID().uuidString.prefix(6)).mov")
        let rowID = try #require(store.send(text: "", files: [video]))
        try await waitUntil { backend.sentDrafts.contains { $0.clientMessageID == "video-echo-1" } }

        // The owner's event names the video without its poster's bytes (read later, by hash).
        var echo = ConversationMessage(id: "m6", seq: 6, clientMessageID: "video-echo-1", senderID: "me",
                                       sentAt: Date(timeIntervalSince1970: 360), text: "")
        echo.attachments = [ConversationAttachment(
            id: "video-\(video.info.name)", kind: .video, width: 1080, height: 1920, url: nil, file: video.info,
            video: ConversationVideoInfo(durationMs: 6_000, width: 1080, height: 1920)
        )]
        store.apply(.message(echo, eventSeq: 100))
        let merged = try #require(store.message(rowID: rowID)?.videoAttachments.first)
        #expect(merged.id == "video-\(video.info.name)")
        #expect(merged.video?.poster == Self.poster)
        #expect(merged.localData == video.data)
        backend.releaseSend()
    }

    @Test func historyKeepsNoVideoBytesOrPoster() throws {
        var message = ConversationMessage(id: "m", seq: 1, clientMessageID: nil, senderID: "me", sentAt: Date(timeIntervalSince1970: 0), text: "")
        message.attachments = [ConversationAttachment(
            id: "att:abc", kind: .video, width: 1920, height: 1080, url: nil, localData: Data(repeating: 1, count: 32),
            file: ConversationFileInfo(name: "clip.mov", mimeType: "video/quicktime", byteCount: 32),
            video: ConversationVideoInfo(durationMs: 8_000, width: 1920, height: 1080, poster: Self.poster)
        )]
        let stored = ConversationHistoryDatabase.stored(message)
        let video = try #require(stored.attachments.first)
        #expect(video.localData == nil)
        #expect(video.video?.poster == nil)
        // What the bubble needs before the poster is read again stays.
        #expect(video.video?.durationMs == 8_000)
        #expect(video.kind == .video)
        #expect(video.file?.name == "clip.mov")
    }

    @Test func aBackendWithoutVideosTakesItAsAFileOrRefusesIt() async throws {
        let info = ConversationFileInfo(name: "clip.mov", mimeType: "video/quicktime", byteCount: 4)
        let video = ConversationVideoInfo(durationMs: 1_000, width: 2, height: 2)
        let files = FilesOnlyBackend()
        let uploaded = try await files.uploadVideo(Data([1, 2, 3, 4]), info: info, video: video)
        #expect(uploaded.kind == .file)
        #expect(files.fileNames == ["clip.mov"])

        await #expect(throws: ConversationBackendError.self) {
            _ = try await PlainBackend().uploadVideo(Data([1, 2, 3, 4]), info: info, video: video)
        }
    }

    @Test func playingReadsTheLocalCopyFirstThenTheBackend() async throws {
        let backend = ScriptedBackend(total: 0)
        let store = ConversationStore(backend: backend, pageSize: 30)
        let local = ConversationAttachment(id: "v", kind: .video, width: 0, height: 0, url: nil, localData: Data([9, 9]))
        #expect(try await store.videoData(for: local) == Data([9, 9]))
        // ScriptedBackend keeps the default: a received video it cannot read fails visibly.
        let remote = ConversationAttachment(id: "att:remote", kind: .video, width: 0, height: 0, url: nil)
        await #expect(throws: ConversationBackendError.self) { _ = try await store.videoData(for: remote) }
    }

    @Test func accessibilityReadsTheVideosLength() {
        var message = ConversationMessage(id: "m", seq: 1, clientMessageID: nil, senderID: "lc", sentAt: Date(timeIntervalSince1970: 0), text: "")
        message.attachments = [ConversationAttachment(
            id: "v", kind: .video, width: 1920, height: 1080, url: nil,
            video: ConversationVideoInfo(durationMs: 8_000, width: 1920, height: 1080)
        )]
        let one = ConversationAccessibilityText.messageLabel(message, isOutgoing: false, senderName: "Lawrence", reactorName: { _ in nil }, time: "9:41")
        #expect(one.contains("Video, 0:08"))
        message.attachments.append(message.attachments[0])
        let two = ConversationAccessibilityText.messageLabel(message, isOutgoing: false, senderName: "Lawrence", reactorName: { _ in nil }, time: "9:41")
        #expect(two.contains("2 videos"))
    }
}
