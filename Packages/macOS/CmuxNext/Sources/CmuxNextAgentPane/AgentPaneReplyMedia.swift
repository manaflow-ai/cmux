import CmuxEgress
import CmuxNextCompat
import CmuxNextPages
import CmuxNextSettings
import Foundation

/// Local video and audio files the pane may play. The page's CSP loads media only from the pane's
/// own origin, so a checked file gets an unguessable `cmux-agent://pane/__media/<token>.<ext>` URL
/// that ``AgentPaneSchemeHandler`` serves in byte ranges. The page never names a file itself: it
/// asks `media.load` with the path from the reply, and the host checks it like a reply image.
/// Web media (an https link: a GitHub user attachment, a CI artifact) follows the reply image
/// setting and network rules; bytes that are video or audio (``sniff(_:)``) are kept as a private
/// copy in its process-owned cache and played like a file.
final class AgentPaneMediaGrants {
    static let shared = AgentPaneMediaGrants()

    /// The extensions the pane plays, with the type each is served as.
    nonisolated static let types: [String: String] = [
        "mp4": "video/mp4", "m4v": "video/x-m4v", "mov": "video/quicktime", "webm": "video/webm",
        "mp3": "audio/mpeg", "m4a": "audio/mp4", "aac": "audio/aac", "wav": "audio/wav", "flac": "audio/flac",
    ]
    static let pathPrefix = "/__media/"

    private let cache: AgentPaneMediaCache

    init(cache: AgentPaneMediaCache = AgentPaneMediaCache(root: FileManager.default.temporaryDirectory.appending(path: "cmux-agent-media", directoryHint: .isDirectory))) {
        self.cache = cache
    }

    private var files: [String: URL] = [:]
    private var tokens: [URL: String] = [:]
    /// The videos of chats on other machines each token plays, read there in ranges.
    private var remotes: [String: AgentPaneRemoteMedia] = [:]
    /// The URL each web link already plays by.
    private var links: [URL: String] = [:]

    /// The URL a web link already plays by, if it was fetched.
    func fetched(_ link: URL) -> String? {
        links[link]
    }

    /// Web fetches running now, by link and by whether each is held to click-free hops: the same
    /// clip named twice in a reply, in several replies or in two panes downloads once.
    private var running: [String: Task<Result<String, AgentPaneReplyError>, Never>] = [:]

    /// The answer of the fetch of `link` already running with the same hold, else of `fetch`.
    func once(
        _ link: URL, held: Bool, _ fetch: @escaping @MainActor @Sendable () async -> Result<String, AgentPaneReplyError>
    ) async -> Result<String, AgentPaneReplyError> {
        let key = (held ? "held " : "any ") + link.absoluteString
        if let task = running[key] { return await task.value }
        let task = Task { await fetch() }
        running[key] = task
        let result = await task.value
        running[key] = nil
        return result
    }

    /// Grants the copy of web `link` at `file`.
    func grant(_ file: URL, for link: URL) -> String {
        let src = grant(file)
        links[link] = src
        return src
    }

    /// The URL the page plays `remote` (a video of a chat on another machine) by.
    func grant(_ remote: AgentPaneRemoteMedia) -> String {
        let name = Self.token() + "." + remote.ext
        remotes[name] = remote
        return url(name)
    }

    /// The video of a chat on another machine a media URL names, on either page origin.
    func remote(for url: URL) -> AgentPaneRemoteMedia? {
        name(of: url).flatMap { remotes[$0] }
    }

    private static func token() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    private func url(_ name: String) -> String {
        "\(AgentPaneSource.bundledScheme)://\(AgentPaneSource.bundledHost)\(Self.pathPrefix)\(name)"
    }

    /// The URL the page plays `file` (canonical, already checked) by; the same file keeps its URL.
    func grant(_ file: URL) -> String {
        let name: String
        if let known = tokens[file] {
            name = known
        } else {
            name = Self.token() + "." + file.pathExtension.lowercased()
            files[name] = file
            tokens[file] = name
        }
        return url(name)
    }

    /// The media type `data` really is (by its first bytes, not the link), as an extension from
    /// ``types``; nil for anything that is not video or audio.
    nonisolated static func sniff(_ data: Data) -> String? { WebMedia.container(data) }

    /// Writes a private copy off the main actor, protected from other processes' orphan sweeps.
    func store(_ data: Data, ext: String) async -> URL? {
        await cache.store(data, ext: ext)
    }

    /// The origin of the agent page on the shared page host (`cmux-page://cmux.agent`), where
    /// ``AgentPageMediaResource`` serves the same grants.
    static let pageOrigin = "\(PageDescriptor.scheme)://\(PageDescriptor.agent.id)"

    /// The granted file a media URL names, on either page origin (the pane's own or the page
    /// host's), nil for any other URL.
    func file(for url: URL) -> URL? {
        name(of: url).flatMap { files[$0] }
    }

    private var checks: [String: Task<Bool, Never>] = [:]

    /// `file` granted now, with `check` still running: the player's requests are taken at once and
    /// each waits on the check before any byte is read; a failed check revokes the grant.
    func grant(_ file: URL, until check: Task<Bool, Never>) -> String {
        let src = grant(file)
        if let name = tokens[file] { checks[name] = check }
        return src
    }

    /// The check a grant still waits on (``grant(_:until:)``), nil when none.
    func check(for url: URL) -> Task<Bool, Never>? {
        name(of: url).flatMap { checks[$0] }
    }

    /// The check of `file`'s grant finished: kept when it passed, revoked when it failed.
    func settle(_ file: URL, passed: Bool) {
        guard let name = tokens[file] else { return }
        checks[name] = nil
        guard !passed else { return }
        files[name] = nil
        tokens[file] = nil
    }

    /// The token a media URL names, on either page origin.
    private func name(of url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(),
              Self.origins.contains("\(scheme)://\(host)"),
              url.path.hasPrefix(Self.pathPrefix) else { return nil }
        return String(url.path.dropFirst(Self.pathPrefix.count))
    }

    private static let origins: Set<String> = [AgentPaneSource.bundledOrigin, pageOrigin.lowercased()]

    /// `src` (a grant, on the pane's own origin) as the page at `origin` plays it: the same token
    /// under that origin, since the page's CSP plays media only from its own (`media-src 'self'`).
    static func src(_ src: String, on origin: String) -> String {
        let own = AgentPaneSource.bundledOrigin + pathPrefix
        guard origin != AgentPaneSource.bundledOrigin, src.hasPrefix(own) else { return src }
        return origin + pathPrefix + src.dropFirst(own.count)
    }
}

extension AgentPaneModel {
    /// A video or audio file inside the roots (a video also in an attachment's read-only scope), of
    /// any size, as a URL the pane plays; or web media, fetched by the host (``loadWebMedia(_:src:auto:)``).
    /// `auto` is the page's load without a click (web media only).
    func loadReplyMedia(_ src: String, auto: Bool = false) async -> [String: Any] {
        if let url = URL(string: src), let scheme = url.scheme?.lowercased(), scheme != "file" {
            return await loadWebMedia(url, src: src, auto: auto)
        }
        // A chat on another machine never reads this Mac's disk (cx-k21v): its agent names paths
        // there, and a path here with the same spelling is not its file. Its video (one its agent
        // named, or a composer chip's upload there) streams from that machine instead.
        if remoteChat { return await loadRemoteVideo(src) }
        guard !chatIsElsewhere else { return Self.replyFailure(.pathOutsideRoots) }
        // Resolved off the main actor, with whether the file is a regular file (#79960).
        let found = await offMainReplyPaths { paths -> (resolved: AgentPaneReplyPaths.Resolved, attached: Bool, regular: Bool)? in
            let inRoots = paths.resolve(src)
            // An attached video (a screen recording on the Desktop, outside the project) plays inline
            // from the same read-only scope its poster and Quick Look read (``AgentPaneReplyPaths/resolveVideo(_:)``).
            let attached = inRoots?.place == .root ? nil : paths.resolveVideo(src).flatMap { $0.place == .root && !$0.isFolder ? $0 : nil }
            guard let resolved = attached ?? inRoots else { return nil }
            let regular = resolved.place == .root
                && (try? URL(fileURLWithPath: resolved.path).blockingResourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
            return (resolved, attached != nil, regular)
        }
        guard let found else { return Self.replyFailure(.pathInvalid) }
        let (resolved, attached, regular) = found
        switch resolved.place {
        case .root: break
        case .denied: return Self.replyFailure(.pathDenied)
        case .outside: return Self.replyFailure(.pathOutsideRoots)
        case .missing: return Self.replyFailure(.pathInvalid)
        }
        let file = URL(fileURLWithPath: resolved.path)
        // No size cap: the scheme handler serves the player byte ranges, never the whole file.
        guard AgentPaneMediaGrants.types[file.pathExtension.lowercased()] != nil, regular else { return Self.replyFailure(.mediaRefused) }
        // Outside the roots the pane plays a private snapshot (a clone, free on APFS), as Quick Look
        // does, never the path: every range request reopens what it was granted, so a file rewritten
        // or a folder swapped for a link after this check never reaches the player. A reference
        // movie is refused, as Quick Look refuses it: the player would play the media it points at.
        //
        // The page has its URL as soon as the snapshot exists: the reference check (reading the
        // movie's tracks) runs beside the player's first request, and every range of the grant
        // waits on it, so the click's first frame never waits for it in series.
        if attached {
            guard let copy = await videoSnapshot(src), !chatIsElsewhere else { return Self.replyFailure(.mediaRefused) }
            // task-owner: one track read per attached video's load; the grant's ranges wait on it
            let check = Task { await AgentPaneVideoInfo.isSelfContained(copy) }
            let granted = AgentPaneMediaGrants.shared.grant(copy, until: check)
            // task-owner: settles that grant once its check ends; a refused copy is removed
            Task {
                let passed = await check.value
                AgentPaneMediaGrants.shared.settle(copy, passed: passed)
                if !passed { await AgentPaneVideoInfo.discard(copy) }
            }
            return mediaReply(granted)
        }
        return mediaReply(AgentPaneMediaGrants.shared.grant(file))
    }

    /// A remote chat's video (``AgentPaneRemoteMedia``): its path checked on that machine by its
    /// own media reader, as its images are; nothing here is looked up.
    private func loadRemoteVideo(_ src: String) async -> [String: Any] {
        guard let path = AgentPaneReplyPaths.imagePath(src),
              AgentPaneRemoteMedia.extensions.values.contains((path as NSString).pathExtension.lowercased()),
              let read = transport.remoteMediaRange else { return Self.replyFailure(.pathOutsideRoots) }
        guard let media = await AgentPaneRemoteMedia.open(path, read: read) else { return Self.replyFailure(.mediaRefused) }
        // A chat that switched while that machine answered plays nothing of the old one.
        guard remoteChat, transport.remoteMediaRange != nil else { return Self.replyFailure(.mediaRefused) }
        return mediaReply(AgentPaneMediaGrants.shared.grant(media))
    }

    /// The `media.load` answer for grant `src`, on the origin this pane's page is served from.
    private func mediaReply(_ src: String) -> [String: Any] {
        AgentPaneReply.success(["src": AgentPaneMediaGrants.src(src, on: mediaOrigin)])
    }

    /// An https video or audio link, fetched under the reply image setting and network rules; a
    /// link already fetched plays its copy again. Under `click` (the default) a click's load
    /// (`auto` false, a pending gesture, which it spends) fetches any public site up to
    /// ``AgentPaneSafeFetch/maximumMediaBytes``; a click-free source
    /// (``AgentPaneSafeFetch/clickFreeMediaHops(_:)``) loads with no click, held to its hosts and
    /// to ``AgentPaneSafeFetch/maximumAutoMediaBytes``, spending no gesture; anything else waits
    /// for a click. `always` fetches any site; `never` none.
    private func loadWebMedia(_ url: URL, src: String, auto: Bool) async -> [String: Any] {
        guard url.scheme?.lowercased() == "https", AgentPaneSafeFetch.isFetchable(url) else { return Self.replyFailure(.mediaRefused) }
        let grants = AgentPaneMediaGrants.shared
        let setting = replyLinks.settings().remoteImages
        if setting == .never { return Self.replyFailure(.mediaRefused) }
        if let known = grants.fetched(url) { return mediaReply(known) }
        var hops: Set<String>?
        if setting == .click, auto || !transport.gestures.consume() {
            guard let free = AgentPaneSafeFetch.clickFreeMediaHops(src) else { return Self.replyFailure(.gestureRequired) }
            hops = free
        }
        let fetcher = replyLinks.mediaFetcher
        let granted = await grants.once(url, held: hops != nil) {
            let fetched = if let hops { await fetcher.fetch(url, within: hops) } else { await fetcher.fetch(url) }
            switch fetched {
            case .failure(let error):
                return .failure(error)
            case .success(let data):
                guard let ext = AgentPaneMediaGrants.sniff(data), let file = await grants.store(data, ext: ext) else {
                    return .failure(.mediaRefused)
                }
                return .success(grants.grant(file, for: url))
            }
        }
        switch granted {
        case .failure(let error): return Self.replyFailure(error)
        case .success(let src): return mediaReply(src)
        }
    }
}
