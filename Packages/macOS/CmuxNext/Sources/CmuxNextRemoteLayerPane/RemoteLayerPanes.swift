public import AppKit
public import CmuxNextTabs
public import CmuxRemoteLayerWire
import Foundation

/// Every any-content pane of the app, by tab key: their sessions, the helpers tabs about to open will show, and the
/// control socket's reads and checks. The App's page provider forwards to it.
@MainActor
public final class RemoteLayerPanes {
    public enum OpenError: Error, CustomStringConvertible {
        case noSource
        public var description: String { "pass path, socket, sample or empty" }
    }

    public private(set) var sessions: [String: RemoteLayerPaneSession] = [:]
    /// One process/socket per helper route. Pane sessions register surfaces on
    /// this runtime instead of launching a helper for every tab.
    var runtimes: [String: RemoteLayerHelperRuntime] = [:]
    /// Tabs about to be made, with their helper: restored ones wait for the person. `once`: the person's word, on the
    /// card `remoteLayer.open` showed, for the first start of an added helper whose code is not sealed.
    private var pending: [String: (source: RemoteLayerHelperSource?, restored: Bool, once: RemoteLayerHelperSigner?)] = [:]
    /// The person's word for one start of the helper of the tab `remoteLayer.open` opens now (``opening(once:_:)``).
    private var openingOnce: RemoteLayerHelperSigner?
    /// A tab's title or icon changed (by its key).
    public var onTabChange: ((String) -> Void)?
    /// The id `cmux tab` commands know tab `key` by, its store tab's (the App's; nil for an app-only tab, whose key is
    /// its id, or before the daemon made it). `remoteLayer.state` prints it as `store_tab`, and every `tab` parameter
    /// takes it, so `cmux tab <store_tab> close` closes the tab `helper open` opened.
    public var storeTabID: (String) -> String? = { _ in nil }
    /// The helpers its panes started that are running now: the control socket's `cmuxOnly` mode refuses them and
    /// all they start (``RemoteLayerHelperPIDs``). Read from any thread.
    public nonisolated let helpers = RemoteLayerHelperPIDs()
    /// The helpers the person added: the only code a pane starts or reaches (PROTOCOL.md, "Which helpers cmux shows").
    public nonisolated let approvals: RemoteLayerHelperApprovals
    /// cmux's approval card, the one way code joins ``approvals``.
    public let prompt = RemoteLayerApprovalPrompt()
    /// cmux's own code (this app, a DEV build's sample), by its signature: part of cmux and never added.
    nonisolated let ownCode: RemoteLayerOwnCode
    /// This cmux as another cmux's helper, when started so (``RemoteLayerEmbeddedApp``): only this app's code may show
    /// it (``ownCode``).
    public let embedded: RemoteLayerEmbeddedApp
    /// Surface requests are surfaced to the app's tab host, which chooses the
    /// workspace and tab that should contain the requested pane.
    public var onSurfaceRequest: ((RemoteLayerHelperRuntime, RemoteLayerMessage.SurfaceRequest) -> Void)?
    /// Each tab's helper icon and the app it is of, read off the main thread once its app is known (one image per tab:
    /// the strip compares icons by identity).
    private(set) var icons: [String: (app: String, image: TabImage)] = [:]

    public init(approvals: RemoteLayerHelperApprovals = RemoteLayerHelperApprovals(storage: .memory()), ownCode: RemoteLayerOwnCode = .none) {
        self.approvals = approvals
        self.ownCode = ownCode
        embedded = RemoteLayerEmbeddedApp(ownCode: ownCode)
        // task-owner: this launch hook belongs to the pane owner for the app's lifetime.
        Task { [weak self] in _ = await self?.startBackgroundHelpers() }
    }

    public var defaultTitle: String { RemoteLayerStrings.tabTitle }

    /// Starts added helpers that opt into `CMUXHelperBackground`. This is the
    /// launch hook used by the app after its control socket is ready. A helper
    /// with no pane still receives the same access facts and can request its
    /// first surface later.
    @discardableResult
    public func startBackgroundHelpers(openAtLaunch: Bool = true) async -> [String] {
        guard openAtLaunch else { return [] }
        var started: [String] = []
        let launcher = RemoteLayerHelperLauncher(running: helpers, approvals: approvals, ownCode: ownCode)
        for entry in await approvals.all() {
            guard case .success(let code) = RemoteLayerCode.file(entry.path), code.background else { continue }
            let source = RemoteLayerHelperSource.launch(path: entry.path, arguments: [])
            let runtime = runtime(for: source, launcher: launcher)
            do {
                try await runtime.startInBackground()
                started.append(entry.id)
            } catch {
                // The approval card and a later pane start report the detailed
                // failure. One unavailable background helper must not block cmux.
            }
        }
        return started
    }

    /// Broadcasts an app lifecycle event to every helper, including helpers
    /// that currently have no pane.
    public func notifyHelpers(_ lifecycle: RemoteLayerMessage.Lifecycle) {
        for runtime in runtimes.values { runtime.notify(lifecycle) }
    }

    /// Applies a visibility state to every currently materialized pane. A
    /// session that has not opened its surface yet will send its state when it
    /// starts, so this is safe during app and workspace transitions.
    public func setSurfaceStates(_ state: RemoteLayerMessage.SurfaceStateValue,
                                 reason: RemoteLayerMessage.SurfaceStateReason) {
        for session in sessions.values { session.setSurfaceState(state, reason: reason) }
    }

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

    /// Tab `key`, about to open, shows `source` (nil: the empty pane).
    public func prepare(_ key: String, source: RemoteLayerHelperSource?) {
        pending[key] = (source, false, openingOnce)
        openingOnce = nil
        readIcon(key, source: source)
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
    public func icon(for key: String) -> TabImage? { icons[key]?.image }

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
            icons[key] = (app, TabImage(image))
            onTabChange?(key)
        }
    }

    /// A store tab came back with `route`: its helper waits for the person (a route never starts a program by itself).
    public func restore(_ route: String, for key: String) {
        pending[key] = (RemoteLayerHelperSource(route: route), true, nil)
        readIcon(key, source: pending[key]?.source)
    }

    /// The tab's session, made on its first show.
    public func session(for key: String) -> RemoteLayerPaneSession {
        if let session = sessions[key] { return session }
        let start = pending.removeValue(forKey: key)
        let launcher = RemoteLayerHelperLauncher(running: helpers, approvals: approvals, ownCode: ownCode)
        let runtime = start?.source.map { runtime(for: $0, launcher: launcher) }
        let session = RemoteLayerPaneSession(source: start?.source, restored: start?.restored ?? false,
                                             launcher: launcher, once: start?.once, runtime: runtime)
        session.onTitle = { [weak self] _ in self?.onTabChange?(key) }
        session.onApp = { [weak self] app in self?.readIcon(key, app: app) }
        session.onBlocked = { [weak self, weak session] block in
            guard let self, let session else { return }
            blocked(block, session: session)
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
        return session
    }

    private func runtime(for source: RemoteLayerHelperSource, launcher: RemoteLayerHelperLauncher) -> RemoteLayerHelperRuntime {
        // Launch arguments belong to a surface. The helper executable (or
        // listening socket) is the process identity, so panes with different
        // surface arguments still share one supervised runtime.
        let key: String = switch source {
        case .launch(let path, _): "launch:" + path
        case .attach(let socket): "attach:" + socket
        }
        if let existing = runtimes[key] { return existing }
        let runtime = RemoteLayerHelperRuntime(source: source, launcher: launcher)
        runtime.onSurfaceRequest = { [weak self, weak runtime] request in
            guard let self, let runtime else { return }
            self.onSurfaceRequest?(runtime, request)
        }
        runtimes[key] = runtime
        return runtime
    }

    public func title(for key: String) -> String {
        sessions[key]?.tabTitle ?? pending[key]?.source?.displayName ?? defaultTitle
    }

    public func route(for key: String) -> String? { (sessions[key]?.source ?? pending[key]?.source)?.route }

    public func title(forRoute route: String) -> String? { RemoteLayerHelperSource(route: route)?.displayName }

    /// The tab closed: its helper is asked to quit, then ended.
    public func close(_ key: String) {
        sessions.removeValue(forKey: key)?.close()
        pending.removeValue(forKey: key)
        icons.removeValue(forKey: key)
    }

    /// The tab `tab` names, by its key (`helper open`'s `tab`) or its store tab's id (`store_tab`, `cmux tab list`'s).
    func session(named tab: String) -> (key: String, session: RemoteLayerPaneSession)? {
        if let session = sessions[tab] { return (tab, session) }
        return sessions.first { storeTabID($0.key) == tab }.map { ($0.key, $0.value) }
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
        report["store_tab"] = storeTabID(key) ?? NSNull()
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
