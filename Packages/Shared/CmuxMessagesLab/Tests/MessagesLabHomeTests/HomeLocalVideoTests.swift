import CmuxEgress
import CmuxHomeCore
import Foundation
import Testing
@testable import MessagesLabHome

/// Lawrence, 2026-12-05, of the Chief pane's web videos: "like if the agent sends me a video". An agent's reply that
/// names a video file on this Mac (a recording it just made, a path, a `file://` link, a Markdown link or picture to
/// it) shows the video inline: its first frame at its real aspect and its length, and it plays on a click. A local
/// file is trusted, so it needs no Load click and makes no network request. The rule is CmuxEgress
/// `WebMedia.localVideo` (schemas/web-media/policy.json `local`), the agent pane's too.
@MainActor @Suite(.serialized) struct HomeLocalVideoTests {
    init() {
        HomeMarkdownPolicy.install()
    }

    static let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/web-clip.mp4")

    /// A network that must never be asked: a local video is read from disk.
    final class Network: @unchecked Sendable {
        private let lock = NSLock()
        private var _count = 0
        var count: Int { lock.withLock { _count } }
        var fetch: HomeWebVideos.Fetch {
            { [self] _, _, _, _ in
                lock.withLock { _count += 1 }
                return nil
            }
        }
    }

    /// `data` (the 2 s, 160x90 clip by default) written to a fresh folder in /tmp, as an agent's recording lands.
    static func recording(_ name: String = "run.mp4", data: Data? = nil) throws -> String {
        let folder = URL(fileURLWithPath: "/tmp", isDirectory: true).appendingPathComponent("cmux-home-local-video-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(name)
        try (data ?? Data(contentsOf: fixture)).write(to: file)
        return file.path
    }

    static func videos(_ network: Network) -> HomeWebVideos {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("home-local-videos-\(UUID().uuidString)")
        return HomeWebVideos(directory: folder, fetch: network.fetch)
    }

    static func parts(_ text: String, _ videos: HomeWebVideos) -> [Part] {
        HomeMapping.parts(.text(text), markdown: true, videos: videos)
    }

    static func shown(_ parts: [Part]) -> [String] {
        parts.map { part in
            switch part {
            case let .text(t, _): "text:" + t
            case let .attachment(a): "\(a.kind):" + (HomeWebVideos.source(a.id) ?? a.id)
            default: "other"
            }
        }
    }

    static func videoParts(_ parts: [Part]) -> [MessagesLabHome.Attachment] {
        parts.compactMap { if case let .attachment(a) = $0, HomeWebVideos.source(a.id) != nil { a } else { nil } }
    }

    @Test func aRecordingOnALineOfItsOwnPlaysWithNoClick() async throws {
        let path = try Self.recording()
        let network = Network()
        let videos = Self.videos(network)
        let text = "Recorded the fix:\n\(path)\nIt plays from the start."
        let before = Self.parts(text, videos)
        #expect(Self.shown(before).count == 3, "\(Self.shown(before))")
        #expect(Self.shown(before).first == "text:Recorded the fix:")
        #expect(Self.shown(before).last == "text:It plays from the start.")

        await videos.prepare(path)
        let ready = try #require(Self.videoParts(Self.parts(text, videos)).first)
        #expect(ready.kind == "video", "the video itself, not a card")
        #expect(ready.fileName == "run.mp4")
        #expect(ready.width == 160 && ready.height == 90, "its real size, so its real aspect")
        #expect(abs((ready.durationSeconds ?? 0) - 2) < 0.2, "its length: \(String(describing: ready.durationSeconds))")
        let poster = try #require(ready.poster.flatMap(URL.init(string:)))
        #expect(FileManager.default.fileExists(atPath: poster.path), "its first frame is a file")
        let movie = try await videos.originalURL(for: try #require(videos.attachmentRef(for: ready)))
        #expect(movie.resolvingSymlinksInPath().path == URL(fileURLWithPath: path).resolvingSymlinksInPath().path,
                "a click plays the file itself, no copy")
        #expect(network.count == 0, "a local file makes no request")
    }

    @Test func everyWayAnAgentWritesALocalVideoShowsIt() async throws {
        let path = try Self.recording("Screen Recording 2026-12-05 at 10.00.00.mov")
        let encoded = URL(fileURLWithPath: path).absoluteString
        let plain = try Self.recording("demo.m4v")
        let forms = [
            plain,
            "file://" + plain,
            encoded,
            "[the recording](\(encoded))",
            "![the recording](\(plain))",
            "<\(path)>",
            "`\(path)`",
        ]
        let videos = Self.videos(Network())
        for form in forms {
            let parts = Self.parts("Here it is:\n\n\(form)", videos)
            #expect(Self.videoParts(parts).count == 1, "\(form): \(Self.shown(parts))")
            #expect(!Self.shown(parts).contains { $0.hasPrefix("text:") && $0.contains("!") }, "\(form): no picture syntax left")
        }
    }

    @Test func aRecordingNamedInASentenceFollowsItsParagraph() throws {
        let path = try Self.recording()
        let parts = Self.parts("I saved the recording to \(path) for you.\n\nWant another take?", Self.videos(Network()))
        #expect(Self.shown(parts).count == 3, "\(Self.shown(parts))")
        // The sentence keeps its words and its path, which shows as the file's name chip (HomeAutoLinks).
        #expect(Self.shown(parts).first == "text:I saved the recording to run.mp4 for you.", "\(Self.shown(parts))")
        #expect(Self.videoParts(parts).count == 1)
        #expect(Self.shown(parts).last == "text:Want another take?")
    }

    @Test func aSecretFolderOrAPlaceOutsideTheRootsShowsNoVideo() {
        let videos = Self.videos(Network())
        for path in [NSHomeDirectory() + "/.ssh/clip.mp4", "/var/db/clip.mp4", "/tmp/.env.mp4", "/tmp/clip.webm"] {
            #expect(Self.videoParts(Self.parts("Look:\n\(path)", videos)).isEmpty, "\(path)")
        }
        #expect(Self.videoParts(Self.parts("```\nffmpeg -i /tmp/in.mov /tmp/out.mp4\n```", videos)).isEmpty, "code stays code")
    }

    @Test func aMissingRecordingIsACardThatShowsItInFinder() async throws {
        let path = "/tmp/cmux-home-local-video-\(UUID().uuidString)/gone.mp4"
        let videos = Self.videos(Network())
        await videos.prepare(path)
        let card = try #require(Self.videoParts(Self.parts(path, videos)).first)
        #expect(card.kind == "file" && card.transfer == .failed)
        #expect(HomeWebVideos.detail(card)?.contains(CmuxStrings.webVideoShowInFinder) == true, "\(String(describing: HomeWebVideos.detail(card)))")
    }

    @Test func aFileThatIsNoVideoNeverPlays() async throws {
        let path = try Self.recording("notes.mp4", data: Data("not a movie".utf8))
        let videos = Self.videos(Network())
        await videos.prepare(path)
        let card = try #require(Self.videoParts(Self.parts(path, videos)).first)
        #expect(card.kind == "file" && card.transfer == .failed)
    }

    /// A local video costs no network, so it loads while the reply still streams.
    @Test func aRunningReplyShowsALocalRecording() async throws {
        let path = try Self.recording()
        let network = Network()
        let videos = Self.videos(network)
        let parts = HomeStreamMapper().parts("Recorded it: \(path)", links: { _ in nil }, videos: videos)
        #expect(Self.videoParts(parts).count == 1, "\(Self.shown(parts))")
        await videos.settle()
        #expect(Self.videoParts(HomeStreamMapper().parts("Recorded it: \(path)", links: { _ in nil }, videos: videos)).first?.kind == "video")
        #expect(network.count == 0)
    }

    /// The rows a message maps to never depend on whether its video loaded (HomeDiff maps with no store).
    @Test func theNumberOfPartsIsTheSameBeforeAndAfterTheLoad() async throws {
        let path = try Self.recording()
        let videos = Self.videos(Network())
        let text = "Recorded it:\n\n\(path)"
        let before = HomeMapping.parts(.text(text), markdown: true).count
        await videos.prepare(path)
        #expect(Self.parts(text, videos).count == before)
    }

    // MARK: Review of #75427

    /// "`in.mov` to `out.mp4`" is two code spans in a sentence, never one path: the line keeps its words, and files a
    /// sentence only mentions show when they are there.
    @Test func aLineOfTwoCodeSpansKeepsItsWords() {
        let videos = Self.videos(Network())
        let missing = "/tmp/cmux-home-local-video-\(UUID().uuidString)"
        for line in ["`\(missing)/in.mov` to `\(missing)/out.mp4`", "<\(missing)/a.mp4> or <\(missing)/b.mp4>"] {
            let parts = Self.parts("Converted:\n\(line)", videos)
            #expect(Self.videoParts(parts).isEmpty, "\(line): \(Self.shown(parts))")
            #expect(Self.shown(parts).count == 1, "\(line): the words stay: \(Self.shown(parts))")
        }
    }

    /// One file however it is spelled is one video.
    @Test func oneRecordingSpelledTwoWaysIsOneVideo() throws {
        let path = try Self.recording()
        let parts = Self.parts("Saved to \(path) ([open](file://\(path))).", Self.videos(Network()))
        #expect(Self.videoParts(parts).count == 1, "\(Self.shown(parts))")
    }

    /// A recording still being written, or missing, when its reply draws plays once the file is there: the store
    /// reads a file again when it changed (HomeWebVideos.stamp).
    @Test func aRecordingThatArrivesLaterPlaysWhenItIsThere() async throws {
        let folder = URL(fileURLWithPath: "/tmp", isDirectory: true).appendingPathComponent("cmux-home-local-video-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.appendingPathComponent("late.mp4").path
        let videos = Self.videos(Network())
        await videos.prepare(path)
        #expect(Self.videoParts(Self.parts(path, videos)).first?.transfer == .failed)
        try Data(contentsOf: Self.fixture).write(to: URL(fileURLWithPath: path))
        _ = Self.parts(path, videos)
        await videos.settle()
        #expect(Self.videoParts(Self.parts(path, videos)).first?.kind == "video", "the file is there now")
    }

    /// An agent that records to the same path again gets the new recording, not the first one's poster.
    @Test func aRecordingMadeAgainIsReadAgain() async throws {
        let path = try Self.recording()
        let videos = Self.videos(Network())
        await videos.prepare(path)
        let first = try #require(Self.videoParts(Self.parts(path, videos)).first)
        #expect(first.kind == "video")
        try Data("no movie now".utf8).write(to: URL(fileURLWithPath: path))
        _ = Self.parts(path, videos)
        await videos.settle()
        #expect(Self.videoParts(Self.parts(path, videos)).first?.transfer == .failed, "the new file is read, not the old poster kept")
    }

    /// A QuickTime movie may begin with another atom than `ftyp` (an older or camera `.mov`); AVFoundation reads it.
    @Test func aMovieThatStartsWithAnotherAtomIsAMovie() {
        for atom in ["moov", "mdat", "wide", "free"] {
            #expect(HomeWebVideos.leadingMovieAtom(Data([0, 0, 0, 8]) + Data(atom.utf8) + Data(count: 4)), "\(atom)")
        }
        #expect(!HomeWebVideos.leadingMovieAtom(Data("<html><body>".utf8)))
    }
}
