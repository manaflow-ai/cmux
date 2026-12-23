public import AppKit
public import CmuxNextDaemon
public import CmuxRemoteLayerWire
import CmuxNextPages
import Foundation

/// Every any-content pane of the app, by tab key: their sessions, the helpers tabs about to open will show, and the
/// control socket's reads and checks. The App's page provider forwards to it.
@MainActor
public final class RemoteLayerPanes {
    public enum OpenError: Error, CustomStringConvertible {
        case noSource
        public var description: String { "pass path, socket, helper, sample or empty" }
    }

    public private(set) var sessions: [String: RemoteLayerPaneSession] = [:]
    /// One process/socket per helper route. Pane sessions register surfaces on
    /// this runtime instead of launching a helper for every tab.
    var runtimes: [String: RemoteLayerHelperRuntime] = [:]
    /// Tabs about to be made, with their helper: restored ones wait for the person. `once`: the person's word, on the
    /// card `remoteLayer.open` showed, for the first start of an added helper whose code is not sealed. `itself`: a
    /// restored one that starts with no click (``startItself(_:)``).
    private var pending: [String: (source: RemoteLayerHelperSource?, restored: Bool, once: RemoteLayerHelperSigner?, itself: Bool)] = [:]
    /// The person's word for one start of the helper of the tab `remoteLayer.open` opens now (``opening(once:_:)``).
    private var openingOnce: RemoteLayerHelperSigner?
    /// A tab's title, icon or badge changed (by its key).
    public var onTabChange: ((String) -> Void)?
    /// Tab `key`'s helper, named `name`, posted a notification (`title`, `body`): the App posts it as `cmux notify` does,
    /// on the tab. A build in Preview posts none (``RemoteLayerPaneSession/onNotify``).
    public var onNotify: ((_ key: String, _ name: String, _ title: String, _ body: String) -> Void)?
    /// The badges of the helpers' tabs, added per helper (Settings > Helper Apps' rows), observed by the Settings page.
    public let badges = RemoteLayerBadges()
    /// Opens a web link a helper asked for (`link.open`) as a link clicked in its pane: the link, whether its tab
    /// opens in the background, and the pane's view. It goes through ``LinkRouter``, as a terminal's link does: the
    /// person's link settings, a cmux browser tab beside the pane.
    public var openLink: ((URL, Bool, NSView) -> Void)? = { url, background, view in
        LinkRouter.shared.open(url, background: background, source: LinkRouter.shared.sourceTab(view))
    }
    /// Which tab of cmux each key is. Its store tab's id is what `cmux tab` commands know it by: `remoteLayer.state`
    /// prints it as `store_tab`, and every `tab` parameter takes it, so `cmux tab <store_tab> close` closes the tab
    /// `helper open` opened.
    private var identities: [String: RemoteLayerTabIdentity] = [:]
    /// The link of the tab with a lasting id (the App's scheme).
    public var tabLink: (String) -> String? = { "cmux://tab/\($0)" }
    /// Whether tab `key` is in an incognito window (the App's): by its workspace, else by the window it opened in (nil:
    /// the tree may not list a new tab yet). One nothing places is taken for incognito, so nothing is kept for it.
    public var isIncognito: (_ key: String, _ workspace: WorkspaceModel?) -> Bool = { _, _ in false }
    /// Where each tab is, by the daemon (``findTabs(link:)``); nil when it does not say.
    public var findTabs: @Sendable ([String]) async -> [String: String]? = { _ in nil }
    let helperTabs: RemoteLayerHelperTabs
    /// The helpers its panes started that are running now: the control socket's `cmuxOnly` mode refuses them and
    /// all they start (``RemoteLayerHelperPIDs``). Read from any thread.
    public nonisolated let helpers = RemoteLayerHelperPIDs()
    /// The helpers the person added: the only code a pane starts or reaches (PROTOCOL.md, "Which helpers cmux shows").
    public nonisolated let approvals: RemoteLayerHelperApprovals
    /// cmux's approval card, the one way code joins ``approvals``.
    public let prompt = RemoteLayerApprovalPrompt()
    /// cmux's own code (this app, a DEV build's sample), by its signature: part of cmux and never added.
    nonisolated let ownCode: RemoteLayerOwnCode
    nonisolated let sourcePolicy: RemoteLayerHelperSourcePolicy
    /// This cmux as another cmux's helper, when started so (``RemoteLayerEmbeddedApp``): only this app's code may show
    /// it (``ownCode``).
    public let embedded: RemoteLayerEmbeddedApp
    /// Surface requests are surfaced to the app's tab host, which chooses the
    /// workspace and tab that should contain the requested pane.
    public var onSurfaceRequest: ((RemoteLayerHelperSource) -> Void)?
    var requesting: (runtime: RemoteLayerHelperRuntime, request: RemoteLayerMessage.SurfaceRequest)?
    /// Each tab's helper icon and the app it is of, read off the main thread once its app is known (one image per tab:
    /// the strip compares icons by identity).
    private(set) var icons: [String: (app: String, image: CGImage)] = [:]

    public init(approvals: RemoteLayerHelperApprovals = RemoteLayerHelperApprovals(storage: .memory()), ownCode: RemoteLayerOwnCode = .none,
                sourcePolicy: RemoteLayerHelperSourcePolicy = .init(), helperTabs: RemoteLayerHelperTabs = .init()) {
        self.approvals = approvals
        self.helperTabs = helperTabs
        self.ownCode = ownCode
        self.sourcePolicy = sourcePolicy
        embedded = RemoteLayerEmbeddedApp(ownCode: ownCode)
    }

    let lifecycle = RemoteLayerLifecycle()
    var shuttingDown = false
    public var defaultTitle: String { RemoteLayerStrings.tabTitle }

    /// The sample helper a DEV build carries (scripts/cmux-next/bundle-remote-layer-sample.sh); cmux checks the file
    /// when it starts it, off the main thread.
    public nonisolated static func sample(in appBundle: URL) -> URL {
        appBundle.appending(path: "Contents/Library/RemoteLayerSample/cmux-remote-layer-sample", directoryHint: .notDirectory)
    }

    /// The helper `remoteLayer.open`'s parameters name: `path` (+`args`), `socket`, `sample`, or none for `empty`.
    public nonisolated static func source(_ params: [String: Any], appBundle: URL) throws -> RemoteLayerHelperSource? {
        let arguments = (params["args"] as? [Any])?.compactMap { $0 as? String } ?? []
        if let path = params["path"] as? String { return .launch(path: (path as NSString).expandingTildeInPath, arguments: arguments) }
        if let socket = params["socket"] as? String { return .attach(socket: (socket as NSString).expandingTildeInPath) }
        if (params["sample"] as? Bool) == true { return .launch(path: sample(in: appBundle).path, arguments: arguments) }
        if (params["empty"] as? Bool) == true { return nil }
        throw OpenError.noSource
    }

    /// The app's tab store says tab `key` is the daemon's tab `id` in `store` (a stand-in's id until the daemon made
    /// it), whether or not a window shows it. `own`: this Mac's daemon's store.
    public func place(_ key: String, as id: String, in store: DaemonStore, own: DaemonStore?) {
        identity(key).isIncognito = { [weak self, weak store] in self?.isIncognito(key, store?.workspace(holdingTab: id)) ?? true }
        place(key, as: ProvisionalTab.isProvisional(id) ? .creating : .tab(id, lasting: store === own))
    }

    /// Which tab `key` is; until it is said, it is the app's only.
    public func place(_ key: String, as place: RemoteLayerTabIdentity.Place) { identity(key).set(place) }

    func identity(_ key: String) -> RemoteLayerTabIdentity {
        if let known = identities[key] { return known }
        let made = RemoteLayerTabIdentity()
        made.isIncognito = { [weak self] in self?.isIncognito(key, nil) ?? true }
        identities[key] = made
        return made
    }

    /// Tab `key`, about to open, shows `source` (nil: the empty pane). `once`: the person's word on the card for its
    /// first start, from an open that takes longer than one turn (``opening(once:_:)`` holds it for one).
    public func prepare(_ key: String, source: RemoteLayerHelperSource?, once: RemoteLayerHelperSigner? = nil) {
        pending[key] = (source, false, once ?? openingOnce, false)
        openingOnce = nil
        readIcon(key, source: source)
        // A requested tab may be unselected. Register its surface immediately,
        // even if the tab host will not mount its view until first selection.
        if requesting != nil { _ = session(for: key) }
    }

    /// Runs `open`, which opens one tab (``prepare(_:source:)``); that tab's first start carries `once`, the person's word
    /// on the card for one start of its helper. No other tab gets it.
    func opening<T>(once: RemoteLayerHelperSigner?, _ open: () -> T) -> T {
        openingOnce = once
        defer { openingOnce = nil }
        return open()
    }

    /// The person's word tab `key`'s first start will carry, before its session is made (tests).
    func firstStartOnce(of key: String) -> RemoteLayerHelperSigner? { pending[key]?.once }

    /// The icon of tab `key`'s helper: the app's own; nil for a bare executable or before it is read.
    public func icon(for key: String) -> CGImage? { icons[key]?.image }

    /// Before its helper runs, a tab that starts an app shows that app's icon.
    private func readIcon(_ key: String, source: RemoteLayerHelperSource?) {
        guard case .launch(let path, _)? = source, let app = RemoteLayerHelperLook.app(containing: path) else { return }
        readIcon(key, app: app)
    }

    /// Tab `key` shows `app`'s icon: the app the person named, or the one whose code runs the helper (a helper reached
    /// by its socket is known only once it is reached). An icon already read for `app` stays.
    func readIcon(_ key: String, app: String) {
        guard icons[key]?.app != app else { return }
        // task-owner: one read of an app's icon per tab; a tab closed or moved to another app meanwhile drops it.
        Task { [weak self] in
            let image = await RemoteLayerHelperLook.read(path: app).tabImage
            guard let self, let image, sessions[key] != nil || pending[key] != nil, icons[key]?.app != app else { return }
            icons[key] = (app, image)
            onTabChange?(key)
        }
    }

    /// A store tab came back with `route`: its helper waits for the person (a route never starts a program by itself).
    public func restore(_ route: String, for key: String) {
        pending[key] = (RemoteLayerHelperSource(route: route), true, nil, false)
        readIcon(key, source: pending[key]?.source)
    }

    /// The restored tab `key` starts its helper with no click once its session is made (``startItself(_:)``).
    func startsWhenMade(_ key: String) {
        if pending[key]?.restored == true { pending[key]?.itself = true }
    }

    /// Whether tab `key` came back from a relaunch or a reopen and its helper has not started since.
    public func waitsForPerson(_ key: String) -> Bool {
        sessions[key].map { $0.phase == .paused && $0.starts == 0 } ?? (pending[key]?.restored == true)
    }

    /// The tab's session, made on its first show.
    public func session(for key: String) -> RemoteLayerPaneSession {
        if let session = sessions[key] { return session }
        let start = pending.removeValue(forKey: key)
        let launcher = RemoteLayerHelperLauncher(running: helpers, approvals: approvals, ownCode: ownCode, sourcePolicy: sourcePolicy)
        let session = RemoteLayerPaneSession(source: start?.source, restored: start?.restored ?? false,
                                             launcher: launcher, once: start?.once, identity: identity(key), owner: self)
        session.onTitle = { [weak self] _ in self?.onTabChange?(key) }
        session.onBadge = { [weak self] _ in
            self?.countBadges()
            self?.onTabChange?(key)
        }
        session.onNotify = { [weak self, weak session] title, body in
            guard let self, let session else { return }
            onNotify?(key, session.name, title, body)
        }
        session.onOpenLink = { [weak self] url, background, view in self?.openLink?(url, background, view) }
        session.onApp = { [weak self] app in self?.readIcon(key, app: app) }
        session.onBlocked = { [weak self, weak session] block in
            guard let self, let session else { return }
            blocked(block, key: key, session: session)
        }
        session.access.onRequest = { [weak self, weak session] request in
            guard let self, let session else { return }
            accessRequested(request, session: session)
        }
        session.onUseBuild = { [weak self, weak session] build, event in
            guard let self, let session else { return }
            useBuild(build, event: event, session: session)
        }
        sessions[key] = session
        if start?.itself == true { session.startItself(self) }
        return session
    }

    public func title(for key: String) -> String {
        sessions[key]?.tabTitle ?? pending[key]?.source?.displayName ?? defaultTitle
    }

    /// Tab `key`'s badge: the count its running helper set, nil for none.
    public func badge(for key: String) -> Int? {
        guard let count = sessions[key]?.badge, count > 0 else { return nil }
        return count
    }

    /// A helper's notification as cmux posts it: its title (its name when it gave none), and its name above its body, as
    /// a web notification names its site.
    public nonisolated static func notification(name: String, title: String, body: String) -> (title: String, body: String) {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines), body = body.trimmingCharacters(in: .whitespacesAndNewlines)
        return (title.isEmpty ? name : title, body.isEmpty ? name : "\(name)\n\(body)")
    }

    /// The badges of all tabs, added per helper path (``RemoteLayerBadges``): again after each change or close.
    func countBadges() {
        badges.byPath = Self.badgesByPath(sessions.values.map { ($0.source?.launchPath, $0.runtime.map(ObjectIdentifier.init), $0.badge) })
    }

    /// The badges per helper path; a helper reached by its socket (no path) and a 0 count have no row. Tabs sharing one
    /// helper process (a version 2 runtime) show that helper's badge on each, so they count once, at their largest;
    /// separate processes of the same helper are added.
    nonisolated static func badgesByPath(_ tabs: [(path: String?, process: ObjectIdentifier?, badge: Int)]) -> [String: Int] {
        var shared: [ObjectIdentifier: (path: String, badge: Int)] = [:]
        var sums: [String: Int] = [:]
        for tab in tabs {
            guard let path = tab.path, tab.badge > 0 else { continue }
            if let process = tab.process {
                shared[process] = (path, max(shared[process]?.badge ?? 0, tab.badge))
            } else {
                sums[path, default: 0] += tab.badge
            }
        }
        for (path, badge) in shared.values { sums[path, default: 0] += badge }
        return sums
    }

    public func route(for key: String) -> String? { (sessions[key]?.source ?? pending[key]?.source)?.route }

    public func title(forRoute route: String) -> String? { RemoteLayerHelperSource(route: route)?.displayName }

    /// The tab closed: its helper is asked to quit, then ended, and a question its pane asked leaves the approval card.
    public func close(_ key: String) {
        prompt.withdraw(owner: key)
        sessions.removeValue(forKey: key)?.close()
        pending.removeValue(forKey: key)
        icons.removeValue(forKey: key)
        identities.removeValue(forKey: key)?.set(.appOnly)
        countBadges()
    }

    /// The tab `tab` names, by its key (`helper open`'s `tab`) or its store tab's id (`store_tab`, `cmux tab list`'s).
    func session(named tab: String) -> (key: String, session: RemoteLayerPaneSession)? {
        if let session = sessions[tab] { return (tab, session) }
        return sessions.first { identities[$0.key]?.storeTab == tab }.map { ($0.key, $0.value) }
    }

    /// `remoteLayer.state`: one tab's, or every tab's, each with its `store_tab` (null when it has none).
    public func state(tab: String?) -> [String: Any] {
        if let tab {
            guard let named = self.session(named: tab) else { return ["error": "no remote layer tab \(tab)"] }
            return report(named.key, named.session)
        }
        return ["tabs": Dictionary(uniqueKeysWithValues: sessions.map { ($0.key, report($0.key, $0.value)) })]
    }

    func report(_ key: String, _ session: RemoteLayerPaneSession) -> [String: Any] {
        var report = session.report
        report["store_tab"] = identities[key]?.storeTab ?? NSNull()
        report["link"] = identities[key]?.instance.flatMap(tabLink) ?? NSNull()
        let counts = helpers.calls(of: session.pid)
        report["calls"] = counts.calls
        report["calls_refused"] = counts.refused
        return report
    }

    #if DEBUG
    /// `debug.remote_layer {tab?, op}`: `kill`, `stop`, `cont`, `start`, `ax`, `press {id}`, `input {event, ...}`,
    /// `ring {on}`, `sweep {seconds, period}`, `resize {fences, live_fences, pin_top, budget_ms, frame_waits, live_pacing}`. The
    /// reply is the tab's state with the pane's `screen_rect`.
    public func debug(_ params: [String: Any]) -> [String: Any] {
        guard let session = (params["tab"] as? String).flatMap({ self.session(named: $0)?.session }) ?? (sessions.count == 1 ? sessions.first?.value : nil) else {
            return ["error": "pass tab (one of \(sessions.keys.sorted()))"]
        }
        switch params["op"] as? String {
        case "kill": return ["killed_pid": Int(session.forceQuit())]
        case "stop": session.suspendForTesting(true)
        case "cont": session.suspendForTesting(false)
        case "start": session.start()
        case "ax": return ["nodes": session.view.accessibility.treeReport]
        case "press":
            // The accessibility route: VoiceOver's press on the mirrored element of `id`.
            guard let id = params["id"] as? Int, let element = session.view.accessibility.element(id) else { return ["error": "no element"] }
            return ["pressed": element.accessibilityPerformPress()]
        case "input":
            // An agent's input, which a build in Preview takes (the person's does not reach it).
            session.agentDriving = true
            defer { session.agentDriving = false }
            if let error = session.view.debugInput(params) { return ["error": error] }
        case "ring": session.view.debugRing((params["on"] as? Bool) ?? true)
        case "resize":
            // Each part of resizing in step on or off, to compare them on screen.
            if let fences = params["fences"] as? Bool { session.resizing.inStep = fences }
            // true: a live resize of the window fences each new size too, as a split moved does.
            if let fences = params["live_fences"] as? Bool { session.resizing.fencesInLiveResize = fences }
            if let top = params["pin_top"] as? Bool { session.view.pinsPictureTop = top }
            // false: a `frame` in a live resize steps at once, as outside one.
            if let waits = params["frame_waits"] as? Bool { session.view.frameNudge.waitsInLiveResize = waits }
            // true: in a live resize at most one size a refresh goes to the helper; false, the default: every size at once.
            if let paces = params["live_pacing"] as? Bool { session.view.sizePacer.pacesLiveResize = paces }
            // The helper's time to draw each size in step; 0: a frame of the pane's screen.
            if let budget = (params["budget_ms"] as? NSNumber)?.doubleValue { session.resizing.budget = budget > 0 ? .milliseconds(budget) : nil }
        case "sweep":
            let seconds = (params["seconds"] as? NSNumber)?.doubleValue ?? 6, period = (params["period"] as? NSNumber)?.doubleValue ?? 2
            if let error = session.view.debugSweep(seconds: seconds, period: period) { return ["error": error] }
        default: break
        }
        return session.report.merging(["screen_rect": session.view.debugScreenRect]) { state, _ in state }
    }
    #endif
}
