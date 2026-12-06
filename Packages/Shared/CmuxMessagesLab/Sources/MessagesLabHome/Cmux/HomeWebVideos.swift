import AppKit
import AVFoundation
import CmuxEgress
import CmuxHomeCore
import CmuxHomeRender
import CryptoKit
import Foundation
import ImageIO
import os
import UniformTypeIdentifiers

/// cmux: videos a Chief chat names: web videos by link (Lawrence, 2026-12-04, of a subagent's PR clip drawn as a bare
/// link: "can we handle videos better"), and video files on this Mac (2026-12-05: "like if the agent sends me a
/// video"). The rule is CmuxEgress's ``WebMedia``, the agent pane's too (schemas/web-media/policy.json):
///
/// - a video file on this Mac (``WebMedia/localVideo(_:home:roots:)``: a movie under the home folder or /tmp, never in
///   a credentials folder, by its real path too) is the person's own: it is read from disk with no click and no
///   request, and plays from where it is; a missing or unreadable one is a card that shows it in Finder;
///
/// - a source that loads with no click (a PR's clip on raw.githubusercontent.com, a GitHub user attachment) is
///   fetched once, held to its hosts and to ``WebMedia/autoMaximumBytes``; its bubble shows its first frame at its
///   real aspect, its length, and plays the local copy on a click (``HomeVideo``, this type is its source);
/// - any other site is a one-line card with the file's name, the site and "Load Video": nothing is fetched until
///   that click (``load(_:)``), which may fetch up to ``WebMedia/maximumBytes``;
/// - bytes that are no video (by their first bytes, ``WebMedia/container(_:)``) never play: the card says
///   "Open in Browser".
///
/// The network is the pane's guarded fetch (``GuardedFetcher``, as link previews use it: https here, every address
/// public, each redirect checked again and, with no click, held to the source's hosts; no cookies, cache or
/// credentials). Decoding (the first frame, the length) happens here in the app, as for any attachment video; the
/// file is never run. Each transcript owns one (HomeProjection). Thread safe: the mapping reads it on the main thread
/// and the stream mapper's queue.
final class HomeWebVideos: Sendable {
    /// Downloads `url` (hops: every host the first request and each redirect may reach; nil: any public host) and
    /// returns its body, at most `maximumBytes` within `timeoutSeconds`; nil when refused or failed.
    typealias Fetch = @Sendable (_ url: URL, _ hops: Set<String>?, _ maximumBytes: Int, _ timeoutSeconds: Int) async -> Data?

    /// The id prefix of a web video's part (`cmux-video:<source>`), not an attachment's hash.
    static let idPrefix = "cmux-video:"
    static func source(_ id: ID) -> String? { id.hasPrefix(idPrefix) ? String(id.dropFirst(idPrefix.count)) : nil }

    // MARK: A video file on this Mac

    /// The folders a local video may be in: home and /tmp, as spelled and as their real paths (`/tmp` is
    /// `/private/tmp`). The agent pane's image roots, less the chat's own folder (the Chief pane has none).
    static let localHome = NSHomeDirectory()
    static let localRoots: [String] = {
        let spelled = [localHome, "/tmp"]
        return spelled + spelled.compactMap(realPath).filter { !spelled.contains($0) }
    }()

    /// Whether `source` names a video file on this Mac that plays with no click, by its spelling.
    static func isLocal(_ source: String) -> Bool {
        WebMedia.localVideo(source, home: localHome, roots: localRoots) != nil
    }

    /// The file `source` names when it is a local video, by its real path (symlinks resolved, checked by the rule
    /// again: a harmless name may point at a secret); nil when it is no local video or nothing is there.
    static func localFile(_ source: String) -> URL? {
        guard let spelled = WebMedia.localVideo(source, home: localHome, roots: localRoots), let real = realPath(spelled),
              WebMedia.localVideo(real, home: realPath(localHome) ?? localHome, roots: localRoots) != nil,
              !WebMedia.isDenied(real, home: localHome) else { return nil }
        return URL(fileURLWithPath: real)
    }

    /// The local path `source` names as spelled (its name and folder on the card); nil for a web source.
    static func localPath(_ source: String) -> String? { WebMedia.localPath(source, home: localHome) }

    /// What a local video's file is now (its real path, size and modification time; "missing" when nothing is
    /// there): an agent records to the same path again, or a recording is still being written when its reply names
    /// it, and a new stamp reads the file again.
    static func stamp(_ source: String) -> String {
        guard let file = localFile(source),
              let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize, let modified = values.contentModificationDate else { return "missing" }
        return "\(file.path)\u{0}\(size)\u{0}\(modified.timeIntervalSinceReferenceDate)"
    }

    /// The first atom of a QuickTime movie that does not begin with `ftyp` (an older or camera `.mov`), which
    /// AVFoundation reads; ``describe(_:key:bytes:ext:poster:)`` then decides whether it has a picture.
    static func leadingMovieAtom(_ head: Data) -> Bool {
        let bytes = [UInt8](head.prefix(8))
        guard bytes.count == 8, let atom = String(bytes: bytes[4 ..< 8], encoding: .ascii) else { return false }
        return ["moov", "mdat", "wide", "free", "skip", "pnot"].contains(atom)
    }

    private static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    struct Ready: Sendable, Equatable {
        /// Its playback key (``attachmentRef(for:)``'s hash) and poster's name: the source's, and for a local file
        /// also its ``stamp(_:)``, so a file recorded again shows its own poster and plays its own frames.
        var key: String
        var file: URL
        var poster: URL
        var width: Int
        var height: Int
        var duration: Double?
        var bytes: Int
        /// The container its bytes are (mp4, mov), for its name.
        var ext: String
    }

    enum State: Sendable, Equatable {
        /// Not asked for: a site that needs the click, before it.
        case idle
        case loading
        /// A load with no click was refused (too large, not reachable without a sign-in): it waits for the click.
        case needsClick
        /// No video came: the card opens the link in the browser.
        case failed
        case ready(Ready)
    }

    private struct Locked: Sendable {
        var states: [String: State] = [:]
        var tasks: [String: Task<Void, Never>] = [:]
        /// Loads with no click waiting for a slot (``autoSlots``), oldest first, and how many run.
        var waiting: [String] = []
        var running = 0
        /// Each local video's ``stamp(_:)`` when it was last read.
        var stamps: [String: String] = [:]
        var fetch: Fetch?
        var onChange: (@MainActor @Sendable (String) -> Void)?
    }

    private let directory: URL
    // Lock carve-out: the mapping's lookup is synchronous (main thread and the stream mapper); short critical
    // sections over small collections, never held across work.
    private let locked: OSAllocatedUnfairLock<Locked>

    /// - Parameter fetch: the network; the default is ``guarded()``, tests pass a fake; nil fetches nothing (every
    ///   video waits for its click, which then opens the link in the browser).
    init(directory: URL = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-home-web-videos", isDirectory: true),
         fetch: Fetch? = HomeWebVideos.guarded()) {
        self.directory = directory
        locked = OSAllocatedUnfairLock(initialState: Locked(fetch: fetch))
    }

    /// Called on the main actor with a source whose state changed (its rows draw again).
    var onChange: (@MainActor @Sendable (String) -> Void)? {
        get { locked.withLock { $0.onChange } }
        set { locked.withLock { $0.onChange = newValue } }
    }

    /// The pane's guarded fetch (``GuardedFetcher``, link previews' guard): a session of its own per load, with the
    /// load's timeout, ended when it answers. A response that is not 2xx, a hop off `hops`, a private address or more
    /// than the cap fails it.
    static func guarded() -> Fetch {
        { url, hops, maximumBytes, timeoutSeconds in
            await withCheckedContinuation { done in
                let fetcher = GuardedFetcher()
                fetcher.timeout = TimeInterval(timeoutSeconds)
                fetcher.get(url, limit: maximumBytes, html: false, hosts: hops, accept: "video/*,audio/*;q=0.9,*/*;q=0.5") { result in
                    fetcher.finish()
                    done.resume(returning: try? result.get().data)
                }
            }
        }
    }

    /// At most this many loads with no click run at once (a transcript of many PR clips loads them two by two).
    static let autoSlots = 2

    func state(_ source: String) -> State {
        // A WebM file is never fetched here: this Mac's player cannot decode it, so its card opens the browser.
        // (A local WebM file is no local video: ``WebMedia/localVideoExtensions``.)
        if Self.unplayable(source) { return .failed }
        return locked.withLock { $0.states[source] ?? .idle }
    }

    static func unplayable(_ source: String) -> Bool {
        (WebMedia.webURL(source).map { ($0.path(percentEncoded: false) as NSString).pathExtension.lowercased() }) == "webm"
    }

    /// The pane closed: loads with no click that have not begun never will (one under way ends by its timeout).
    func stop() {
        locked.withLock { s in
            for source in s.waiting { s.states[source] = .idle }
            s.waiting = []
            s.onChange = nil
        }
    }

    // MARK: The part a link shows as

    /// The part for the web video `source`: its bubble once ready, else its card. A source that loads with no click
    /// starts loading here (once). Always one part, whatever the state, so a message's rows never depend on it.
    /// `starts`: false for a running reply, whose link may still grow; it shows what is loaded and starts nothing.
    func attachment(for source: String, starts: Bool = true) -> Attachment {
        // A local file costs no request, so it loads even while its reply still streams.
        Self.attachment(for: source, state: starts || Self.isLocal(source) ? startIfClickFree(source) : state(source))
    }

    /// The part for `source` in `state` (``idle``: a mapping with no store, as HomeDiff's).
    static func attachment(for source: String, state: State = .idle) -> Attachment {
        let url = URL(string: source)
        let last = localPath(source).map { ($0 as NSString).lastPathComponent } ?? url?.lastPathComponent ?? ""
        let name = last.isEmpty || last == "/" ? (url.flatMap(Self.host) ?? source) : last
        let id = idPrefix + source
        let mime = mimeType(name)
        switch state {
        case .ready(let r):
            // A name with no extension (a GitHub attachment's id) takes its bytes' (Save As, Open With).
            let named = (name as NSString).pathExtension.isEmpty ? name + "." + r.ext : name
            return Attachment(id: id, kind: "video", fileName: named, mimeType: mime, byteSize: r.bytes, asset: nil,
                              poster: r.poster.absoluteString, width: r.width, height: r.height, durationSeconds: r.duration,
                              transfer: .done)
        case .loading, .idle, .needsClick, .failed:
            let transfer: Attachment.Transfer = state == .failed ? .failed : state == .loading ? .downloading(0) : .done
            return Attachment(id: id, kind: "file", fileName: name, mimeType: mime, byteSize: 0, asset: nil, poster: nil,
                              width: nil, height: nil, durationSeconds: nil, transfer: transfer)
        }
    }

    /// The card's second line for a web video's card ("media.example.com · Load Video"); nil for any other part.
    static func detail(_ a: Attachment) -> String? {
        guard let source = source(a.id) else { return nil }
        if let path = localPath(source) {
            // A file on this Mac: its folder, and Show in Finder once it cannot play (it loads by itself until then).
            let folder = ((path as NSString).deletingLastPathComponent as NSString).abbreviatingWithTildeInPath
            let action = a.transfer == .failed ? CmuxStrings.webVideoShowInFinder : CmuxStrings.webVideoLoading
            return folder + " \u{00B7} " + action
        }
        let site = URL(string: source).flatMap(host) ?? source
        let action: String = switch a.transfer {
        case .downloading: CmuxStrings.webVideoLoading
        case .failed: CmuxStrings.webVideoOpenInBrowser
        case .done, .uploading: CmuxStrings.webVideoLoad
        }
        return site + " \u{00B7} " + action
    }

    static func host(_ url: URL) -> String? { url.host(percentEncoded: false)?.lowercased() }

    private static func mimeType(_ name: String) -> String {
        UTType(filenameExtension: (name as NSString).pathExtension)?.preferredMIMEType.flatMap { $0.hasPrefix("video/") ? $0 : nil } ?? "video/mp4"
    }

    // MARK: Loading

    /// The person's click on the card: loads `source` from any https site (the host's guarded fetch checks it),
    /// up to the click's cap. A card that already failed does nothing here (it opens in the browser).
    func load(_ source: String) { start(source, click: true) }

    /// Loads `source` now (`click`: as the person's click; else only a source that loads with no click) and returns
    /// once it is ready, failed or waits for the click.
    func prepare(_ source: String, click: Bool = false) async {
        if click { start(source, click: true) } else { _ = startIfClickFree(source) }
        while state(source) == .loading {
            guard let task = locked.withLock({ $0.tasks[source] ?? $0.tasks.values.first }) else { break }
            await task.value
        }
    }

    /// Returns once every load started so far, and every one waiting for a slot, has ended.
    func settle() async {
        while let task = locked.withLock({ $0.tasks.values.first }) { await task.value }
    }

    private func startIfClickFree(_ source: String) -> State {
        if Self.isLocal(source) {
            // A file that changed since it was read (recorded again, written to the end, put back) is read again.
            let now = Self.stamp(source)
            let begin: Bool = locked.withLock { s in
                let state = s.states[source] ?? .idle
                if state == .loading || state == .idle { return state == .idle }
                guard s.stamps[source] != now else { return false }
                s.states[source] = .idle
                return true
            }
            if begin { start(source, click: false) }
            return self.state(source)
        }
        let state = self.state(source)
        guard state == .idle,
              Self.isLocal(source) || (WebMedia.clickFreeHops(source) != nil && locked.withLock({ $0.fetch != nil })) else { return state }
        start(source, click: false)
        return self.state(source)
    }

    private func start(_ source: String, click: Bool) {
        guard !Self.unplayable(source) else { return }
        let local = Self.isLocal(source)
        // `.some(fetch)`: run now (a local file's fetch may be nil: it reads the disk); nil: nothing to run yet.
        let begin: Fetch?? = locked.withLock { s in
            let state = s.states[source] ?? .idle
            guard state == .idle || (click && state == .needsClick) else { return nil }
            guard local || s.fetch != nil else {
                // No network here: the click opens the link instead.
                if click { s.states[source] = .failed }
                return nil
            }
            s.states[source] = .loading
            // A local file makes no request: it takes no slot and never waits for one.
            if local { return .some(s.fetch) }
            // A load with no click waits for a slot; a click never waits.
            if !click, s.running >= Self.autoSlots {
                s.waiting.append(source)
                return nil
            }
            s.running += 1
            return .some(s.fetch)
        }
        guard case .some(let fetch) = begin else {
            notify(source)
            return
        }
        run(source, click: click, slot: !local, fetch: fetch)
    }

    private func run(_ source: String, click: Bool, slot: Bool, fetch: Fetch?) {
        // task-owner: one load per source; it ends when the video is ready or refused, and this store keeps it
        // (``settle()``) until then.
        let task = Task.detached(priority: .utility) { [self] in
            let next = await self.fetchAndPrepare(source, click: click, fetch: fetch)
            let after: (source: String, fetch: Fetch?)? = locked.withLock { s in
                s.states[source] = next
                s.tasks.removeValue(forKey: source)
                guard slot else { return nil }
                s.running -= 1
                guard !s.waiting.isEmpty else { return nil }
                s.running += 1
                return (s.waiting.removeFirst(), s.fetch)
            }
            notify(source)
            if let after { run(after.source, click: false, slot: true, fetch: after.fetch) }
        }
        locked.withLock { s in
            // The load may have ended already (a refusing fetch): keep no finished task.
            if s.states[source] == .loading { s.tasks[source] = task }
        }
        notify(source)
    }

    private func notify(_ source: String) {
        guard let onChange = locked.withLock({ $0.onChange }) else { return }
        // task-owner: one main-actor hop per change; the pane redraws the rows that show `source`.
        Task { @MainActor in onChange(source) }
    }

    private func fetchAndPrepare(_ source: String, click: Bool, fetch: Fetch?) async -> State {
        if Self.isLocal(source) { return await prepareLocal(source) }
        guard let url = WebMedia.webURL(source), let fetch else { return .failed }
        // The same address loaded before (another chat, an earlier open): its copy and first frame, no request.
        let name = Self.name(source)
        let poster = directory.appendingPathComponent(name + "-poster.png")
        for ext in WebMedia.videoExtensions {
            let file = directory.appendingPathComponent(name).appendingPathExtension(ext)
            guard let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else { continue }
            if let ready = await Self.describe(file, key: name, bytes: size, ext: ext, poster: poster) { return .ready(ready) }
        }
        let hops = click ? nil : WebMedia.clickFreeHops(source)
        let data = await fetch(url, hops, click ? WebMedia.maximumBytes : WebMedia.autoMaximumBytes,
                               click ? WebMedia.timeoutSeconds : WebMedia.autoTimeoutSeconds)
        guard let data else { return click ? .failed : .needsClick }
        // The bytes decide what it is, never the link's name or the server's word: only video plays.
        guard let ext = WebMedia.container(data), WebMedia.videoExtensions.contains(ext), ext != "webm" else { return .failed }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appendingPathComponent(name).appendingPathExtension(ext)
            try data.write(to: file, options: [.atomic])
            guard let ready = await Self.describe(file, key: name, bytes: data.count, ext: ext, poster: poster)
            else {
                try? FileManager.default.removeItem(at: file)
                return .failed
            }
            return .ready(ready)
        } catch {
            return .failed
        }
    }

    /// A video file on this Mac: read where it is (no copy), only when its first bytes are a movie this Mac plays.
    private func prepareLocal(_ source: String) async -> State {
        let stamp = Self.stamp(source)
        locked.withLock { $0.stamps[source] = stamp }
        guard let file = Self.localFile(source),
              let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), values.isRegularFile == true,
              let size = values.fileSize, size > 0, let handle = try? FileHandle(forReadingFrom: file) else { return .failed }
        let head = (try? handle.read(upToCount: 12)) ?? Data()
        try? handle.close()
        let named = file.pathExtension.lowercased()
        guard let ext = WebMedia.container(head) ?? (Self.leadingMovieAtom(head) ? named : nil),
              WebMedia.localVideoExtensions.contains(ext),
              (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)) != nil else { return .failed }
        let key = Self.name(source + "\u{0}" + stamp)
        guard let ready = await Self.describe(file, key: key, bytes: size, ext: ext,
                                              poster: directory.appendingPathComponent(key + "-poster.png")) else { return .failed }
        return .ready(ready)
    }

    private static func name(_ source: String) -> String {
        "web-" + SHA256.hash(data: Data(source.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// The video's first frame (written to `poster`), its shown size and its length; nil when it has no picture
    /// this Mac can decode.
    private static func describe(_ file: URL, key: String, bytes: Int, ext: String, poster: URL) async -> Ready? {
        let asset = AVURLAsset(url: file)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let loaded = try? await track.load(.naturalSize, .preferredTransform) else { return nil }
        let shown = loaded.0.applying(loaded.1)
        let width = CrashGuard.int(abs(shown.width).rounded()), height = CrashGuard.int(abs(shown.height).rounded())
        guard width > 0, height > 0 else { return nil }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 10)
        generator.maximumSize = CGSize(width: 1280, height: 1280)
        guard let frame = try? await generator.image(at: .zero).image,
              let dest = CGImageDestinationCreateWithURL(poster as CFURL, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, frame, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        let seconds = (try? await asset.load(.duration)).map(CMTimeGetSeconds)
        return Ready(key: key, file: file, poster: poster, width: width, height: height,
                     duration: seconds.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }, bytes: bytes, ext: ext)
    }

    // MARK: The length on the bubble

    /// A length as the agent pane shows it: `m:ss`, `h:mm:ss` from an hour; nil when unknown.
    static func length(_ seconds: Double) -> String? {
        guard seconds.isFinite, seconds > 0 else { return nil }
        let total = max(1, CrashGuard.int(seconds.rounded()))
        let h = total / 3600, m = total % 3600 / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    /// The length in a small dark pill at the bubble's bottom left (row coordinates, y down).
    static func drawLength(_ seconds: Double, _ ctx: CGContext, body: CGRect) {
        guard let text = length(seconds) else { return }
        let font = HomeFonts.system(ofSize: 11, weight: .semibold) // HomeFonts (cx-qpqs)
        let width = (TextDraw.width(text, font: font) + 12).rounded(.up)
        let pill = CGRect(x: body.minX + 8, y: body.maxY - 8 - 18, width: width, height: 18)
        guard pill.maxX < body.maxX - 8, pill.minY > body.minY + 8 else { return }
        UIColor(white: 0, alpha: 0.55).setFill()
        UIBezierPath(roundedRect: pill, cornerRadius: 9).fill()
        TextDraw.line(text, font: font, color: UIColor(white: 1, alpha: 0.95), x: pill.minX + 6, baseline: pill.minY + 13, in: ctx)
    }

    // MARK: Playing (HomeVideo)

    /// The playback reference of a ready web video's bubble (``HomeVideo`` plays and sizes by it).
    func attachmentRef(for a: Attachment) -> AttachmentRef? {
        guard let source = Self.source(a.id), case .ready(let r) = state(source) else { return nil }
        return AttachmentRef(hash: r.key, name: a.fileName, mimeType: a.mimeType, byteCount: r.bytes,
                             width: r.width, height: r.height, durationMs: r.duration.map { CrashGuard.int(($0 * 1000).rounded()) })
    }

    /// The local copy of a ready web video (its file, for Open With and Save As too).
    func file(_ source: String) -> URL? {
        if case .ready(let r) = state(source) { return r.file }
        return nil
    }
}

/// The player (``HomeVideo``) reads a ready web video's local copy, as it reads an attachment's; only this method is
/// the protocol's (main actor): the store stays usable from the mapping's queues.
extension HomeWebVideos: HomeVideoSource {
    nonisolated func originalURL(for ref: AttachmentRef) async throws -> URL {
        let file = locked.withLock { s in
            s.states.lazy.compactMap { source, state -> URL? in
                guard case .ready(let r) = state, r.key == ref.hash else { return nil }
                return r.file
            }.first
        }
        guard let file else { throw URLError(.fileDoesNotExist) }
        return file
    }
}
