import CmuxEgress
import CmuxHomeCore
import Foundation
import Testing
@testable import MessagesLabHome

/// Lawrence, 2026-12-04, of a subagent's `[clip](https://raw.githubusercontent.com/…/before-after.mp4)` that drew as
/// a bare link: "can we handle videos better". The Chief pane does what the agent pane does, by the same rule
/// (CmuxEgress `WebMedia`, schemas/web-media/policy.json): a PR clip shows its first frame and length and plays on
/// a click; a video anywhere else is a click-to-load row that makes no request until the click. A link in a
/// sentence stays a link, and its video follows the paragraph.
@MainActor @Suite(.serialized) struct HomeWebVideoTests {
    init() {
        HomeMarkdownPolicy.install()
    }

    static let clip = "https://raw.githubusercontent.com/manaflow-ai/cmux/pr-media/74162/before-after.mp4"
    static let elsewhere = "https://media.example.com/recordings/login-flow.mp4"
    static let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/web-clip.mp4")

    /// A fake network: answers `body` for every fetch and records each one (URL, hosts it may reach, byte cap).
    final class Network: @unchecked Sendable {
        struct Request: Equatable { let url: URL; let hops: Set<String>?; let maximumBytes: Int }
        private let lock = NSLock()
        private var _requests: [Request] = []
        let body: Data?
        init(body: Data?) { self.body = body }
        var requests: [Request] { lock.withLock { _requests } }
        var fetch: HomeWebVideos.Fetch {
            { [self] url, hops, maximumBytes, _ in
                lock.withLock { _requests.append(Request(url: url, hops: hops, maximumBytes: maximumBytes)) }
                return body
            }
        }
    }

    static func videos(_ network: Network) -> HomeWebVideos {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("home-web-videos-\(UUID().uuidString)")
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
            case let .link(url, _, _, _, _): "link:" + url
            default: "other"
            }
        }
    }

    static func webVideo(_ parts: [Part]) -> MessagesLabHome.Attachment? {
        parts.lazy.compactMap { if case let .attachment(a) = $0, HomeWebVideos.source(a.id) != nil { a } else { nil } }.first
    }

    @Test func aClipLinkInASentenceStaysALinkAndItsVideoFollowsTheParagraph() async throws {
        let network = Network(body: try Data(contentsOf: Self.fixture))
        let videos = Self.videos(network)
        let text = "Here is the [clip](\(Self.clip)) from the PR.\n\nCan you check what broke?"
        let before = Self.parts(text, videos)
        #expect(Self.shown(before).count == 3, "\(Self.shown(before))")
        #expect(Self.shown(before).first == "text:Here is the clip from the PR.")
        guard case let .text(_, runs)? = before.first else { Issue.record("no text first: \(before)"); return }
        #expect(runs.contains { $0.link == Self.clip }, "the words keep their link")
        #expect(Self.shown(before).last == "text:Can you check what broke?")
        #expect(Self.webVideo(before)?.kind == "file" || Self.webVideo(before)?.kind == "video", "a video row after the paragraph")

        // A PR clip loads with no click: held to raw.githubusercontent.com and the no-click cap.
        await videos.prepare(Self.clip)
        #expect(network.requests == [.init(url: URL(string: Self.clip)!, hops: WebMedia.rawHops, maximumBytes: WebMedia.autoMaximumBytes)])
        let ready = try #require(Self.webVideo(Self.parts(text, videos)))
        #expect(ready.kind == "video")
        #expect(ready.width == 160 && ready.height == 90, "its real size, so its real aspect")
        #expect(abs((ready.durationSeconds ?? 0) - 2) < 0.2, "its length: \(String(describing: ready.durationSeconds))")
        let poster = try #require(ready.poster.flatMap(URL.init(string:)))
        #expect(FileManager.default.fileExists(atPath: poster.path), "its first frame is a file")
        let movie = try await videos.originalURL(for: try #require(videos.attachmentRef(for: ready)))
        #expect(FileManager.default.fileExists(atPath: movie.path), "a click plays the local copy")
    }

    @Test func aClipOnALineOfItsOwnIsTheVideoInItsPlace() async throws {
        let network = Network(body: try Data(contentsOf: Self.fixture))
        let videos = Self.videos(network)
        let parts = Self.parts("Before the fix:\n\(Self.clip)\nAfter it.", videos)
        #expect(Self.shown(parts).count == 3, "\(Self.shown(parts))")
        #expect(Self.shown(parts).first == "text:Before the fix:")
        #expect(Self.shown(parts).last == "text:After it.")
        #expect(!Self.shown(parts).contains { $0.hasPrefix("link:") }, "no link card for the clip")
    }

    @Test func aVideoElsewhereMakesNoRequestUntilItsClick() async throws {
        let network = Network(body: try Data(contentsOf: Self.fixture))
        let videos = Self.videos(network)
        let text = "The same flow from the docs site:\n\n\(Self.elsewhere)"
        let row = try #require(Self.webVideo(Self.parts(text, videos)))
        #expect(row.kind == "file", "a click-to-load row, not an empty video box")
        #expect(row.fileName == "login-flow.mp4")
        #expect(HomeWebVideos.detail(row)?.contains("media.example.com") == true, "\(String(describing: HomeWebVideos.detail(row)))")
        await videos.settle()
        _ = Self.parts(text, videos)
        await videos.settle()
        #expect(network.requests.isEmpty, "no request before the click: \(network.requests)")

        // The click: any https host, the click's larger cap, no host list (the guarded fetch checks every hop).
        await videos.prepare(Self.elsewhere, click: true)
        #expect(network.requests == [.init(url: URL(string: Self.elsewhere)!, hops: nil, maximumBytes: WebMedia.maximumBytes)])
        #expect(Self.webVideo(Self.parts(text, videos))?.kind == "video")
    }

    @Test func aClipTheFetchRefusesWaitsForAClick() async throws {
        let network = Network(body: nil)
        let videos = Self.videos(network)
        await videos.prepare(Self.clip)
        let row = try #require(Self.webVideo(Self.parts(Self.clip, videos)))
        #expect(row.kind == "file")
        #expect(network.requests.count == 1)
        _ = Self.parts(Self.clip, videos)
        await videos.settle()
        #expect(network.requests.count == 1, "a refused load with no click is not tried again by itself")
    }

    @Test func bytesThatAreNoVideoNeverPlay() async throws {
        let network = Network(body: Data("<html><body>Sign in</body></html>".utf8))
        let videos = Self.videos(network)
        await videos.prepare(Self.elsewhere, click: true)
        let row = try #require(Self.webVideo(Self.parts(Self.elsewhere, videos)))
        #expect(row.kind == "file")
        #expect(row.transfer == .failed)
    }

    @Test func linksThatAreNoVideoOrSitInCodeStayAsTheyWere() {
        let videos = Self.videos(Network(body: nil))
        #expect(Self.webVideo(Self.parts("See https://example.com/page.html for more.", videos)) == nil)
        #expect(Self.webVideo(Self.parts("```\ncurl -O \(Self.clip)\n```", videos)) == nil)
        #expect(Self.webVideo(Self.parts("Not a video: http://raw.githubusercontent.com/o/r/main/clip.mp4", videos)) == nil)
    }

    @Test func oneVideoForTheSameLinkTwice() {
        let videos = Self.videos(Network(body: nil))
        let parts = Self.parts("The [clip](\(Self.clip)) again: \(Self.clip)", videos)
        #expect(parts.filter { if case let .attachment(a) = $0 { HomeWebVideos.source(a.id) != nil } else { false } }.count == 1)
    }

    /// Review of #75384: a GitHub screenshot (`![alt](…/user-attachments/assets/<id>)`) is a picture, never a video
    /// row, and nothing is fetched for it.
    @Test func aPictureOfAGitHubAttachmentIsNoVideo() {
        let network = Network(body: nil)
        let videos = Self.videos(network)
        let shot = "https://github.com/user-attachments/assets/0b1c2d3e-4f50-6172-8394-a5b6c7d8e9f0"
        #expect(Self.webVideo(Self.parts("The fix:\n![after](\(shot))", videos)) == nil)
        #expect(Self.webVideo(Self.parts("Before ![b](\(shot)) and after.", videos)) == nil)
        #expect(network.requests.isEmpty)
    }

    /// Review of #75384: a running reply starts no load (a user attachment's id is a valid address after 8 of its
    /// characters, so each token would fetch a new, cut address); the posted reply does.
    @Test func aRunningReplyStartsNoLoad() async {
        let network = Network(body: nil)
        let videos = Self.videos(network)
        let cut = "https://github.com/user-attachments/assets/2c19c512"
        let parts = HomeStreamMapper().parts("Here is the clip: \(cut)", links: { _ in nil }, videos: videos)
        #expect(Self.webVideo(parts) != nil, "the row holds its place while it streams")
        await videos.settle()
        #expect(network.requests.isEmpty, "\(network.requests)")
    }

    /// Review of #75384: this Mac's player cannot decode WebM, so a WebM clip is never fetched: its card opens the browser.
    @Test func aWebMClipOpensInTheBrowserWithNoRequest() async throws {
        let network = Network(body: try Data(contentsOf: Self.fixture))
        let videos = Self.videos(network)
        let webm = "https://raw.githubusercontent.com/o/r/pr-media/1/demo.webm"
        let row = try #require(Self.webVideo(Self.parts(webm, videos)))
        #expect(row.kind == "file" && row.transfer == .failed)
        await videos.prepare(webm, click: true)
        #expect(network.requests.isEmpty)
    }

    /// Review of #75384: a person's own text shows as typed (its local send has no video rows).
    @Test func aPersonsOwnTextIsNotSplit() {
        let parts = HomeMapping.parts(.text("Look at \(Self.clip) please"), markdown: false, videos: Self.videos(Network(body: nil)))
        #expect(Self.webVideo(parts) == nil)
    }

    /// Review of #75384: a clip loaded before (another chat, an earlier open) shows from its copy, with no request;
    /// a GitHub attachment's name takes its bytes' extension.
    @Test func aClipLoadedBeforeNeedsNoRequest() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("home-web-videos-\(UUID().uuidString)")
        let first = Network(body: try Data(contentsOf: Self.fixture))
        let attachment = "https://github.com/user-attachments/assets/0b1c2d3e-4f50-6172-8394-a5b6c7d8e9f0"
        let one = HomeWebVideos(directory: folder, fetch: first.fetch)
        await one.prepare(attachment)
        #expect(first.requests.count == 1)
        #expect(Self.webVideo(Self.parts(attachment, one))?.fileName == "0b1c2d3e-4f50-6172-8394-a5b6c7d8e9f0.mp4")
        let again = Network(body: nil)
        let two = HomeWebVideos(directory: folder, fetch: again.fetch)
        await two.prepare(attachment)
        #expect(again.requests.isEmpty)
        #expect(Self.webVideo(Self.parts(attachment, two))?.kind == "video")
    }

    /// The rows a message maps to never depend on whether a video loaded (HomeDiff and replies map parts with no
    /// lookups): a video is one part, a row or a bubble.
    @Test func theNumberOfPartsIsTheSameBeforeAndAfterTheLoad() async throws {
        let videos = Self.videos(Network(body: try Data(contentsOf: Self.fixture)))
        let text = "Here is the [clip](\(Self.clip)).\n\nAnd \(Self.elsewhere) too."
        let before = Self.parts(text, videos).count
        await videos.prepare(Self.clip)
        #expect(Self.parts(text, videos).count == before)
        #expect(HomeMapping.parts(.text(text), markdown: true).count == before)
    }
}
