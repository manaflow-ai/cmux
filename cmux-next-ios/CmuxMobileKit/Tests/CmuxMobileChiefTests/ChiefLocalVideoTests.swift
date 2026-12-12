import CmuxConversationCore
import CmuxMobileArtifacts
import Foundation
import Testing
@testable import CmuxMobileChief
@testable import CmuxMobileTransport

/// Lawrence, 2026-12-05: "like if the agent sends me a video". A recording an agent names on a line of its own
/// (a path, a `file://` link, a Markdown link or picture, a code span) plays in the phone's Chief as a video bubble:
/// its first frame and its length, played full screen on a tap (the conversation's own video bubble). With no tap the phone reads only a movie by name in
/// /tmp or a home folder, never a credentials folder or a secret's name, and plays only movie bytes.
@Suite struct ChiefLocalVideoTests {
    @Test func aRecordingOnItsOwnLineIsAVideo() {
        for line in [
            "/tmp/cmux-record/sidebar-fix.mp4",
            "  /tmp/cmux-record/sidebar-fix.mp4  ",
            "file:///tmp/cmux-record/sidebar-fix.mp4",
            "</tmp/cmux-record/sidebar-fix.mp4>",
            "`/tmp/cmux-record/sidebar-fix.mp4`",
            "[sidebar-fix.mp4](/tmp/cmux-record/sidebar-fix.mp4)",
            "![the recording](/tmp/cmux-record/sidebar-fix.mp4)",
            "![the recording](</tmp/cmux-record/sidebar-fix.mp4>)",
        ] {
            #expect(ChiefLocalVideo.path(inLine: line) == "/tmp/cmux-record/sidebar-fix.mp4", "\(line)")
        }
        #expect(ChiefLocalVideo.path(inLine: "/Users/me/Movies/Demo Take 2.MOV") == "/Users/me/Movies/Demo Take 2.MOV")
        #expect(ChiefLocalVideo.path(inLine: "[clip](/Users/me/Movies/Demo%20Take%202.mov)") == "/Users/me/Movies/Demo Take 2.mov")
        #expect(ChiefLocalVideo.path(inLine: "/tmp/a/../b.m4v") == "/tmp/b.m4v")
    }

    /// The failing case the decision names: a non-movie and a denied path stay refused (a plain link).
    @Test func aNonMovieOrADeniedPathStaysALink() {
        for line in [
            "/tmp/notes.txt",
            "/tmp/cmux-record/sidebar-fix.webm",
            "/Users/me/.ssh/clip.mp4",
            "/Users/me/.config/gh/clip.mp4",
            "/tmp/a/.gnupg/clip.mov",
            "/Users/me/Library/Keychains/clip.mp4",
            "/tmp/.env.mp4",
            "/tmp/server.key",
            "~/Movies/clip.mp4",
            "Movies/clip.mp4",
            "/etc/clip.mp4",
            "/clip.mp4",
            "https://example.com/clip.mp4",
            "file://host/tmp/clip.mp4",
            "Here it is: /tmp/cmux-record/sidebar-fix.mp4",
            "[a](/tmp/x.mp4) and [b](/tmp/y.mp4)",
            "",
        ] {
            #expect(ChiefLocalVideo.path(inLine: line) == nil, "\(line)")
        }
    }

    @Test func aMessageNamesEachRecordingOnce() {
        let text = "Recorded both:\n/tmp/a.mp4\n\n[again](/tmp/a.mp4)\n/tmp/b.mov\nsee /tmp/c.mp4"
        #expect(ChiefLocalVideo.paths(in: text) == ["/tmp/a.mp4", "/tmp/b.mov"])
    }

    /// The bytes decide too: a text file the Mac renamed `.mp4` is never a movie on the phone.
    @Test func onlyMovieBytesPlay() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let text = folder.appendingPathComponent("notes.mp4")
        try Data("-----BEGIN OPENSSH PRIVATE KEY-----".utf8).write(to: text)
        #expect(await ChiefMacMovie.read(text) == nil)
        #expect(ChiefLocalVideo.isMovie(Data([0, 0, 0, 0x18]) + Data("ftypisom".utf8)))
        #expect(ChiefLocalVideo.isMovie(Data([0, 0, 0, 0x14]) + Data("ftypqt  ".utf8)))
        #expect(!ChiefLocalVideo.isMovie(Data([0, 0, 0, 0x18]) + Data("ftypM4A ".utf8)))
        // The Mac serves a QuickTime file that begins with its `wide` or `moov` atom: the phone plays it too.
        #expect(ChiefLocalVideo.isMovie(Data([0, 0, 0, 0x08]) + Data("wide".utf8)))
        #expect(ChiefLocalVideo.isMovie(Data([0, 0, 0, 0x08]) + Data("moov".utf8)))
        #expect(!ChiefLocalVideo.isMovie(Data("# notes".utf8)))
    }

    private func object(_ text: String, author: String) -> [String: Any] {
        ["id": "m1", "seq": 3, "author": author, "created_at": "2026-12-06T10:00:00Z",
         "parts": [["type": "text", "text": text]], "reactions": []]
    }

    @Test func aLoadedRecordingBecomesAVideoBubbleWithItsLength() throws {
        let wire = ChiefWire(identity: .standard)
        let copy = URL(fileURLWithPath: "/var/tmp/copy/sidebar-fix.mp4")
        let movie = ChiefMacMovie(url: copy, byteCount: 1_234_567, video: ConversationVideoInfo(durationMs: 10_200, width: 1280, height: 720))
        let text = "Recorded the sidebar fix:\n![the recording](/tmp/cmux-record/sidebar-fix.mp4)"
        let message = try #require(wire.message(object(text, author: ChiefIdentity.standard.chiefID), peerReadSeq: 0,
                                                movies: ["/tmp/cmux-record/sidebar-fix.mp4": movie]))
        #expect(message.text == "Recorded the sidebar fix:")
        let video = try #require(message.attachments.first)
        #expect(message.attachments.count == 1)
        #expect(video.kind == .video)
        #expect(message.videoAttachments.count == 1)
        #expect(video.url == copy)
        #expect(video.file?.name == "sidebar-fix.mp4")
        #expect(video.file?.isVideo == true)
        #expect(video.file?.byteCount == 1_234_567)
        #expect(video.video?.clock == "0:10")
        #expect(video.width == 1280 && video.height == 720)
        #expect(message.links.isEmpty, "the recording's line left with its link")
    }

    /// A mention's place counts the text's lines, so a message with one keeps its recording's line (and still
    /// shows the video).
    @Test func aMessageWithAMentionKeepsItsLines() throws {
        let wire = ChiefWire(identity: .standard)
        let movie = ChiefMacMovie(url: URL(fileURLWithPath: "/var/tmp/x.mp4"), byteCount: 1, video: ConversationVideoInfo(durationMs: 1_000, width: 0, height: 0))
        var object = object("Recorded:\n/tmp/a.mp4\n@You look", author: ChiefIdentity.standard.chiefID)
        object["parts"] = [["type": "text", "text": "Recorded:\n/tmp/a.mp4\n@You look",
                            "runs": [["mention": "user_local", "start": 21, "length": 4]]]]
        let message = try #require(wire.message(object, peerReadSeq: 0, movies: ["/tmp/a.mp4": movie]))
        #expect(message.text.contains("/tmp/a.mp4"))
        #expect(message.attachments.count == 1)
    }

    @Test func aRecordingNotLoadedStaysALink() throws {
        let wire = ChiefWire(identity: .standard)
        let text = "Recorded the sidebar fix:\n/tmp/cmux-record/sidebar-fix.mp4"
        let message = try #require(wire.message(object(text, author: ChiefIdentity.standard.chiefID), peerReadSeq: 0))
        #expect(message.text == text)
        #expect(message.attachments.isEmpty)
    }

    @Test func myOwnTextIsNeverTurnedIntoAVideo() throws {
        let wire = ChiefWire(identity: .standard)
        let movie = ChiefMacMovie(url: URL(fileURLWithPath: "/var/tmp/x.mp4"), byteCount: 1, video: ConversationVideoInfo(durationMs: 1_000, width: 0, height: 0))
        let message = try #require(wire.message(object("/tmp/x.mp4", author: ChiefIdentity.standard.meID), peerReadSeq: 0,
                                                movies: ["/tmp/x.mp4": movie]))
        #expect(message.text == "/tmp/x.mp4")
        #expect(message.attachments.isEmpty)
    }
}

/// The paths a test's reader was asked for.
private final class AskedPaths: @unchecked Sendable {
    private let lock = NSLock()
    private var paths: [String] = []
    var all: [String] { lock.withLock { paths } }
    func add(_ path: String) { lock.withLock { paths.append(path) } }
}

@Suite struct ChiefLocalVideoBackendTests {
    /// The message shows at once as a link; once the Mac's recording is read, it is drawn again with its video
    /// bubble. Each recording is asked for once, and a path that is not a movie is never asked for.
    @Test func aRecordingIsReadOnceThenItsMessageShowsTheVideo() async throws {
        let daemon = FakeDaemon()
        let link = MockMacLink { _, request in daemon.respond(request) }
        let client = DaemonClient(channel: try await link.openChannel(service: "chief", args: [:]))
        let asked = AskedPaths()
        let copy = URL(fileURLWithPath: "/var/tmp/copy/sidebar-fix.mp4")
        let movies = ChiefMacMovies { path in
            asked.add(path)
            return path.hasSuffix(".mp4") ? ChiefMacMovie(url: copy, byteCount: 2_000, video: ConversationVideoInfo(durationMs: 4_000, width: 0, height: 0)) : nil
        }
        let backend = ChiefDaemonBackend(client: client, movies: movies)
        var events = backend.events().makeAsyncIterator()
        guard case .connected? = await events.next() else {
            Issue.record("expected connected first")
            return
        }
        daemon.queueChiefMessage("Recorded it:\n/tmp/cmux-record/sidebar-fix.mp4\n/tmp/notes.txt")
        let first = try await backend.history(beforeSeq: nil, limit: 50)
        _ = try await backend.history(beforeSeq: nil, limit: 50)
        let shown = try #require(first.messages.last)
        #expect(shown.attachments.isEmpty, "a link until the recording is read")
        var redrawn: ConversationMessage?
        while redrawn == nil, let event = await events.next() {
            if case .message(let message, _) = event, message.id == shown.id, !message.attachments.isEmpty { redrawn = message }
        }
        let message = try #require(redrawn)
        #expect(message.text == "Recorded it:\n/tmp/notes.txt")
        #expect(message.attachments.map(\.url) == [copy])
        #expect(message.attachments.first?.video?.clock == "0:04")
        #expect(asked.all == ["/tmp/cmux-record/sidebar-fix.mp4"])

        // Recorded again to the same path: a later message reads its own copy.
        daemon.queueChiefMessage("Again:\n/tmp/cmux-record/sidebar-fix.mp4")
        let second = try await backend.history(beforeSeq: nil, limit: 50)
        _ = try await backend.history(beforeSeq: nil, limit: 50)
        let again = try #require(second.messages.last)
        var redrawnAgain: ConversationMessage?
        while redrawnAgain == nil, let event = await events.next() {
            if case .message(let message, _) = event, message.id == again.id, !message.attachments.isEmpty { redrawnAgain = message }
        }
        #expect(asked.all.count == 2)
        #expect(redrawnAgain?.attachments.first?.id != message.attachments.first?.id)
    }
}

/// The live Chief gets its recording reader from the session's Mac file reader (LiveCoordinator sets
/// `fileSource` before `use`), so the Mac's Chief plays recordings with no change where the backend is made.
@Suite @MainActor struct ChiefLocalVideoSessionTests {
    @Test func theSessionsMacFileReaderReadsChiefsRecordings() async throws {
        let link = MockMacLink { _, request in FakeDaemon().respond(request) }
        let client = DaemonClient(channel: try await link.openChannel(service: "chief", args: [:]))
        let session = ChiefSession(backend: ChiefOfflineBackend())
        let backend = ChiefDaemonBackend(client: client)
        #expect(backend.core.movieSource.current == nil)
        session.fileSource = LinkFileArtifactSource(macName: "Mac", baseDirectory: nil) { link }
        session.use(backend)
        #expect(backend.core.movieSource.current != nil)
    }
}
