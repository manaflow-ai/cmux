public import AppKit
public import CmuxNextSettings
public import Foundation
public import CmuxNextWakeups
import CmuxNextCompat

/// What cmux already knows about a web page a reply links to: its site's favicon (PNG) and the
/// page's title, from the user's own browsing. Never fetched for a chip (D4).
public nonisolated struct AgentPaneReplySite: Equatable, Sendable {
    public var iconPNG: Data?
    public var title: String?

    public init(iconPNG: Data? = nil, title: String? = nil) {
        self.iconPNG = iconPNG
        self.title = title
    }

    /// Encodes a favicon already held by the host, without fetching another image.
    @MainActor public static func png(_ image: NSImage) -> Data? {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        return NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:])
    }
}

/// Favicon PNGs, each `NSImage` encoded once. The favicon loader hands back the same image for a
/// cached icon, and every reply chip of that site asked for it again on the main actor (one PNG
/// encode per link per request). Images are held weakly, so an icon the loader drops frees its
/// PNG too. The App owns one per pane's reply links (AgentReplySites).
@MainActor public final class AgentPaneFaviconPNGs {
    private let encoded = NSMapTable<NSImage, NSData>.weakToStrongObjects()

    public init() {}

    public func png(_ image: NSImage) -> Data? {
        if let cached = encoded.object(forKey: image) { return cached as Data }
        guard let data = AgentPaneReplySite.png(image) else { return nil }
        encoded.setObject(data as NSData, forKey: image)
        return data
    }
}

/// The App's side of the reply link requests (``AgentPaneReplyRequest``): the settings, the
/// favicon and title lookup, the outside-root confirmation sheet, and the effects. Each has a safe
/// default, so a host that wires nothing shows globes and plain text and opens nothing outside.
@MainActor public final class AgentPaneReplyLinks {
    /// `agentPane.links.outsideRoots` and `agentPane.images.remote`, read on every request.
    public var settings: @MainActor () -> AgentPaneReplySetting = { .fallback }
    /// The site of each URL (key: the URL as the page sent it), from cmux's own caches.
    public var sites: @MainActor ([URL]) -> [URL: AgentPaneReplySite] = { _ in [:] }
    /// Asks the user to open a file outside the project (the view's native sheet).
    public var confirmOutside: (@MainActor (_ path: String, _ answer: @escaping @MainActor (Bool) -> Void) -> Void)?
    /// Shows a folder (in Finder: nothing in it runs).
    public var revealFolder: @MainActor (URL) -> Void = { NSWorkspace.shared.revealInBackground([$0]) }
    /// Selects a file in Finder (the image viewer's Show in Finder).
    public var revealFile: @MainActor (URL) -> Void = { NSWorkspace.shared.revealInBackground([$0]) }
    /// The context menu's Copy Image: replaces the general pasteboard's contents with the item
    /// (``AgentPaneImageCopies/pasteboardItem(_:data:)``); tests record it instead.
    public var copyItem: @MainActor (NSPasteboardItem) -> Bool = { AgentPaneImageCopies.writeGeneral($0) }
    /// The composer's Copy and Cut (`composer.copy`): replaces the general pasteboard's contents
    /// with the items, in order; tests record them instead.
    public var copyItems: @MainActor ([NSPasteboardItem]) -> Bool = { AgentPaneImageCopies.writeGeneral($0) }
    /// The app's file lane for bounded local clipboard staging.
    public var copyWork: BackgroundWork?
    let composerStaging = AgentPaneComposerStaging()
    var composerCopyRevision = UUID()
    /// Save Image As…: asks where to save the file under the name (the system save panel).
    public var saveFile: @MainActor (_ file: URL, _ name: String) -> Void = { AgentPaneImageCopies.askToSave($0, name: $1) }
    /// A path menu's Save As…: the save panel, whose answer copies `file` only while `allowed()`
    /// holds (the chat is still on this Mac when the person picks a place).
    public var savePathFile: @MainActor (_ file: URL, _ name: String, _ allowed: @escaping @MainActor () -> Bool) -> Void = {
        AgentPaneImageCopies.askToSave($0, name: $1, allowed: $2)
    }
    /// Reads a local reply image off the main actor (``AgentPaneReplyImages/local(_:)``); tests
    /// stand in for it.
    public var readLocalImage: @Sendable (_ path: String) async -> Result<String, AgentPaneReplyError> = {
        await AgentPaneReplyImages.local($0)
    }
    /// Reads a path chip's text preview off the main actor (``AgentPaneReplyTextPreview/read(_:accept:)``);
    /// tests stand in for it.
    var readTextPreview: @Sendable (_ path: String, _ accept: @Sendable (String) -> Bool) async
        -> Result<AgentPaneReplyTextPreview, AgentPaneReplyError> = { await AgentPaneReplyTextPreview.read($0, accept: $1) }
    /// Writes a dragged SVG's rebuilt copy off the main actor (``AgentPaneImageCopies/rebuild(_:to:)``);
    /// tests stand in for it.
    var rebuildCopy: @Sendable (_ file: URL, _ copy: URL) async -> Bool = { await AgentPaneImageCopies.rebuild($0, to: $1) }
    /// Quick Look on a file (the system's preview panel).
    public lazy var quickLookFile: @MainActor (URL) -> Void = { [quickLook = self.quickLook] in quickLook.show($0) }
    /// Whether the person still holds the pointer's button: a page drag (`image.drag`, `file.drag`)
    /// becomes the host's drag only then, so page script alone never starts one.
    public var mouseHeld: @MainActor () -> Bool = { NSEvent.pressedMouseButtons & 1 != 0 }
    /// Starts the host's drag of a real file out of the pane (the view's dragging session) in this
    /// turn, with no read; false when there is no pane to drag from.
    public var startDrag: @MainActor (URL) -> Bool = { _ in false }
    /// The Quick Look panel's source for ``quickLookFile``.
    private let quickLook = AgentPaneQuickLook()
    /// Where the image viewer keeps the copies it shows or opens (``AgentPaneImageCopies``).
    public var imageFolder = AgentPaneImageCopies.defaultFolder()
    /// Where a video's private copies are read and played from (``AgentPaneVideoInfo/snapshot(_:in:into:)``).
    var videoFolder = AgentPaneImageCopies.defaultFolder().deletingLastPathComponent().appendingPathComponent("Agent Videos", isDirectory: true)
    /// The copies of ``videoFolder`` a video's reads share (``AgentPaneVideoCopies``).
    let videoCopies = AgentPaneVideoCopies()
    public var browsers: any AgentPaneBrowserApps = AgentPaneWorkspaceBrowsers()
    /// What the host already has about a pull request (`pr.inspect`), with the age of it; it never
    /// waits on GitHub, and a stale link's refresh runs in the background at most once a minute
    /// however often it is hovered (``AgentReplyPullRequests``).
    public var pullRequest: @MainActor (URL) -> AgentPanePullRequestAnswer = { _ in .init() }
    /// The same answer from the cache alone, never starting a read (`pr.inspect` with `cached`):
    /// Session Info's Changes asks it for many links, whose reads its batched registration starts.
    public var cachedPullRequest: @MainActor (URL) -> AgentPanePullRequestAnswer = { _ in .init() }
    /// The pull requests a reply links, so the host has them before a card opens.
    public var registerPullRequests: @MainActor ([URL]) -> Void = { _ in }
    var fetcher: any AgentPaneImageFetching = AgentPaneSafeFetch()
    /// The fetch for web video and audio (``AgentPaneSafeFetch/media``).
    var mediaFetcher: any AgentPaneImageFetching = AgentPaneSafeFetch.media
    let choices = AgentPaneBrowserChoices()
    /// The home folder for `~/` and the deny list (tests replace it).
    var home = NSHomeDirectory()
    /// The current remote chat's media reader, supplied by its ACP wire; nil for local chats.
    var remoteImageLoader: (@Sendable (String) async throws -> Data)?

    public init() {
        saveFile = { [weak self] file, name in
            AgentPaneImageCopies.askToSave(file, name: name, work: self?.copyWork)
        }
        savePathFile = { [weak self] file, name, allowed in
            AgentPaneImageCopies.askToSave(file, name: name, allowed: allowed, work: self?.copyWork)
        }
    }

    /// `pr.inspect`'s reply: the pull request the host already has, when it was read, and whether
    /// a read is running. `null` with no answer yet; the card then shows what the chat knows.
    func respondToPullRequest(_ url: URL, cached: Bool = false) -> [String: Any] {
        let answer = cached ? cachedPullRequest(url) : pullRequest(url)
        var reply: [String: Any] = ["pullRequest": answer.pullRequest?.json.foundationObject ?? NSNull(),
                                    "reading": answer.reading]
        if let fetchedAt = answer.fetchedAt { reply["fetchedAt"] = fetchedAt }
        if let readFrom = answer.readFrom { reply["readFrom"] = readFrom }
        return AgentPaneReply.success(reply)
    }

    /// The link requests a page answers for its link hover card with no chat behind it: the agent
    /// page, and the changelog page's PR chip (`cmux.changelog.<method>`).
    public static let cardMethods: Set<String> = ["browser.list", "browser.openIn", "pr.inspect"]

    /// The reply to one of ``cardMethods`` (any other request is `link.open_failed`), the same on
    /// every page that shows the card. `consumeGesture` spends the person's gesture in that page;
    /// `openInCmux` opens a URL in a cmux browser tab (`browserId` `cmux`), false when nothing opened.
    public func respond(toCard request: AgentPaneReplyRequest, consumeGesture: @MainActor () -> Bool,
                        openInCmux: (@MainActor (URL) -> Bool)?) -> [String: Any] {
        switch request {
        case .listBrowsers:
            return AgentPaneReply.success(["browsers": choices.list(from: browsers)])
        case .inspectPullRequest(let url, let cached):
            return respondToPullRequest(url, cached: cached)
        case .openIn(let url, let browserId):
            if browserId == "cmux" {
                guard consumeGesture() else { return AgentPaneModel.replyFailure(.gestureRequired) }
                guard let openInCmux, openInCmux(url) else { return AgentPaneModel.replyFailure(.openFailed) }
                return AgentPaneReply.success()
            }
            guard let app = choices.app(browserId) else { return AgentPaneModel.replyFailure(.browserUnknown) }
            guard consumeGesture() else { return AgentPaneModel.replyFailure(.gestureRequired) }
            browsers.open(url, withApplicationAt: app)
            return AgentPaneReply.success()
        case .inspect, .openPath, .loadImage, .loadMedia, .videoInfo, .videoProbes, .videoTranscript, .videoFrames, .quickLookVideo, .revealImage, .openImageInPane, .copyImage, .saveImage,
             .quickLookImage, .dragImage, .dragFile, .previewPath, .copyComposer, .stageComposer, .copyStagedComposer:
            return AgentPaneModel.replyFailure(.openFailed)
        }
    }
}

extension AgentPaneModel {
    /// A chat on another machine (cx-k21v): the model marked it (``remoteChat``), or only its
    /// connection is remote so far (``AgentPaneTransport/remoteWire`` is set when the connection
    /// opens, before the handshake marks the chat). Its agent names paths on that machine, and a
    /// path here with the same spelling is not its file.
    var chatIsElsewhere: Bool { remoteChat || transport.remoteWire }

    /// The folders a reply's paths may name for an open: the pane's roots and the folders the
    /// user added (the same as `file.open`). Images also have a read-only scope on this Mac: the
    /// chat's cwd, `/tmp` and home. Keeping it separate means a text path in those folders stays
    /// behind the ordinary outside-root gate. A remote chat never reads this Mac's image roots;
    /// its `image.load` request is handled by the remote wire.
    func replyPaths() -> AgentPaneReplyPaths {
        AgentPaneReplyPaths(replyPathScope())
    }

    /// What ``replyPaths()`` is made of, read on the main actor without touching the disk: the
    /// folders as spelled. Making the paths from it reads the disk (each folder made canonical,
    /// ``sessionRoots()``'s rule applied), which a caller off the main actor can do there.
    func replyPathScope() -> AgentPaneReplyPaths.Scope {
        // A remote chat's path spelling belongs to its host. Never retain this Mac's workspace
        // roots as a fallback: a same-named local file must not be read or opened here. Its
        // folders are not even looked up (``chatIsElsewhere``, also while only the wire is remote).
        guard !chatIsElsewhere else {
            return AgentPaneReplyPaths.Scope(local: false, roots: [], session: nil,
                                             primary: AgentPanePrimaryRoot(answered: true, candidates: []), home: replyLinks.home)
        }
        let session = sessionId.flatMap { transport.sessions.contains($0) ? transport.sessions.folder(of: $0) : nil }
        // The person's retained recording drops (``AgentPaneDroppedPaths/retainedPaths``): exact
        // files, never their folders, so a chip's drag and open still reach them (as `file.open`).
        return AgentPaneReplyPaths.Scope(local: true, roots: roots() + transport.addedRoots + droppedPaths.retainedPaths, session: session,
                                         primary: primaryRootChoice(), home: replyLinks.home)
    }

    private nonisolated struct InspectedURL: Sendable {
        let text: String
        let url: URL
    }

    private nonisolated struct InspectedPlace: Sendable {
        let place: String
        let folder: Bool
    }

    private nonisolated struct InspectedSite: Sendable {
        let icon: String?
        let title: String?
    }

    private nonisolated struct InspectedReply: Sendable {
        let places: [String: InspectedPlace]
        let sites: [String: InspectedSite]
    }

    private nonisolated enum OpenCheck: Sendable {
        case invalid
        case denied
        case directory(String)
        case file(URL)
    }

    private nonisolated enum LocalImageCheck: Sendable {
        case load(String)
        case failure(AgentPaneReplyError)
    }

    /// Runs `body` on `work`'s lane when injected (keeping both the main actor and the cooperative
    /// pool free), or on the concurrent executor otherwise (tests without `copyWork`).
    @concurrent nonisolated static func offMain<T: Sendable>(
        on work: BackgroundWork?,
        priority: WorkPriority = .userBlocking,
        lane: BlockingLane = .files,
        _ body: @escaping @Sendable () -> T
    ) async -> T {
        if let work {
            do { return try await work.run(priority, mayBlock: lane, body) }
            catch {}
        }
        return body()
    }

    private nonisolated static func inspectSync(
        paths: [String],
        scope: AgentPaneReplyPaths.Scope?,
        remoteChat: Bool,
        outsideOpens: Bool,
        parsed: [InspectedURL],
        found: [URL: AgentPaneReplySite]
    ) -> InspectedReply {
        let resolver = scope.map(AgentPaneReplyPaths.init)
        var places: [String: InspectedPlace] = [:]
        places.reserveCapacity(paths.count)
        for path in paths {
            let image = AgentPaneReplyPaths.isImagePath(path)
            let resolved: AgentPaneReplyPaths.Resolved? = if let resolver {
                image ? resolver.resolveImage(path) : resolver.resolve(path)
            } else {
                remoteChat && image ? AgentPaneReplyPaths.Resolved(place: .root, path: path, isFolder: false) : nil
            }
            guard var resolved else { continue }
            // Under `outsideRoots = open` an outside chip opens (and its text previews) without
            // asking, so whether it exists is no secret: a path that is not there is `missing`,
            // plain text with no dead Open, never a locked chip that does nothing.
            if resolver != nil, resolved.place == .outside, outsideOpens,
               AcpmuxPathPolicy.canonical(resolved.path) == nil {
                resolved.place = .missing
            }
            places[path] = InspectedPlace(place: resolved.place.rawValue, folder: resolved.isFolder)
        }
        var sites: [String: InspectedSite] = [:]
        for item in parsed {
            guard let site = found[item.url] else { continue }
            let icon = site.iconPNG.flatMap { $0.count <= 64 << 10 ? "data:image/png;base64," + $0.base64EncodedString() : nil }
            let title = site.title.flatMap { $0.isEmpty ? nil : String($0.prefix(300)) }
            if icon != nil || title != nil { sites[item.text] = InspectedSite(icon: icon, title: title) }
        }
        return InspectedReply(places: places, sites: sites)
    }

    /// The reply for one reply link request.
    func respond(to request: AgentPaneReplyRequest) async -> [String: Any] {
        switch request {
        case .inspect(let paths, let urls):
            // A chat on another machine never looks its paths up here (cx-k21v): a path gets no
            // place (it stays a chip, never plain text), except a remote chat's raster image,
            // which `image.load` reads on that machine (``AgentPaneReplyLinks/remoteImageLoader``).
            let scope: AgentPaneReplyPaths.Scope? = chatIsElsewhere ? nil : replyPathScope()
            let isRemote = remoteChat
            let setting = replyLinks.settings()
            let parsed = urls.compactMap { text in AgentPaneReplyRequest.webURL(text).map { InspectedURL(text: text, url: $0) } }
            let found = parsed.isEmpty ? [:] : replyLinks.sites(parsed.map(\.url))
            let githubURLs = urls.compactMap(AgentPaneReplyRequest.githubItemURL)
            let inspected = await Self.offMain(on: replyLinks.copyWork, priority: .userVisible, lane: .files) {
                Self.inspectSync(paths: paths, scope: scope, remoteChat: isRemote,
                                 outsideOpens: setting.outsideRoots == .open, parsed: parsed, found: found)
            }
            var places: [String: Any] = [:]
            if scope != nil, chatIsElsewhere {
                if remoteChat {
                    for path in paths where AgentPaneReplyPaths.isImagePath(path) {
                        places[path] = ["place": AgentPaneReplyPaths.Place.root.rawValue, "folder": false]
                    }
                }
            } else {
                places.reserveCapacity(inspected.places.count)
                for (path, entry) in inspected.places {
                    places[path] = ["place": entry.place, "folder": entry.folder]
                }
            }
            var sites: [String: Any] = [:]
            sites.reserveCapacity(inspected.sites.count)
            for (text, entry) in inspected.sites {
                var dict: [String: Any] = [:]
                if let icon = entry.icon { dict["icon"] = icon }
                if let title = entry.title { dict["title"] = title }
                sites[text] = dict
            }
            // The reply's pull request and issue links are read now, in the background, so a card
            // has them before the pointer arrives and no hover ever waits on GitHub.
            replyLinks.registerPullRequests(githubURLs)
            return AgentPaneReply.success([
                "paths": places, "sites": sites,
                "policy": [
                    "outsideRoots": setting.outsideRoots.rawValue, "remoteImages": setting.remoteImages.rawValue,
                    "supportsFileLine": true,
                    "clickFreeImageHosts": AgentPaneSafeFetch.clickFreeImageHosts.sorted(),
                ],
            ])
        case .openPath(let path, let line):
            return Self.replyResult(await openReplyPath(path, line: line))
        case .loadImage(let src, let auto):
            return await loadReplyImage(src, auto: auto)
        case .loadMedia(let src):
            return await loadReplyMedia(src)
        case .videoInfo(let src):
            return await videoInfo(src)
        case .videoProbes(let src):
            return await videoProbes(src)
        case .videoTranscript(let src):
            return await videoTranscript(src)
        case .videoFrames(let src, let times):
            return await videoFrames(src, times: times)
        case .quickLookVideo(let src):
            return await quickLookVideo(src)
        case .openIn(let url, AgentPaneSignInPage.chatMachineBrowser):
            // Claude's automatic page of a Cloud chat, in a tab whose localhost is the chat's machine,
            // on the Sign in click that started its login (or its own click). Only that page; a host
            // that cannot open such a tab refuses before any gesture is spent.
            guard AgentPaneSignInPage.callbackPort(url) != nil, let open = onOpenSignInOnMachine?(url) else {
                return Self.replyFailure(.openFailed)
            }
            guard transport.takeSignInPage(url) || transport.gestures.consume() else { return Self.replyFailure(.gestureRequired) }
            return open() ? AgentPaneReply.success() : Self.replyFailure(.openFailed)
        case .listBrowsers:
            return AgentPaneReply.success(["browsers": await replyLinks.choices.listAsync(from: replyLinks.browsers, work: replyLinks.copyWork)])
        case .inspectPullRequest, .openIn:
            // A Cloud chat's sign-in page opens on the Sign in click that started its login.
            let signInPage: URL? = if case .openIn(let url, "cmux") = request { url } else { nil }
            return replyLinks.respond(toCard: request, consumeGesture: {
                signInPage.map(transport.takeSignInPage) == true || transport.gestures.consume()
            }, openInCmux: onOpenPreview)
        case .revealImage, .openImageInPane, .copyImage, .saveImage, .quickLookImage, .dragImage, .dragFile, .copyComposer, .stageComposer, .copyStagedComposer:
            return await AgentPaneImageCopies.respond(to: request, in: self)
        case .previewPath(let path): return await previewReplyPath(path)
        }
    }

    /// Opens a path chip (D4): the deny list first, then a gesture; inside a root it opens in
    /// cmux's file pages (a folder in Finder); outside, `agentPane.links.outsideRoots` decides.
    func openReplyPath(_ text: String, line: Int? = nil) async -> Result<Void, AgentPaneReplyError> {
        // A chat on another machine never opens this Mac's files (cx-k21v), whatever
        // `agentPane.links.outsideRoots` says: its path opens on that machine, or not at all.
        guard !chatIsElsewhere else { return await openMachinePath(text) }
        let scope = replyPathScope()
        let resolved = await Self.offMain(on: replyLinks.copyWork, priority: .userBlocking, lane: .files) { () -> AgentPaneReplyPaths.Resolved? in
            let paths = AgentPaneReplyPaths(scope)
            return AgentPaneReplyPaths.isImagePath(text) ? paths.resolveImage(text) : paths.resolve(text)
        }
        guard !chatIsElsewhere else { return await openMachinePath(text) }
        guard let resolved else { return .failure(.pathInvalid) }
        switch resolved.place {
        case .denied: return .failure(.pathDenied)
        case .missing: return .failure(.pathInvalid)
        case .root: break
        case .outside:
            switch replyLinks.settings().outsideRoots {
            case .text: return .failure(.pathOutsideRoots)
            case .open: break
            case .confirm:
                guard transport.gestures.consume() else { return .failure(.gestureRequired) }
                guard await confirmOutside(resolved.path) else { return .failure(.notConfirmed) }
                return await openResolved(resolved.path, line: line)
            }
        }
        guard transport.gestures.consume() else { return .failure(.gestureRequired) }
        return await openResolved(resolved.path, line: line)
    }

    /// A Cloud chat's path chip (Leo, 2026-11-08: everything a local chat does): the file on the
    /// chat's machine, in cmux's file pages, which read it through that machine's daemon. A relative
    /// path starts from the chat's folder there; the deny list applies by spelling, and the host
    /// refuses a path that reaches through a symlink there. Nothing on this Mac is looked up or
    /// opened (cx-k21v): only the machine's path goes to ``onOpenMachineFile``.
    private func openMachinePath(_ text: String) async -> Result<Void, AgentPaneReplyError> {
        // Only a chat the handshake marked remote has a machine to open on; a remote wire alone,
        // before that, opens nothing anywhere.
        guard remoteChat, let open = onOpenMachineFile else { return .failure(.pathOutsideRoots) }
        let cwd = sessionId.flatMap(transport.sessions.folder(of:)) ?? handshakeCwd
        guard let path = AgentPaneReplyPaths.machinePath(text, cwd: cwd) else { return .failure(.pathInvalid) }
        guard !AgentPaneReplyPaths.isDeniedOnMachine(path) else { return .failure(.pathDenied) }
        // Outside the chat's folder there, `agentPane.links.outsideRoots` decides, as it does for a
        // local chat: plain text opens nothing, Ask shows the same sheet first.
        let folder = cwd.flatMap { AgentPaneReplyPaths.machinePath(".", cwd: $0) }
        let inside = folder.map { $0 == "/" || path == $0 || path.hasPrefix($0 + "/") } ?? false
        switch inside ? .open : replyLinks.settings().outsideRoots {
        case .text: return .failure(.pathOutsideRoots)
        case .open:
            guard transport.gestures.consume() else { return .failure(.gestureRequired) }
        case .confirm:
            guard transport.gestures.consume() else { return .failure(.gestureRequired) }
            guard await confirmOutside(path) else { return .failure(.notConfirmed) }
            // The chat may have changed while the sheet was up.
            guard remoteChat, onOpenMachineFile != nil else { return .failure(.pathOutsideRoots) }
        }
        return await open(path) ? .success(()) : .failure(.openFailed)
    }

    /// Opens `path` after every check: a folder in Finder, a file in the pane's file pages.
    private func openResolved(_ path: String, line: Int?) async -> Result<Void, AgentPaneReplyError> {
        // Checked again here, after any confirmation: the chat may have turned remote while the
        // sheet was up (cx-k21v).
        guard !chatIsElsewhere else { return .failure(.pathOutsideRoots) }
        let scope = replyPathScope()
        let check = await Self.offMain(on: replyLinks.copyWork, priority: .userBlocking, lane: .files) { () -> OpenCheck in
            guard let canonical = AcpmuxPathPolicy.canonical(path) else { return .invalid }
            // The link may have changed between the check and now: check the secret names again.
            guard !AgentPaneReplyPaths(scope).isDenied(canonical) else { return .denied }
            if AcpmuxPathPolicy.isDirectory(canonical) { return .directory(canonical) }
            guard let url = AgentPaneFileOpen.resolve(canonical) else { return .invalid }
            return .file(url)
        }
        guard !chatIsElsewhere else { return .failure(.pathOutsideRoots) }
        let url: URL
        switch check {
        case .invalid: return .failure(.pathInvalid)
        case .denied: return .failure(.pathDenied)
        case .directory(let canonical):
            replyLinks.revealFolder(URL(fileURLWithPath: canonical, isDirectory: true))
            return .success(())
        case .file(let resolvedURL):
            url = resolvedURL
        }
        guard let onOpenFile else { return .failure(.pathInvalid) }
        if let line, replyLinks.settings().openCitationsInEditor {
            return await onOpenFile(url, .editor, line) ? .success(()) : .failure(.openFailed)
        }
        // A tab is cmux's file pages, which show any file as text and never run it.
        return await onOpenFile(url, .tab, nil) ? .success(()) : .failure(.openFailed)
    }

    private func confirmOutside(_ path: String) async -> Bool {
        guard let ask = replyLinks.confirmOutside else { return false }
        return await withCheckedContinuation { continuation in
            ask(path) { continuation.resume(returning: $0) }
        }
    }

    /// A reply image (D5): a file inside the roots, read by the host; or an https image fetched
    /// under the network rules, after a click unless `agentPane.images.remote` is `always` or the
    /// image is from a click-free site (``AgentPaneSafeFetch/isClickFree(_:)``), whose load spends
    /// no gesture and is redirected only within ``AgentPaneSafeFetch/clickFreeImageHosts``. `auto`
    /// is the page's load without a click: one this host does not judge click-free is refused
    /// without spending a gesture the person made for something else.
    func loadReplyImage(_ src: String, auto: Bool = false) async -> [String: Any] {
        if let url = URL(string: src), let scheme = url.scheme?.lowercased(), scheme != "file" {
            guard scheme == "https", AgentPaneSafeFetch.isFetchable(url) else { return Self.replyFailure(.imageRefused) }
            var clickFree = false
            switch replyLinks.settings().remoteImages {
            case .never: return Self.replyFailure(.imageRefused)
            case .always: break
            case .click:
                clickFree = AgentPaneSafeFetch.isClickFree(src)
                guard clickFree || (!auto && transport.gestures.consume()) else { return Self.replyFailure(.gestureRequired) }
            }
            let fetched = clickFree
                ? await replyLinks.fetcher.fetch(url, within: AgentPaneSafeFetch.clickFreeImageHosts)
                : await replyLinks.fetcher.fetch(url)
            switch fetched {
            case .success(let data): return Self.replyImage(await AgentPaneReplyImages.remote(data))
            case .failure(let error): return Self.replyFailure(error)
            }
        }
        if remoteChat {
            guard let path = AgentPaneReplyPaths.imagePath(src), AgentPaneReplyPaths.isImagePath(src),
                  let remoteImageLoader = replyLinks.remoteImageLoader else { return Self.replyFailure(.imageRefused) }
            do {
                return Self.replyImage(await AgentPaneReplyImages.remote(try await remoteImageLoader(path)))
            } catch {
                return Self.replyFailure(.imageFailed)
            }
        }
        // Only the wire is remote so far (the handshake has not marked the chat): nothing here.
        guard !chatIsElsewhere else { return Self.replyFailure(.pathOutsideRoots) }
        let scope = replyPathScope()
        let outsideOpens = replyLinks.settings().outsideRoots == .open
        let check = await Self.offMain(on: replyLinks.copyWork, priority: .userVisible, lane: .files) { () -> LocalImageCheck in
            let paths = AgentPaneReplyPaths(scope)
            // A raster image may also come from the extra image roots (read-only displays); any other file
            // the loader draws (an SVG, rebuilt without script or links; a PDF's first page) only from the
            // pane's own roots, as before #24619 narrowed this to raster types.
            let resolved = AgentPaneReplyPaths.isImagePath(src) ? paths.resolveImage(src) : paths.resolve(src)
            guard let resolved else { return .failure(.pathInvalid) }
            // Outside the folders, an image previews where its chip would open without asking
            // (`outsideRoots = open`, the default): the preview needs no click (Leo, 2026-10-31).
            switch resolved.place {
            case .outside where outsideOpens:
                guard let canonical = AcpmuxPathPolicy.canonical(resolved.path), !paths.isDenied(canonical) else {
                    return .failure(.pathInvalid)
                }
                return .load(canonical)
            case .root: return .load(resolved.path)
            case .denied: return .failure(.pathDenied)
            case .outside: return .failure(.pathOutsideRoots)
            case .missing: return .failure(.pathInvalid)
            }
        }
        guard !chatIsElsewhere else { return Self.replyFailure(.pathOutsideRoots) }
        switch check {
        case .load(let target):
            // The read runs off the main actor, right after the check above; a chat that turned
            // remote while it ran gets none of its bytes (cx-k21v).
            let image = await replyLinks.readLocalImage(target)
            guard !chatIsElsewhere else { return Self.replyFailure(.pathOutsideRoots) }
            return Self.replyImage(image)
        case .failure(let error):
            return Self.replyFailure(error)
        }
    }

    static func replyImage(_ result: Result<String, AgentPaneReplyError>) -> [String: Any] {
        switch result {
        case .success(let url): AgentPaneReply.success(["src": url])
        case .failure(let error): replyFailure(error)
        }
    }

    static func replyResult(_ result: Result<Void, AgentPaneReplyError>) -> [String: Any] {
        switch result {
        case .success: AgentPaneReply.success()
        case .failure(let error): replyFailure(error)
        }
    }

    static func replyFailure(_ error: AgentPaneReplyError) -> [String: Any] {
        AgentPaneReply.failure(code: error.rawValue, message: replyFailedMessage, details: nil, retryable: nil, origin: "native")
    }

    static var replyFailedMessage: String {
        String(localized: "agentPane.error.replyLink", defaultValue: "The app refused this link.", bundle: .localizedModule)
    }
}
