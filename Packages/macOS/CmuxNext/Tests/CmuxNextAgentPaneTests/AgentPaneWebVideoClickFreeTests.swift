import CmuxEgress
@testable import CmuxNextAgentPane
import CmuxNextRemoteFetch
import CmuxNextSettings
import Foundation
import Testing

/// Web video in a chat (Lawrence, 2026-12-04, of a PR clip drawn as an empty card with only its
/// site, the link and Load video: "can we handle videos better"). A PR's clip on
/// raw.githubusercontent.com and a GitHub user attachment load with no click (`media.load` with
/// `auto: true`), held to GitHub's hosts and a smaller cap and spending no gesture; any other site,
/// lookalike or odd spelling is fetched only after the person's click, as
/// ``AgentPaneMediaNoAutoActionTests`` holds for the rest of a reply's media. Every fetch is a spy.
@MainActor
struct AgentPaneWebVideoClickFreeTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    /// Every URL the host fetched, with the hosts each was held to (nil: any).
    private nonisolated final class Fetches: AgentPaneImageFetching, @unchecked Sendable {
        private let lock = NSLock()
        private var urls: [URL] = []
        private var limits: [Set<String>?] = []
        private let body: Data
        init(body: Data) { self.body = body }
        var all: [URL] { lock.withLock { urls } }
        var hosts: [Set<String>?] { lock.withLock { limits } }
        func fetch(_ url: URL) async -> Result<Data, AgentPaneReplyError> {
            lock.withLock { urls.append(url); limits.append(nil) }
            return .success(body)
        }
        func fetch(_ url: URL, within hosts: Set<String>) async -> Result<Data, AgentPaneReplyError> {
            lock.withLock { urls.append(url); limits.append(hosts) }
            return .success(body)
        }
    }

    private final class Effects {
        var seen: [String] = []
    }

    private struct Pane {
        let model: AgentPaneModel
        let effects: Effects
        let media: Fetches
        let project: URL
    }

    /// The first bytes of an MP4 (`ftyp isom`), which the web media copy sniffs.
    private static let mp4 = Data([0, 0, 0, 0x18]) + Data("ftypisom".utf8) + Data(count: 16)

    private static func pane(setting: AgentPaneReplySetting = .fallback) throws -> Pane {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("web-video-\(UUID().uuidString)", isDirectory: true)
        let project = folder.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let model = AgentPaneModel(host: NoHost())
        let effects = Effects()
        let media = Fetches(body: mp4)
        let links = model.replyLinks
        links.settings = { setting }
        links.fetcher = Fetches(body: Data())
        links.mediaFetcher = media
        links.imageFolder = folder.appendingPathComponent("copies", isDirectory: true)
        links.revealFolder = { effects.seen.append("revealFolder \($0.path)") }
        links.revealFile = { effects.seen.append("revealFile \($0.path)") }
        links.quickLookFile = { effects.seen.append("quickLook \($0.path)") }
        model.onOpenFile = { url, _, _ in effects.seen.append("file \(url.path)"); return true }
        model.onOpenPreview = { effects.seen.append("preview \($0)"); return true }
        model.workspaceRoots = { [project.path] }
        return Pane(model: model, effects: effects, media: media, project: project)
    }

    private static func ask(_ pane: Pane, _ method: String, _ params: [String: Any], click: Bool = false) async -> [String: Any] {
        if click { pane.model.transport.gestures.record(click: true) }
        return await pane.model.respond(to: AgentPaneRequest(body: ["method": method, "params": params]))
    }

    private static func errorCode(_ reply: [String: Any]) -> String? {
        (reply["error"] as? [String: Any])?["code"] as? String
    }

    private static func src(_ reply: [String: Any]) -> String? {
        (reply["value"] as? [String: Any])?["src"] as? String
    }

    /// A web address no other test fetched (web media copies are kept per address for the app's life).
    private static func web(_ ext: String) -> String { "https://media.example.com/\(UUID().uuidString).\(ext)" }

    private nonisolated struct PublicResolver: RemoteAddressResolving {
        func resolve(_ host: String) async throws -> [RemoteAddress] { [.v4([140, 82, 112, 3])] }
    }

    /// Answers a redirect for each "host/path" in `redirects` and "png" for any other; records each host.
    private nonisolated final class Hops: RemoteFetchTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [String] = []
        private var targets: [String: String] = [:]
        var hosts: [String] { lock.withLock { seen } }
        var redirects: [String: String] {
            get { lock.withLock { targets } }
            set { lock.withLock { targets = newValue } }
        }
        func send(_ request: RemoteFetchRequest, maximumBytes: Int) async throws -> RemoteFetchResponse {
            let target = lock.withLock { () -> String? in
                seen.append(request.host)
                return targets[request.host + request.target]
            }
            if let target { return RemoteFetchResponse(status: 302, headers: ["location": target], body: Data()) }
            return RemoteFetchResponse(status: 200, headers: [:], body: Data("png".utf8))
        }
    }

    /// A PR's clip on raw.githubusercontent.com and a GitHub user attachment play in the chat with no
    /// click: the page asks with `auto`, the host fetches each held to GitHub's hosts and the smaller
    /// automatic cap, and a click the person made for something else stays theirs.
    @Test func aPRClipAndAGitHubAttachmentLoadWithNoClickHeldToGitHubAndSpendNoGesture() async throws {
        let pane = try Self.pane()
        let clip = "https://raw.githubusercontent.com/manaflow-ai/cmux/pr-media/74162/\(UUID().uuidString).mp4"
        let attachment = "https://github.com/user-attachments/assets/\(UUID().uuidString.lowercased())"
        pane.model.transport.gestures.record(click: true)
        for source in [clip, attachment] {
            let reply = await Self.ask(pane, "media.load", ["src": source, "auto": true])
            #expect(Self.src(reply)?.hasPrefix("cmux-agent://pane/__media/") == true, "\(source): \(reply)")
        }
        #expect(pane.media.all == [URL(string: clip)!, URL(string: attachment)!])
        #expect(pane.media.hosts == [["raw.githubusercontent.com"], AgentPaneSafeFetch.clickFreeMediaHops(attachment)])
        #expect(AgentPaneSafeFetch.clickFreeMediaHops(attachment)?.contains("github-production-user-asset-6210df.s3.amazonaws.com") == true)
        #expect(pane.model.transport.gestures.consume(), "a click-free video spent the pending click")
        // The page learns the sources from the policy.
        let inspect = await Self.ask(pane, "link.inspect", ["paths": [String](), "urls": [String]()])
        let policy = (inspect["value"] as? [String: Any])?["policy"] as? [String: Any]
        #expect(policy?["clickFreeMediaSources"] as? [String] == [
            "https://raw.githubusercontent.com/", "https://github.com/user-attachments/assets/",
        ])
        // `auto` is a boolean or absent.
        #expect(AgentPaneReplyRequest(method: "media.load", params: ["src": clip, "auto": "yes"]) == nil)
        #expect(AgentPaneReplyRequest(method: "media.load", params: ["src": clip, "auto": true]) == .loadMedia(clip, auto: true))
        #expect(pane.effects.seen.isEmpty, "\(pane.effects.seen)")
    }

    /// Any other site, a lookalike, another github.com path or an odd spelling makes no request
    /// until the person's click, and an automatic ask spends no click; the click then fetches it
    /// with no host limit.
    @Test func aVideoFromAnyOtherSiteOrALookalikeIsNotFetchedUntilAClick() async throws {
        let pane = try Self.pane()
        let sources = [
            Self.web("mp4"),
            // github.com stays behind the click: a release asset's download count shows its owner each fetch.
            "https://github.com/attacker/repo/releases/download/v1/clip.mp4",
            "https://github.com/user-attachments/assets/../../attacker/repo/releases/download/v1/a.mp4",
            "https://github.com/user-attachments/assets/%2e%2e%2fattacker",
            "https://github.com/user-attachments/assets/0f4c8a2e-1b7d-4e5a-9c3f-2d6b8e1a7c90?download=1",
            "https://github.com/user-attachments/assets/0f4c8a2e-1b7d-4e5a-9c3f-2d6b8e1a7c90#x",
            "https://github.com/user-attachments/assets/", "https://GITHUB.com/user-attachments/assets/0f4c8a2e1b7d",
            "https://raw.githubusercontent.com.evil.example/a.mp4", "https://evilraw.githubusercontent.com/a.mp4",
            "https://raw.githubusercontent.com:8443/a.mp4", "https://raw.githubusercontent.com:443/a.mp4",
            "https://RAW.githubusercontent.com/a.mp4", "https://raw.githubusercontent.com/",
            "https://objects.githubusercontent.com/a.mp4", "https://media.githubusercontent.com/media/o/r/main/a.mp4",
            "https://evil.example/raw.githubusercontent.com/a.mp4", "https://evil.example/?u=https://raw.githubusercontent.com/a.mp4",
        ]
        for source in sources {
            pane.model.transport.gestures.record(click: true)
            let auto = await Self.ask(pane, "media.load", ["src": source, "auto": true])
            #expect(Self.errorCode(auto) != nil, "\(source): \(auto)")
            #expect(pane.media.all.isEmpty, "\(source) was fetched with no click")
            #expect(pane.model.transport.gestures.consume(), "\(source) spent the pending click")
            #expect(AgentPaneSafeFetch.clickFreeMediaHops(source) == nil, "\(source)")
        }
        let clicked = await Self.ask(pane, "media.load", ["src": sources[0]], click: true)
        #expect(Self.src(clicked)?.hasPrefix("cmux-agent://pane/__media/") == true, "\(clicked)")
        #expect(pane.media.all == [URL(string: sources[0])!])
        #expect(pane.media.hosts == [nil])
        #expect(pane.effects.seen.isEmpty, "\(pane.effects.seen)")
    }

    /// Under `never` a PR clip is refused even with `auto`; under `always` any site loads by itself,
    /// not held to GitHub.
    @Test func underNeverAPRClipIsRefusedAndUnderAlwaysAnySiteLoads() async throws {
        let clip = "https://raw.githubusercontent.com/o/r/main/\(UUID().uuidString).mp4"
        let never = try Self.pane(setting: AgentPaneReplySetting(outsideRoots: .open, remoteImages: .never))
        #expect(Self.errorCode(await Self.ask(never, "media.load", ["src": clip, "auto": true])) == AgentPaneReplyError.mediaRefused.rawValue)
        #expect(never.media.all.isEmpty)
        let always = try Self.pane(setting: AgentPaneReplySetting(outsideRoots: .open, remoteImages: .always))
        let other = Self.web("mp4")
        #expect(Self.src(await Self.ask(always, "media.load", ["src": other, "auto": true])) != nil)
        #expect(always.media.hosts == [nil])
    }

    /// The agent pane's host follows the one rule the Chief pane follows too (CmuxEgress `WebMedia`,
    /// schemas/web-media/policy.json, WebMediaPolicyTests): the same caps, sources and container sniff, and it
    /// serves exactly the extensions that rule names.
    @Test func theHostFollowsTheSharedWebMediaRule() {
        #expect(AgentPaneSafeFetch.clickFreeMediaSources == WebMedia.clickFreeSources)
        #expect(AgentPaneSafeFetch.maximumAutoMediaBytes == WebMedia.autoMaximumBytes)
        #expect(AgentPaneSafeFetch.maximumMediaBytes == WebMedia.maximumBytes)
        #expect(Set(AgentPaneMediaGrants.types.keys) == Set(WebMedia.videoExtensions + WebMedia.audioExtensions))
        let clip = "https://raw.githubusercontent.com/manaflow-ai/cmux/pr-media/74162/before-after.mp4"
        #expect(AgentPaneSafeFetch.clickFreeMediaHops(clip) == WebMedia.clickFreeHops(clip))
    }

    /// A load with no click is capped at ``AgentPaneSafeFetch/maximumAutoMediaBytes`` (a larger file
    /// waits for Load), held to its hosts; a click's fetch keeps the full media cap.
    @Test func aClickFreeMediaFetchIsCappedBelowAClicksAndNeverLeavesItsHosts() async throws {
        #expect(AgentPaneSafeFetch.media.withinMaximumBytes == AgentPaneSafeFetch.maximumAutoMediaBytes)
        #expect(AgentPaneSafeFetch.maximumAutoMediaBytes < AgentPaneSafeFetch.maximumMediaBytes)
        let transport = Hops()
        var fetch = AgentPaneSafeFetch.media
        fetch.guarded.resolver = PublicResolver()
        fetch.guarded.transport = transport
        fetch.withinMaximumBytes = 2
        let url = URL(string: "https://raw.githubusercontent.com/o/r/main/big.mp4")!
        #expect(await fetch.fetch(url, within: ["raw.githubusercontent.com"]) == .failure(.imageTooLarge))
        #expect(await fetch.fetch(url) == .success(Data("png".utf8)))
        // A user attachment's redirect to GitHub's asset store is followed; one off the list is not.
        let attachment = "https://github.com/user-attachments/assets/0f4c8a2e-1b7d-4e5a-9c3f-2d6b8e1a7c90"
        let hops = try #require(AgentPaneSafeFetch.clickFreeMediaHops(attachment))
        fetch.withinMaximumBytes = nil
        transport.redirects = [
            "github.com/user-attachments/assets/0f4c8a2e-1b7d-4e5a-9c3f-2d6b8e1a7c90":
                "https://github-production-user-asset-6210df.s3.amazonaws.com/1/a.mp4?X-Amz-Signature=x",
        ]
        #expect(await fetch.fetch(URL(string: attachment)!, within: hops) == .success(Data("png".utf8)))
        transport.redirects = ["github.com/user-attachments/assets/0f4c8a2e-1b7d-4e5a-9c3f-2d6b8e1a7c90": "https://tracker.example/a.mp4"]
        #expect(await fetch.fetch(URL(string: attachment)!, within: hops) == .failure(.imageRefused))
        #expect(!transport.hosts.contains("tracker.example"))
    }

    /// A screen recording on the Desktop (or in /tmp) named in a chat is placed as `media.load`
    /// reads it, with the image roots, so it plays inline as a screenshot there shows; before, it
    /// was `outside` and the page never asked for it.
    /// Holds every fetch until `open()`, and counts them.
    private nonisolated final class HeldFetches: AgentPaneImageFetching, @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private var waiting: [CheckedContinuation<Void, Never>] = []
        private var opened = false
        let body: Data
        init(body: Data) { self.body = body }
        var started: Int { lock.withLock { count } }
        func open() {
            let resumed = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                opened = true
                defer { waiting = [] }
                return waiting
            }
            for each in resumed { each.resume() }
        }
        private func hold() async {
            await withCheckedContinuation { (next: CheckedContinuation<Void, Never>) in
                let now = lock.withLock { () -> Bool in
                    count += 1
                    if opened { return true }
                    waiting.append(next)
                    return false
                }
                if now { next.resume() }
            }
        }
        func fetch(_ url: URL) async -> Result<Data, AgentPaneReplyError> { await hold(); return .success(body) }
        func fetch(_ url: URL, within hosts: Set<String>) async -> Result<Data, AgentPaneReplyError> {
            await hold()
            return .success(body)
        }
    }

    /// The same PR clip named twice on screen (in a sentence and alone on its line, or in two
    /// panes) asks twice at once: it downloads once, and both play the one copy.
    @Test func aClipAskedTwiceAtOnceDownloadsOnce() async throws {
        let pane = try Self.pane()
        let held = HeldFetches(body: Self.mp4)
        pane.model.replyLinks.mediaFetcher = held
        let clip = "https://raw.githubusercontent.com/manaflow-ai/cmux/pr-media/74162/\(UUID().uuidString).mp4"
        let first = Task { @MainActor in Self.src(await Self.ask(pane, "media.load", ["src": clip, "auto": true])) }
        let second = Task { @MainActor in Self.src(await Self.ask(pane, "media.load", ["src": clip, "auto": true])) }
        // The first download is held open while the second ask reaches the host (a second download
        // would start in these turns); a passing run never depends on how many it takes.
        let waitDeadline278 = ContinuousClock.now + .seconds(60)
        while held.started == 0, ContinuousClock.now < waitDeadline278 { await Task.yield() }
        if held.started == 0 { Issue.record("timed out after 60 s waiting for: held.started == 0") }
        for _ in 0..<50 { await Task.yield() }
        held.open()
        let played = [await first.value, await second.value]
        #expect(held.started == 1)
        #expect(played[0] != nil && played[0] == played[1], "\(played)")
    }

    @Test func aRecordingOnTheDesktopNamedInAChatIsPlacedWhereItPlays() async throws {
        let pane = try Self.pane()
        let home = pane.project.deletingLastPathComponent().appendingPathComponent("home", isDirectory: true)
        let desktop = home.appendingPathComponent("Desktop", isDirectory: true)
        try FileManager.default.createDirectory(at: desktop, withIntermediateDirectories: true)
        pane.model.replyLinks.home = home.path
        let clip = desktop.appendingPathComponent("CleanShot 2026-12-04 at 4.48.49 PM.mp4")
        try Self.mp4.write(to: clip)
        let notes = desktop.appendingPathComponent("notes.txt")
        try Data("x".utf8).write(to: notes)
        let reply = await Self.ask(pane, "link.inspect", ["paths": [clip.path, notes.path], "urls": [String]()])
        let paths = ((reply["value"] as? [String: Any])?["paths"] as? [String: Any]) ?? [:]
        let places = paths.compactMapValues { ($0 as? [String: Any])?["place"] as? String }
        // A video is a root by the image roots; any other file there stays outside.
        #expect(places == [clip.path: "root", notes.path: "outside"], "\(places)")
        #expect(pane.effects.seen.isEmpty, "\(pane.effects.seen)")
        // Reveal and a drag agree with that place: the recording is handed out, the text file is not.
        #expect(AgentPaneImageCopies.shownFile(clip.path, in: pane.model)?.lastPathComponent == clip.lastPathComponent)
        #expect(AgentPaneImageCopies.draggedFile(clip.path, in: pane.model) != nil)
        #expect(AgentPaneImageCopies.shownFile(notes.path, in: pane.model) == nil)
    }
}
