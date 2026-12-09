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

/// A backend whose video read fails `failures` times, then returns two bytes.
private final class FlakyVideoBackend: ConversationVideoBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var _reads = 0
    private let failures: Int
    var reads: Int { lock.withLock { _reads } }

    init(failures: Int) { self.failures = failures }

    func videoData(for attachment: ConversationAttachment) async throws -> Data {
        let read = lock.withLock { _reads += 1; return _reads }
        if read <= failures { throw ConversationBackendError(code: -4, message: "the video could not be read") }
        return Data([4, 2])
    }

    func uploadVideoAttachment(_ data: Data, info: ConversationFileInfo, video: ConversationVideoInfo) async throws -> ConversationAttachment {
        throw ConversationBackendError(code: -1, message: "unused")
    }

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

/// The waits a retry asked for (or one entry per attempt).
private final class WaitLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _all: [Duration] = []
    var all: [Duration] { lock.withLock { _all } }
    func add(_ wait: Duration) { lock.withLock { _all.append(wait) } }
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
        // ScriptedBackend keeps the default: a received video it cannot read fails at once, unretried.
        let remote = ConversationAttachment(id: "att:remote", kind: .video, width: 0, height: 0, url: nil)
        await #expect(throws: ConversationVideoUnavailable.self) { _ = try await store.videoData(for: remote) }
    }

    /// A video that names a local copy that is gone (a kept transcript after the copy was removed) never
    /// opens the player on the missing file, and its read fails at once instead of retrying.
    @Test func aGoneLocalCopyFailsAtOnce() async throws {
        let store = ConversationStore(backend: ScriptedBackend(total: 0), pageSize: 30)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let there = folder.appendingPathComponent("there.mp4")
        try Data([0, 0, 0, 8]).write(to: there)
        let kept = ConversationAttachment(id: "mac-video:m1:/tmp/there.mp4", kind: .video, width: 0, height: 0, url: there)
        #expect(kept.directVideoURL == there)
        #expect(!kept.isMissingLocalCopy)
        let gone = ConversationAttachment(id: "mac-video:m1:/tmp/gone.mp4", kind: .video, width: 0, height: 0,
                                          url: folder.appendingPathComponent("gone.mp4"))
        #expect(gone.directVideoURL == nil)
        #expect(gone.isMissingLocalCopy)
        await #expect(throws: ConversationVideoUnavailable.self) { _ = try await store.videoData(for: gone) }
        // A web address plays directly; only a local file can be gone.
        let web = ConversationAttachment(id: "w", kind: .video, width: 0, height: 0, url: URL(string: "https://example.com/v.mp4"))
        #expect(web.directVideoURL == web.url)
        #expect(!web.isMissingLocalCopy)
    }

    /// A movie header can claim any length; one that is not a real length is 0 (no length), never a trap.
    @Test func aBrokenLengthNeverTraps() {
        #expect(ConversationVideoInfo.durationMs(seconds: 3.04) == 3_040)
        #expect(ConversationVideoInfo.durationMs(seconds: 0) == 0)
        #expect(ConversationVideoInfo.durationMs(seconds: 4.6e18) == 0)
        #expect(ConversationVideoInfo.durationMs(seconds: .infinity) == 0)
        #expect(ConversationVideoInfo.durationMs(seconds: .nan) == 0)
        #expect(ConversationVideoInfo.durationMs(seconds: -1) == 0)
    }

    /// A read that fails once (the link blinked) plays on the next try, with no prompt in between.
    @Test func playingRetriesAFailedReadOnItsOwn() async throws {
        let backend = FlakyVideoBackend(failures: 1)
        let store = ConversationStore(backend: backend, pageSize: 30)
        let remote = ConversationAttachment(id: "att:remote", kind: .video, width: 0, height: 0, url: nil)
        #expect(try await store.videoData(for: remote) == Data([4, 2]))
        #expect(backend.reads == 2)
    }

    @Test func retryBacksOffAndStopsAtTheSharedBound() async throws {
        let waits = WaitLog()
        let attempts = WaitLog()
        await #expect(throws: ConversationBackendError.self) {
            _ = try await ConversationRetry.run(jitter: { 1 }, sleep: { waits.add($0) }) { () async throws -> Int in
                attempts.add(.zero)
                throw ConversationBackendError(code: -4, message: "the video could not be read")
            }
        }
        // 0.5 + 1 + 2 + 4 s fit the 10 s bound; the next wait (8 s) would pass it, so the 5th failure stands.
        #expect(waits.all == [.milliseconds(500), .seconds(1), .seconds(2), .seconds(4)])
        #expect(attempts.all.count == 5)
        #expect(ConversationRetry.bound == .seconds(10))
    }

    @Test func retryReturnsTheFirstSuccessAndSkipsWhatItIsToldNotToRetry() async throws {
        let waits = WaitLog()
        let attempts = WaitLog()
        let value = try await ConversationRetry.run(sleep: { waits.add($0) }) { () async throws -> String in
            attempts.add(.zero)
            if attempts.all.count < 3 { throw ConversationBackendError(code: -4, message: "blip") }
            return "played"
        }
        #expect(value == "played")
        // Jittered: each wait is 75 to 125 percent of 0.5 s, then of 1 s.
        #expect(waits.all.count == 2)
        #expect(waits.all.first.map { $0 >= .milliseconds(375) && $0 <= .milliseconds(625) } == true)
        #expect(waits.all.last.map { $0 >= .milliseconds(750) && $0 <= .milliseconds(1_250) } == true)

        let refused = WaitLog()
        await #expect(throws: ConversationVideoUnavailable.self) {
            _ = try await ConversationRetry.run(retrying: { !($0 is ConversationVideoUnavailable) }, sleep: { refused.add($0) }) { () async throws -> Int in
                throw ConversationVideoUnavailable()
            }
        }
        #expect(refused.all.isEmpty)

        await #expect(throws: CancellationError.self) {
            _ = try await ConversationRetry.run(sleep: { refused.add($0) }) { () async throws -> Int in throw CancellationError() }
        }
        #expect(refused.all.isEmpty)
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
