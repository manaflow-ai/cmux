public import AppKit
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
    /// A tab's title changed (by its key).
    public var onTitle: ((String) -> Void)?
    /// The helpers its panes started that are running now: the control socket's `cmuxOnly` mode refuses them and
    /// all they start (``RemoteLayerHelperPIDs``). Read from any thread.
    public nonisolated let helpers = RemoteLayerHelperPIDs()

    public init() {}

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
    }

    /// A store tab came back with `route`: its helper waits for the person (a route never starts a program by itself).
    public func restore(_ route: String, for key: String) {
        pending[key] = (RemoteLayerHelperSource(route: route), true)
    }

    /// The tab's session, made on its first show.
    public func session(for key: String) -> RemoteLayerPaneSession {
        if let session = sessions[key] { return session }
        let start = pending.removeValue(forKey: key)
        let session = RemoteLayerPaneSession(source: start?.source, restored: start?.restored ?? false,
                                             launcher: RemoteLayerHelperLauncher(running: helpers))
        session.onTitle = { [weak self] _ in self?.onTitle?(key) }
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
    /// `ring {on}`, `sweep {seconds, period}`, `resize {fences, pin_top, budget_ms}`. The reply is the tab's state with
    /// the pane's `screen_rect`.
    public func debug(_ params: [String: Any]) -> [String: Any] {
        guard let session = (params["tab"] as? String).flatMap({ sessions[$0] }) ?? (sessions.count == 1 ? sessions.first?.value : nil) else {
            return ["error": "pass tab (one of \(sessions.keys.sorted()))"]
        }
        switch params["op"] as? String {
        case "kill": return ["killed_pid": Int(session.forceQuit())]
        case "stop": session.suspendForTesting(true)
        case "cont": session.suspendForTesting(false)
        case "start": session.start()
        case "ax": return ["nodes": session.view.accessibility.debugNodes]
        case "press":
            // The accessibility route: VoiceOver's press on the mirrored element of `id`.
            guard let id = params["id"] as? Int, let element = session.view.accessibility.element(id) else { return ["error": "no element"] }
            return ["pressed": element.accessibilityPerformPress()]
        case "input":
            if let error = session.view.debugInput(params) { return ["error": error] }
        case "ring": session.view.debugRing((params["on"] as? Bool) ?? true)
        case "resize":
            // Each part of resizing in step on or off, to compare them on screen.
            if let fences = params["fences"] as? Bool { session.resizing.inStep = fences }
            if let top = params["pin_top"] as? Bool { session.view.pinsPictureTop = top }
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
