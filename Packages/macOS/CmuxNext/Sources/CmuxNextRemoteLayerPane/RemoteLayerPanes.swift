public import AppKit
public import CmuxNextTabs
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
    /// Tabs about to be made, with their helper: restored ones wait for the person.
    private var pending: [String: (source: RemoteLayerHelperSource?, restored: Bool)] = [:]
    /// A tab's title or icon changed (by its key).
    public var onTabChange: ((String) -> Void)?
    /// The helpers its panes started that are running now: the control socket's `cmuxOnly` mode refuses them and
    /// all they start (``RemoteLayerHelperPIDs``). Read from any thread.
    public nonisolated let helpers = RemoteLayerHelperPIDs()
    /// The helpers the person added: the only code a pane starts or reaches (PROTOCOL.md, "Which helpers cmux shows").
    public nonisolated let approvals: RemoteLayerHelperApprovals
    /// cmux's approval card, the one way code joins ``approvals``.
    public let prompt = RemoteLayerApprovalPrompt()
    /// cmux's own code (this app, a DEV build's sample), by its signature: part of cmux and never added.
    nonisolated let ownCode: RemoteLayerOwnCode
    /// This cmux as another cmux's helper, when started so (``RemoteLayerEmbeddedApp``).
    public let embedded = RemoteLayerEmbeddedApp()
    /// Each tab's helper icon and the app it is of, read off the main thread once its app is known (one image per tab:
    /// the strip compares icons by identity).
    private(set) var icons: [String: (app: String, image: TabImage)] = [:]

    public init(approvals: RemoteLayerHelperApprovals = RemoteLayerHelperApprovals(storage: .memory()), ownCode: RemoteLayerOwnCode = .none) {
        self.approvals = approvals
        self.ownCode = ownCode
    }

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

    /// Tab `key`, about to open, shows `source` (nil: the empty pane).
    public func prepare(_ key: String, source: RemoteLayerHelperSource?) {
        pending[key] = (source, false)
        readIcon(key, source: source)
    }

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
        pending[key] = (RemoteLayerHelperSource(route: route), true)
        readIcon(key, source: pending[key]?.source)
    }

    /// The tab's session, made on its first show.
    public func session(for key: String) -> RemoteLayerPaneSession {
        if let session = sessions[key] { return session }
        let start = pending.removeValue(forKey: key)
        let session = RemoteLayerPaneSession(source: start?.source, restored: start?.restored ?? false,
                                             launcher: RemoteLayerHelperLauncher(running: helpers, approvals: approvals, ownCode: ownCode))
        session.onTitle = { [weak self] _ in self?.onTabChange?(key) }
        session.onApp = { [weak self] app in self?.readIcon(key, app: app) }
        session.onBlocked = { [weak self, weak session] block in
            guard let self, let session else { return }
            blocked(block, session: session)
        }
        session.onUseBuild = { [weak self, weak session] build, event in
            guard let self, let session else { return }
            useBuild(build, event: event, session: session)
        }
        sessions[key] = session
        return session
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

    /// `remoteLayer.state`: one tab's, or every tab's.
    public func state(tab: String?) -> [String: Any] {
        if let tab {
            guard let session = sessions[tab] else { return ["error": "no remote layer tab \(tab)"] }
            return session.report
        }
        return ["tabs": Dictionary(uniqueKeysWithValues: sessions.map { ($0.key, $0.value.report) })]
    }

    #if DEBUG
    /// `debug.remote_layer {tab?, op}`: `kill`, `stop`, `cont`, `start`, `ax`, `press {id}`, `input {event, ...}`,
    /// `ring {on}`, `sweep {seconds, period}`, `resize {fences, live_fences, pin_top, budget_ms, frame_waits, live_pacing,
    /// live_predict, predict_fence, predict_fence_hits, predict_lead_ms, predict_margin_ms, predict_max_ahead,
    /// live_commit_send, commit_phase}`, `resize_log {on}`. The reply is the tab's state with the pane's `screen_rect`.
    public func debug(_ params: [String: Any]) -> [String: Any] {
        guard let session = (params["tab"] as? String).flatMap({ sessions[$0] }) ?? (sessions.count == 1 ? sessions.first?.value : nil) else {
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
            // true: in a live resize the helper gets the size the pane will have at the vsync (RemoteLayerLiveSizePredictor).
            let predictor = session.view.sizePredictor
            if let predicts = params["live_predict"] as? Bool { predictor.predicts = predicts }
            if let fences = params["predict_fence"] as? Bool { predictor.fencesCorrections = fences }
            if let fences = params["predict_fence_hits"] as? Bool { predictor.fencesHits = fences }
            // true: in a live resize a size goes when cmux's window commits it (RemoteLayerCommitSend).
            if let commit = params["live_commit_send"] as? Bool { session.view.commitSend.sends = commit }
            if let phase = (params["commit_phase"] as? NSNumber)?.intValue, phase == 1 || phase == 2 {
                session.view.commitSend.phase = UInt32(phase)
            }
            if let lead = (params["predict_lead_ms"] as? NSNumber)?.doubleValue { predictor.lead = UInt64(max(lead, 0) * 1e6) }
            if let margin = (params["predict_margin_ms"] as? NSNumber)?.doubleValue { predictor.commitMargin = UInt64(max(margin, 0) * 1e6) }
            if let ahead = (params["predict_max_ahead"] as? NSNumber)?.intValue { predictor.maxAhead = max(ahead, 0) }
        case "resize_log":
            // Each resize step and picture since the last call (and recording on or off with `on`).
            let log = session.view.resizeLog
            let entries = log.take()
            if let on = params["on"] as? Bool { log.records = on }
            return ["entries": entries, "recording": log.records]
        case "sweep":
            let seconds = (params["seconds"] as? NSNumber)?.doubleValue ?? 6, period = (params["period"] as? NSNumber)?.doubleValue ?? 2
            if let error = session.view.debugSweep(seconds: seconds, period: period) { return ["error": error] }
        default: break
        }
        return session.report.merging(["screen_rect": session.view.debugScreenRect]) { state, _ in state }
    }
    #endif
}
