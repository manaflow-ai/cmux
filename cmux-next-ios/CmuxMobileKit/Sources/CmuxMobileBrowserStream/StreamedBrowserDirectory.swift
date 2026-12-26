import CmuxMobileTransport
import Foundation
import os

private let log = Logger(subsystem: "dev.cmux.mobile", category: "browser-stream")
/// The `site-data` hand-off: refusal codes only, never a value.
private let siteDataLog = Logger(subsystem: "dev.cmux.mobile", category: "site-data")

/// Streamed browser tabs while the app is linked to a Mac: one model per tab
/// key, kept while the tab exists so the page and its history stay on the
/// Mac across tab switches and link drops. The live coordinator sets
/// ``opener`` (the current link) and calls ``linkChanged()``; with no opener
/// browser tabs stay local web views.
@MainActor
public final class StreamedBrowserDirectory {
    public static let shared = StreamedBrowserDirectory()

    /// The current link when it can stream browser tabs, else nil.
    public var opener: (@Sendable () async -> (any BrowserStreamOpening)?)? {
        didSet { if opener == nil, macOpener == nil { reset() } else { if appActive { localhost.resume() }; linkCameUp() } }
    }
    /// The link of a given Mac (the phone links several at once): a tab named
    /// with its Mac streams over that Mac's link only, never the focused one.
    public var macOpener: (@Sendable (_ macID: String) async -> (any BrowserStreamOpening)?)? {
        didSet { if opener == nil, macOpener == nil { reset() } else { if appActive { localhost.resume() }; linkCameUp() } }
    }

    /// A tab's model key: tab ids (`s<surface>`) repeat across Macs.
    static func key(tab: String, macID: String?) -> String {
        guard let macID, !macID.isEmpty else { return tab }
        return "\(macID)\u{1}\(tab)"
    }

    /// The tab id and Mac of a model key.
    static func parts(_ key: String) -> (tab: String, macID: String?) {
        let pieces = key.split(separator: "\u{1}", maxSplits: 1).map(String.init)
        return pieces.count == 2 ? (pieces[1], pieces[0]) : (key, nil)
    }

    var models: [String: StreamedBrowserModel] = [:]
    /// The last frame of each tab whose model went with its link (``reset()``):
    /// the tab's next model starts with it, so its card and the opening page
    /// show that frame, not a blank, until the stream draws again.
    var stills: [String: CGImageBox] = [:]
    /// Browser cards' pictures: kept on disk, and taken from the Mac for tabs never opened
    /// (StreamedBrowserDirectory+Cards.swift).
    public let cards = BrowserCardPictures()
    private var lastWarm: ContinuousClock.Instant?
    /// How long a tab may stay missing from the Macs' lists before its model closes.
    public var missingGrace: Duration = .seconds(10)
    private var missingSince: [String: ContinuousClock.Instant] = [:]
    private var lastRetained: Set<String> = []
    private var recheck: Task<Void, Never>?
    private var appActive = true

    public init() {}

    public var isLive: Bool { opener != nil || macOpener != nil }

    /// Native browser tabs' `localhost:<port>` pages, forwarded to their Mac's loopback.
    /// A page that asks while the Mac's link is not up yet (a tab restored at launch, a
    /// redial) waits for it, up to ``localhostLinkWait``, instead of failing at once with
    /// nothing to retry it.
    public private(set) lazy var localhost = LocalhostForwarder { [weak self] macID, port in
        guard let link = await self?.linkWhenUp(macID: macID) else {
            throw LinkError(code: "no-link", message: "Not connected to the Mac")
        }
        return try await link.openLocalhost(port: port)
    }

    /// How long a `localhost` connection waits for its Mac's link.
    public var localhostLinkWait: Duration = .seconds(15)
    private var linkWaiters: [Int: CheckedContinuation<Void, Never>] = [:]
    private var linkWaiterCount = 0
    /// Counts links that came up: a wait that began before the last one does not sleep.
    private var linksCameUp = 0

    /// The Mac's link now, else once it comes up within ``localhostLinkWait``.
    func linkWhenUp(macID: String?) async -> (any BrowserStreamOpening)? {
        var seen = linksCameUp
        if let link = await link(macID: macID) { return link }
        let deadline = ContinuousClock.now.advanced(by: localhostLinkWait)
        while ContinuousClock.now < deadline, !Task.isCancelled {
            // A link that came up while the last look was in flight: look again at once.
            if seen == linksCameUp { await nextLink(until: deadline) }
            seen = linksCameUp
            if let link = await link(macID: macID) { return link }
        }
        return nil
    }

    /// The Mac's link for its files (a Mac file's page and everything it loads), now or once it
    /// comes up within ``localhostLinkWait``: a tab restored at launch reads its page as soon as the
    /// link is up instead of failing at once.
    public func fileLink(macID: String?) async -> (any MacLink)? {
        await linkWhenUp(macID: macID) as? any MacLink
    }

    /// Returns at the next new link (``linkChanged(macID:)``, a new opener) or at `deadline`.
    private func nextLink(until deadline: ContinuousClock.Instant) async {
        linkWaiterCount += 1
        let id = linkWaiterCount
        // task-owner: this wait's deadline; the wait ends either way, once
        let timer = Task { @MainActor [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            self?.linkWaiters.removeValue(forKey: id)?.resume()
        }
        defer { timer.cancel() }
        await withCheckedContinuation { linkWaiters[id] = $0 }
    }

    /// A link came up: every `localhost` connection waiting for one looks again.
    private func linkCameUp() {
        linksCameUp &+= 1
        let waiting = linkWaiters
        linkWaiters = [:]
        for waiter in waiting.values { waiter.resume() }
    }

    /// The Mac's one-shot hand-off of browser tab `tab`'s cookies and local storage for `url`'s
    /// site (`site-data`, PROTOCOL.md): its one frame, or nil (not linked, refused, or nothing
    /// sent). Called only after the person allowed it on this iPhone; the frame is never logged.
    public func siteData(macID: String, tab: String, url: String, trigger: String) async -> Data? {
        guard let link = await link(macID: macID) else { return nil }
        let channel: any LinkChannel
        do {
            channel = try await link.openSiteData(tab: tab, url: url, trigger: trigger)
        } catch {
            siteDataLog.info("site-data refused: \((error as? LinkError)?.code ?? "error", privacy: .public)")
            return nil
        }
        let frame = try? await channel.receive()
        if frame == nil, let closed = channel.closedBy {
            siteDataLog.info("site-data closed: \(closed.code, privacy: .public)")
        }
        await channel.close(code: "eof", reason: "")
        return frame
    }

    /// A Mac's link (`macID`: its own; nil: the focused Mac's), or nil when not linked.
    func link(macID: String?) async -> (any BrowserStreamOpening)? {
        if let macID, !macID.isEmpty, let macOpener { return await macOpener(macID) }
        return await opener?()
    }

    /// Hears the tabs the Macs list (``retain(tabs:)``) and placeholder tabs that
    /// became real (``rename(tab:to:)``): pages opened on the iPhone follow them.
    public var tabsRetained: (@MainActor (Set<String>) -> Void)?
    public var tabRenamed: (@MainActor (_ old: String, _ new: String) -> Void)?
    /// Hears one Mac's browser tabs each time it lists its workspaces: a tab not placed yet
    /// opens where Settings → Browser → Open New Pages says.
    /// `resources`: each tab's `tab_` resource id (it outlives the Mac's restarts; tab ids don't).
    public var browserTabsListed: (@MainActor (_ macID: String, _ tabs: [(id: String, url: URL?)], _ resources: [String: String]) -> Void)?

    /// One Mac listed its workspaces (`tabs`: its browser tabs, in list order).
    public func listed(macID: String, browserTabs tabs: [(id: String, url: URL?)], resources: [String: String] = [:]) {
        browserTabsListed?(macID, tabs, resources)
    }

    /// The streamed model of a tab (`tab`: its key on the Mac, `url`: its
    /// first page), or nil when not linked.
    public func model(tab: String, url: URL?, macID: String? = nil) -> StreamedBrowserModel? {
        let macID = macOpener == nil ? nil : macID.flatMap { $0.isEmpty ? nil : $0 }
        guard macID != nil || opener != nil else { return nil }
        let key = Self.key(tab: tab, macID: macID)
        if let model = models[key] {
            warmMedia()
            return model
        }
        let model = StreamedBrowserModel(tab: tab, url: url) { [weak self] sink, tab, current in
            // The link up now (a stream reopens on a new link): the tab's own Mac's when known.
            let link: (any BrowserStreamOpening)?
            if let macID {
                link = await self?.macOpener?(macID)
            } else {
                link = await self?.opener?()
            }
            guard let link else { throw LinkError(code: "no-link", message: "Not connected to the Mac") }
            return try await link.openBrowser(tab: tab, url: (current ?? url)?.absoluteString, sink: sink)
        }
        model.openedHidden = { [weak self] in
            guard let self else { return }
            for shown in models.values where shown.isShown { shown.reassertShown() }
        }
        seedFirstPicture(model, key: key)
        // Its card's pictures are kept on disk, and a page that opens ends a card capture.
        model.snapshotTaken = { [weak self, weak model] picture in
            guard let self, let model, models[key] === model else { return }
            cardTaken(picture, key: key, model: model)
        }
        model.willOpen = { [weak self] in self?.cancelCardCapture() }
        models[key] = model
        if !appActive { model.setAppActive(false) }
        warmMedia()
        return model
    }

    /// The streamed model of a Mac phone tab's simulator (`tab`: `s<surface>`), or nil
    /// when not linked. It is a browser tab's stream (one media lane, the shown tab
    /// owns it) with no page: the simulator page reads ``StreamedBrowserModel/meter``,
    /// ``StreamedBrowserModel/phase`` and sends touches at 0...1 of its screen.
    public func simulatorModel(tab: String, macID: String? = nil) -> StreamedBrowserModel? {
        let macID = macOpener == nil ? nil : macID.flatMap { $0.isEmpty ? nil : $0 }
        guard macID != nil || opener != nil else { return nil }
        let key = Self.key(tab: tab, macID: macID)
        if let model = models[key] { return model }
        let model = StreamedBrowserModel(tab: tab, url: nil) { [weak self] sink, tab, _ in
            let link: (any BrowserStreamOpening)?
            if let macID {
                link = await self?.macOpener?(macID)
            } else {
                link = await self?.opener?()
            }
            guard let link else { throw LinkError(code: "no-link", message: "Not connected to the Mac") }
            return try await link.openSurface(tab: tab, sink: sink)
        }
        model.streamKind = .simulator
        model.openedHidden = { [weak self] in
            guard let self else { return }
            for shown in models.values where shown.isShown { shown.reassertShown() }
        }
        model.seed(snapshot: stills.removeValue(forKey: key))
        models[key] = model
        if !appActive { model.setAppActive(false) }
        warmMedia()
        return model
    }

    /// A workspace with browser tabs is shown: the WebRTC media session
    /// beside a WireGuard link opens before the first tab needs it.
    private func warmMedia() {
        // A warm-up lasts a minute on the link; at most one ask per 20 s.
        let now = ContinuousClock.now
        if let lastWarm, now - lastWarm < .seconds(20) { return }
        lastWarm = now
        guard let opener else { return }
        // task-owner: fire and forget; the link ignores it without a media session
        Task { await opener()?.warmMedia() }
    }

    /// A new workspace's placeholder tab became the Mac's real tab: the
    /// phone finds its page under the real id. The page keeps its Mac host's
    /// key (the placeholder's), so a redial reopens this page, history and
    /// all, not a new blank host for the real id.
    public func rename(tab old: String, to new: String) {
        tabRenamed?(old, new)
        let renamed = models.keys.filter { Self.parts($0).tab == old }
        guard old != new, !renamed.isEmpty else {
            log.notice("browser rename \(old, privacy: .public) -> \(new, privacy: .public): no model")
            return
        }
        log.notice("browser rename \(old, privacy: .public) -> \(new, privacy: .public)")
        for key in renamed {
            guard let model = models.removeValue(forKey: key) else { continue }
            let next = Self.key(tab: new, macID: Self.parts(key).macID)
            models.removeValue(forKey: next)?.close()
            models[next] = model
        }
    }

    /// The tab closed on the phone (`macID`: its Mac; nil: the tab on any Mac).
    public func drop(tab: String, macID: String? = nil) {
        for key in models.keys where Self.parts(key).tab == tab && (macID == nil || Self.parts(key).macID == nil || Self.parts(key).macID == macID) {
            log.notice("browser drop \(tab, privacy: .public)")
            models.removeValue(forKey: key)?.close()
        }
        for key in stills.keys where Self.parts(key).tab == tab { stills.removeValue(forKey: key) }
        cardsDropped(tab: tab, macID: macID)
    }

    /// The tabs the Macs list now (every workspace's, and this phone's
    /// pending ones): a tab whose workspace closed on the Mac is dropped, so
    /// a redial never opens it again (transport-verify-20261019.md defect 7).
    public func retain(tabs: Set<String>) {
        tabsRetained?(tabs)
        lastRetained = tabs
        // A reconnect can publish a workspace with tabs missing for a few seconds (the Mac's
        // list comes back in pieces): closing the model then drops its select-menu sheet and JS
        // alert. A tab goes only once it stays missing for ``missingGrace``.
        let now = ContinuousClock.now
        var held = false
        // A tab with only a card picture (never opened here) goes the same way: its picture too.
        for key in Set(models.keys).union(cards.lasting.keys) {
            if tabs.contains(Self.parts(key).tab) {
                missingSince[key] = nil
                continue
            }
            let since = missingSince[key] ?? now
            missingSince[key] = since
            if now - since >= missingGrace {
                if models[key] != nil { log.notice("browser drop \(key, privacy: .public)") }
                missingSince[key] = nil
                models.removeValue(forKey: key)?.close()
                cardDropped(key)
            } else {
                held = true
            }
        }
        missingSince = missingSince.filter { models[$0.key] != nil || cards.lasting[$0.key] != nil }
        recheck?.cancel()
        recheck = nil
        // Nothing else publishes when the tab really closed: look again when the grace ends.
        guard held else { return }
        recheck = Task { [weak self] in
            try? await Task.sleep(for: self?.missingGrace ?? .seconds(10))
            guard !Task.isCancelled, let self else { return }
            retain(tabs: lastRetained)
        }
        for key in stills.keys where !tabs.contains(Self.parts(key).tab) { stills.removeValue(forKey: key) }
    }

    /// A new link (`macID`: that Mac's; nil: any): the shown tab's stream
    /// comes back. Hidden tabs open when they are shown again: each open
    /// claims the link's one media lane and a Mac host, so reopening every
    /// tab the phone holds gave the lane to a hidden one and made the Mac
    /// stop the shown tab's page (defect 7).
    public func linkChanged(macID: String? = nil) {
        for (key, model) in models where model.isShown {
            let owner = Self.parts(key).macID
            if macID == nil || owner == nil || owner == macID { model.linkCameUp() }
        }
        lastWarm = nil
        if !models.isEmpty { warmMedia() }
        if appActive { localhost.resume() }
        linkCameUp()
    }

    /// The app went to the background (or came back): hidden pages let the
    /// WebRTC media session go.
    public func setAppActive(_ active: Bool) {
        appActive = active
        // iOS stops a background app's listeners; they come back with the app.
        if active, isLive { localhost.resume() } else if !active { localhost.suspend() }
        if !active { cancelCardCapture() }
        for model in models.values { model.setAppActive(active) }
    }

    public func reset() {
        cancelCardCapture()
        for (key, model) in models {
            if let still = model.snapshot { stills[key] = still }
            model.close()
        }
        models = [:]
        missingSince = [:]
        recheck?.cancel()
        recheck = nil
        // No link: nothing to forward `localhost` pages to until it comes back.
        localhost.suspend()
        linkCameUp()
    }
}
