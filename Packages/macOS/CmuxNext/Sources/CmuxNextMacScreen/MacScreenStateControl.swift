import AppKit
import CmuxNextCompat
public import CmuxNextControl
import CmuxNextDevices
import CmuxNextRemoteView
import Foundation
import QuartzCore
import CmuxNextSettings

/// `mac_screen.state` (every build; `cmux app mac-screens [--tab TAB]`): one row per Mac Screen
/// tab showing one of the user's devices, read-only, for checking how fast a viewer is:
/// - `tab`, `store_tab` (the tab's id in `cmux tab` commands, when its pane's daemon holds it),
///   `device_id`, `device` (the tab's name for it);
/// - `state`: where the tab is, from the hub's request to the picture (``stateName(hub:session:hasFrame:)``):
///   `idle` (the Connect card), `requesting`, `waiting_for_approval`, `connecting`, `waiting_for_frame`,
///   `viewing`, `failed`, `declined`, `refused`, `revoked`, `ended`; `hub_phase` and `scope` (`view`, `full`)
///   are the hub's own, as is `hub_reason` (why the hub revoked or ended the session); `error` is the text the tab's card says for a failure, refusal or end (null otherwise);
/// - `phase` (`connecting`, `connected`, `failed`, `ended`; null with no session), `connected`,
///   `has_frame` (a picture is up in this connection), `path` (Direct, Relayed, ...);
/// - `started_by`: who started the view without a person's click (the agent session's title or the
///   calling app, else `agent`), null for a tab a person opened or one waiting at the Connect card;
/// - `waits_to_show` (a scope is held until the tab is shown, so nothing was asked of the hub yet);
/// - `connect_started_at` (ISO 8601, when this session's connect began) and `first_frame_ms`
///   (from it to the first decoded frame reaching the screen; null until then);
/// - `fps`, `target_fps`, `rtt_ms` (latest), `frames_decoded`, `frames_dropped` (frames the other
///   Mac numbered that never showed here), `frame` (the stream's pixel size);
/// - `host_frames` (the frames the host says it sent) and `host_stats_age_ms` (since its last `stats` line;
///   it sends one every two seconds even on a still screen): a fresh line with `host_frames` no more than
///   `frames_decoded` plus `frames_dropped` reads as a screen that did not change (`screen_still` true),
///   frames the host sent that never decoded as a stall; null before the host's first line;
/// - `rtt_ms_window`, `frame_interval_ms` and `present_ms` (decoded to shown): {count, p50, p95,
///   max} over the last 60 round trips and 120 frames; null before the first sample.
/// - `window_pid`, `window_id` (the pane's window, for a screen capture of it to time the presented
///   frame: screen-share-vs.py `--app-viewer`), `window_on_primary_display`; `hub_session` and
///   `session_scope` (the hub's session id and the scope it streams), `hub_approval` (`permission` when a
///   stored permission approved the last request with no one on the host acting, `requested` when the host
///   was asked; null before an answer or from an older hub), `transport` (the stream's carrier).
/// And `hub` (``hubStateRow``): this Mac's device hub, whether it runs, is registered and shares.
/// And `pending`: null when the main actor read this answer now; `main_actor` when it did not answer within
/// ``MacScreenPages/stateAnswerBound`` and the answer is the last one it gave (`cached_age_ms`, null with
/// none yet: then `tabs` is empty and `hub` null), so the socket answers while the main thread is busy.
/// No credential, no device address, no pixel of the screen. Nothing here connects, disconnects or
/// sends input: those stay the person's clicks in the pane (and `debug.mac_screen` in DEV builds).
extension MacScreenPages {
    /// The methods every build registers. The CLI's `app mac-screens` reads the first
    /// (`MAC_SCREENS_METHOD` in cmux-tui's cli/app.rs; a test holds the two equal).
    /// The second, `mac_screen.replay` {path, tab?, loops?, presenter?}, plays a recorded screen share into a Screen
    /// Sharing tab with no peer (`cmux app mac-screen-replay`, ``replayAnswer(_:)``).
    nonisolated public static let releaseMethods = ["mac_screen.state", "mac_screen.replay"]

    /// Registers ``releaseMethods`` (every build) and `debug.mac_screen` (DEV builds;
    /// ``registerDebug(on:openTab:)`` says what `openTab` does).
    public func registerControl(on router: ControlRouter?, openTab: @escaping @MainActor (MacScreenRecord, String?) -> String?) {
        registerState(on: router)
        registerDebug(on: router, openTab: openTab)
    }

    /// Registers ``releaseMethods`` (Release and DEV builds alike).
    public func registerState(on router: ControlRouter?) {
        router?.register([
            .async(Self.releaseMethods[0]) { [weak self] call in
                guard let self else { return .null }
                // The main actor reads the tabs; a busy main thread (a long frame, Chromium's start, whose time
                // the request deadline does not count) left the CLI with no answer at all (its 5 s read). The
                // answer comes within its own bound: the main actor's, else its last one, saying so.
                let cache = stateCache
                let fresh = await Self.answerWithin(Self.stateAnswerBound) { [weak self] in
                    guard let self else { return nil }
                    let answer = await stateAnswer([:])
                    cache.store(answer)
                    return answer
                }
                return Self.stateReply(fresh.map { ($0, nil) } ?? cache.cached(), tab: call.params["tab"]?.stringValue, fresh: fresh != nil)
            },
            .async(Self.releaseMethods[1]) { [weak self] call in
                guard let self else { return .null }
                return await replayAnswer(call.params)
            },
        ])
    }

    /// `tab` names the tab by its provider key or its store tab id (`cmux tab` commands' id).
    func stateAnswer(_ params: [String: JSONValue]) -> JSONValue {
        let only = params["tab"]?.stringValue
        let rows = tabs.values
            .filter { ($0.pane != nil || !$0.record.isHome) && (only == nil || $0.key == only || events.storeTabID($0.key) == only) }
            .sorted { $0.key < $1.key }
            .map { tab in
                guard case var .object(row) = Self.stateRow(tab) else { return Self.stateRow(tab) }
                row["store_tab"] = events.storeTabID(tab.key).map(JSONValue.string) ?? .null
                return .object(row)
            }
        return ["tabs": .array(rows), "hub": hubStateRow]
    }

    /// How long `mac_screen.state` waits for the main actor before it answers from its last answer: under the
    /// control plane's 2 s deadline and the CLI's 5 s read.
    nonisolated static let stateAnswerBound: Duration = .milliseconds(1500)

    /// `answer` (the full answer, every tab) as a reply: only the row for `tab` (its key or store tab id) when
    /// named, and `pending`: null when `fresh`, else `main_actor` with the cached answer's age.
    nonisolated static func stateReply(_ answer: (answer: JSONValue, ageMs: Double?), tab: String?, fresh: Bool) -> JSONValue {
        var object = answer.answer.objectValue ?? ["tabs": .array([]), "hub": .null]
        if let tab, let rows = object["tabs"]?.arrayValue {
            object["tabs"] = .array(rows.filter { row in
                row.objectValue?["tab"]?.stringValue == tab || row.objectValue?["store_tab"]?.stringValue == tab
            })
        }
        object["pending"] = fresh ? .null : "main_actor"
        if !fresh { object["cached_age_ms"] = answer.ageMs.map(JSONValue.number) ?? .null }
        return .object(object)
    }

    /// `read`'s value when it comes within `bound`, else nil at once; `read` runs on and its value is dropped
    /// (a task group would wait for it: a main-actor hop cannot be cancelled).
    nonisolated static func answerWithin(_ bound: Duration, _ read: @escaping @Sendable () async -> JSONValue?) async -> JSONValue? {
        let first = FirstAnswer()
        return await withCheckedContinuation { continuation in
            first.begin(continuation)
            let timer = Task {
                // wakeup-allow: one-shot answer bound, cancelled when the main actor answers
                do { try await Task.sleep(for: bound) } catch { return }
                first.finish(nil)
            }
            Task {
                let value = await read()
                first.finish(value)
                timer.cancel()
            }
        }
    }

    /// `mac_screen.replay` (every build): plays the movie at `path` (an MP4 the toolbar's Record wrote, or any
    /// H.264 or HEVC movie) `loops` times through a Screen Sharing tab's decoder and presenter, with no
    /// peer, so `mac_screen.state` reads that pane's Decode and Present (goal screen-share-viewer-present).
    /// `tab` names the tab (its key or store id); without it, a tab on the home page. The tab's home page
    /// gives way to the replay; Home or closing the tab ends it. Nothing connects or sends input.
    func replayAnswer(_ params: [String: JSONValue]) async -> JSONValue {
        guard let path = params["path"]?.stringValue, !path.isEmpty else { return ["error": "path names a movie file"] }
        let only = params["tab"]?.stringValue
        let tab = tabs.values.sorted { $0.key < $1.key }.first { tab in
            if let only { return tab.key == only || events.storeTabID(tab.key) == only }
            return tab.record.isHome && tab.pane == nil
        }
        guard let tab else { return ["error": "no Screen Sharing tab to play into (open one: cmux tab new-mac-screen)"] }
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        let source: RemoteMovieReplaySource
        do {
            source = try await RemoteMovieReplaySource.load(url, loops: max(1, params["loops"]?.intValue ?? 1))
        } catch {
            return ["error": .string("could not read \(url.lastPathComponent): \(error)")]
        }
        let key = tab.key
        // `presenter` (metal, displayLinked, layerContents) picks the pane's presenter, the app pane's A/B
        // (scripts/cmux-next/app-pane-latency.py); without it, the Screen Sharing pane's own (metal).
        let presenter = params["presenter"]?.stringValue.flatMap(RemotePresenterKind.init(rawValue:)) ?? .metal
        let pane = MacScreenPane(replay: source, name: url.lastPathComponent, preferences: defaultPreferences,
                                 presenterKind: presenter)
        pane.handlers.closeTab = { [weak self] in self?.events.closeTab(key) }
        pane.handlers.openHome = { [weak self] in self?.replace(key, with: MacScreenRecord(macID: nil)) }
        tab.install(pane)
        events.titleChanged(key)
        return ["tab": .string(key), "store_tab": events.storeTabID(key).map(JSONValue.string) ?? .null,
                "samples": .number(Double(source.samples.count)), "loops": .number(Double(source.loops)),
                "frame": .string("\(source.width)x\(source.height)"), "presenter": .string(pane.view.presenter.kind.rawValue)]
    }

    /// This Mac's device hub as `mac_screen.state` reads it (every build): whether it runs, and
    /// with it this device, whether it shares its screen, the hub link and the user's devices, so
    /// a Release build says why a Mac is not listed or not shareable without DEV tools (CMUX-572).
    /// Ids, names and states only: no key, ticket, token or relay secret.
    var hubStateRow: JSONValue {
        var row: [String: JSONValue] = [
            "configured": .bool(hubConfigured), "running": .bool(hub != nil),
            "startup_error": hubStartupError.map(JSONValue.string) ?? .null,
            // With no hub, the device list draws Sign In only when neither of these holds; either one draws
            // "Loading your devices…" with no button (MacScreenHomeSnapshot.setupDevices). connection-reconnect
            // runs 46314021916 and 46315089775 read a restored device list with no hub and only Close Tab.
            "restoring": .bool(hubRestoring), "connecting": .bool(hubConnecting),
        ]
        guard let hub else { return .object(row) }
        let me = hub.identity.id
        row["status"] = .string(Self.hubStatusName(hub.status))
        row["connection"] = .string(Self.connectionName(hub.connection))
        // Why the last socket attempt failed (a timeout, a refused upgrade's status): a row that reads
        // "reconnecting" for minutes says what to fix, not only that its socket is down.
        row["connection_detail"] = Self.connectionDetail(hub.connection).map(JSONValue.string) ?? .null
        row["this_device"] = .string(me)
        row["registered"] = .bool(hub.thisDevice != nil)
        row["sharing"] = .bool(hubHost.isSharing)
        row["served_by_cmux_remote"] = .bool(remoteHosted)
        row["last_error"] = hub.lastError.map { .string($0.description) } ?? .null
        row["devices"] = .array(hub.devices.sorted { $0.name < $1.name }.map { device in
            ["id": .string(device.id), "name": .string(device.name),
             "platform": device.platform.map { .string($0.rawValue) } ?? .null,
             "online": .bool(device.online), "shared": .bool(device.macScreenShared), "this": .bool(device.id == me)]
        })
        return .object(row)
    }

    static func hubStatusName(_ status: DeviceHub.Status) -> String {
        switch status {
        case .idle: "idle"
        case .starting: "starting"
        case .ready: "ready"
        case .failed: "failed"
        }
    }

    static func connectionName(_ state: DeviceHubSocket.State) -> String {
        switch state {
        case .disconnected: "disconnected"
        case .connecting: "connecting"
        case .connected: "connected"
        case .reconnecting: "reconnecting"
        case .replaced: "replaced"
        case .removed: "removed"
        case .signedOut: "signed_out"
        }
    }

    /// The failure a `.reconnecting` socket recorded for its last attempt; nil in every other state.
    static func connectionDetail(_ state: DeviceHubSocket.State) -> String? {
        if case let .reconnecting(failure) = state { return String(failure.prefix(300)) }
        return nil
    }

    static func stateRow(_ tab: MacScreenTab) -> JSONValue {
        var row: [String: JSONValue] = [
            "tab": .string(tab.key),
            "device_id": tab.record.deviceID.map(JSONValue.string) ?? .null,
            "device": .string(tab.title),
            "phase": .null, "connected": false, "has_frame": false,
            "connect_started_at": .null, "first_frame_ms": .null,
            "state": .string("not_started"), "hub_phase": .null, "scope": .null, "error": .null,
        ]
        guard let pane = tab.pane else { return .object(row) }
        row["has_frame"] = .bool(pane.model.hasFrame)
        row["started_by"] = pane.model.startedBy.map { .string($0.stateValue) } ?? .null
        let hubPhase = pane.model.hub?.phase
        row["state"] = .string(stateName(hub: hubPhase, session: pane.session?.phase, hasFrame: pane.model.hasFrame))
        row["hub_phase"] = hubPhase.map { .string(hubPhaseName($0)) } ?? .null
        row["hub_reason"] = hubPhase.flatMap(Self.hubReason).map(JSONValue.string) ?? .null
        row["scope"] = hubPhase.flatMap(Self.scope).map { .string($0.rawValue) } ?? .null
        row["error"] = errorText(pane.model).map(JSONValue.string) ?? .null
        // Waiting for Connect to show: the hub holds a scope to resume.
        row["waits_to_show"] = .bool(pane.model.hub?.resumeScope != nil)
        row.merge(windowFields(pane.view.window)) { $1 }
        row["hub_session"] = pane.model.hub?.phase.sessionID.map(JSONValue.string) ?? .null
        row["session_scope"] = pane.model.hub?.phase.streamingScope.map { .string($0.rawValue) } ?? .null
        row["hub_approval"] = pane.model.hub?.hubApproval.map(JSONValue.string) ?? .null
        guard let session = pane.session else { return .object(row) }
        // A session that never connected sits in its initial `.ended`: no stream, not one that ended.
        let started = session.timings.startedAt != nil || session.phase != .ended
        row["phase"] = started ? .string(phaseName(session.phase)) : .null
        row["connected"] = .bool(session.phase == .connected)
        // Where a connect is (no_answer, no_link, no_frame, shown), and where one that timed out stopped.
        row["connect_stage"] = .string(session.connectStage.name)
        row["timed_out_at"] = session.timedOutStage.map { .string($0.name) } ?? .null
        // Why it failed, in the words of the side that knew (the host's grant, display list or helper; this Mac's link).
        // The card's cause: the session's own, else the host's reason the hub carried (`failed: <reason>`).
        row["failure"] = switch pane.model.failureCause {
        case let .host(reason)?: ["by": "host", "reason": .string(reason)]
        case let .link(reason)?: ["by": "link", "reason": .string(reason)]
        case nil: .null
        }
        row["path"] = .string(session.streamPath)
        row["transport"] = session.transportCarrier.map(JSONValue.string) ?? .null
        let timings = session.timings
        row["connect_started_at"] = timings.startedAt.map { .string($0.formatted(.iso8601)) } ?? .null
        row["first_frame_ms"] = timings.firstFrameMs.map(JSONValue.number) ?? .null
        // Connect start to the end of each stage passed (answer, link, frame), on a connected read too.
        row["connect_stage_ms"] = .object(Dictionary(uniqueKeysWithValues: timings.stageMs.map { ($0.key.timingKey, JSONValue.number($0.value)) }))
        let stats = session.stats
        row["fps"] = .number((stats.fps * 10).rounded() / 10)
        row["target_fps"] = stats.targetFps.map { .number(Double($0)) } ?? .null
        row["rtt_ms"] = stats.latencyMs.map(JSONValue.number) ?? .null
        // The pane hears of presented frames in batches of 15; the batch not yet heard counts too,
        // or a still screen's last frames read as never decoded (`screen_still` false).
        let decoded = stats.framesDecoded + Double(session.frameCounter?.uncounted ?? 0)
        row["frames_decoded"] = .number(decoded)
        row["frames_dropped"] = .number(stats.framesDropped)
        row["host_frames"] = stats.hostFrames.map(JSONValue.number) ?? .null
        let hostStatsAge = stats.hostStatsAt.map { (Date().timeIntervalSince($0) * 1000).rounded() }
        row["host_stats_age_ms"] = hostStatsAge.map(JSONValue.number) ?? .null
        row["screen_still"] = Self.screenStill(
            hostFrames: stats.hostFrames, hostStatsAgeMs: hostStatsAge,
            decoded: decoded, dropped: stats.framesDropped
        ).map(JSONValue.bool) ?? .null
        row["frame"] = .string("\(Int(session.frameSize.width))x\(Int(session.frameSize.height))")
        row["rtt_ms_window"] = summary(timings.rtt)
        let frames = session.frameCounter?.timings
        row["frame_interval_ms"] = frames.map { summary($0.intervals) } ?? .null
        row["present_ms"] = frames.map { summary($0.present) } ?? .null
        // The viewer's stages to the glass (design D8): Decode, Present and the two together.
        row["decode_ms"] = frames.map { summary($0.decode) } ?? .null
        row["glass_ms"] = frames.map { summary($0.glass) } ?? .null
        row["decode_present_ms"] = frames.map { summary($0.decodePresent) } ?? .null
        // The picture's content: luma variance of the first sampled frame and the newest (0 is a flat picture).
        row["first_luma_variance"] = frames?.firstLumaVariance.map { .number(($0 * 10).rounded() / 10) } ?? .null
        row["luma_variance"] = frames?.lumaVariance.map { .number(($0 * 10).rounded() / 10) } ?? .null
        // Frames macOS never put on the glass (no presented time): left out of the two above.
        row["unpresented_frames"] = frames.map { .number(Double($0.unpresented)) } ?? .null
        row["misordered_frames"] = frames.map { .number(Double($0.misordered)) } ?? .null
        return .object(row)
    }

    /// The pane's window as a screen capture finds it: this process and the window number, and whether it
    /// sits wholly on the main display (a capture of display 1 sees it). Null with no window on screen.
    static func windowFields(_ window: NSWindow?) -> [String: JSONValue] {
        guard let window, window.windowNumber > 0 else {
            return ["window_pid": .null, "window_id": .null, "window_on_primary_display": false]
        }
        let main = NSScreen.screens.first { screenID($0) == CGMainDisplayID() }
        let onMain = main.map { screenID(window.screen) == CGMainDisplayID() && $0.frame.contains(window.frame) } ?? false
        // The rest says why a window on the main display can still get no presented time from macOS (every
        // drawable's handler reports 0): ordered out, covered, on another Space, see-through, app not active.
        return ["window_pid": .number(Double(ProcessInfo.processInfo.processIdentifier)),
                "window_id": .number(Double(window.windowNumber)), "window_on_primary_display": .bool(onMain),
                "window_frame_points": .string(NSStringFromRect(window.frame)),
                "primary_screen_frame_points": main.map { .string(NSStringFromRect($0.frame)) } ?? .null,
                "window_visible": .bool(window.isVisible),
                "window_occluded": .bool(!window.occlusionState.contains(.visible)),
                "window_on_active_space": .bool(window.isOnActiveSpace),
                "window_miniaturized": .bool(window.isMiniaturized),
                "window_alpha": .number(Double(window.alphaValue)),
                "window_level": .number(Double(window.level.rawValue)),
                "app_active": .bool(NSApp.isActive),
                "metal_layers": .array(metalLayers(in: window.contentView?.layer).map { (layer: CAMetalLayer) -> JSONValue in
                    .object(["display_sync": .bool(layer.displaySyncEnabled), "hidden": .bool(layer.isHidden),
                             "opacity": .number(Double(layer.opacity)),
                             "drawable_size": .string(NSStringFromSize(layer.drawableSize))])
                })]
    }

    /// Every `CAMetalLayer` under `layer`: whether each one is composited (display sync on, not hidden, opaque enough).
    private static func metalLayers(in layer: CALayer?) -> [CAMetalLayer] {
        guard let layer else { return [] }
        let own = (layer as? CAMetalLayer).map { [$0] } ?? []
        return own + (layer.sublayers ?? []).flatMap { metalLayers(in: $0) }
    }

    private static func screenID(_ screen: NSScreen?) -> CGDirectDisplayID? {
        (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map { CGDirectDisplayID($0.uint32Value) }
    }

    /// `screen_still`: the host's last `stats` line is fresh (inside its two-second still-screen heartbeat,
    /// with slack) and every frame it counted arrived here, decoded or dropped, so there is nothing new to
    /// show. False is frames the host sent that never arrived, or a host gone quiet. Nil before its first line.
    nonisolated static func screenStill(hostFrames: Double?, hostStatsAgeMs: Double?, decoded: Double, dropped: Double) -> Bool? {
        guard let hostFrames, let hostStatsAgeMs else { return nil }
        return hostStatsAgeMs < 5000 && hostFrames <= decoded + dropped
    }

    private static func summary(_ samples: MacScreenRollingSamples) -> JSONValue {
        guard let summary = samples.summary else { return .null }
        func ms(_ value: Double) -> JSONValue { .number((value * 10).rounded() / 10) }
        return ["count": .number(Double(summary.count)), "p50": ms(summary.p50), "p95": ms(summary.p95), "max": ms(summary.max)]
    }

    /// The tab's one state: the hub's phase until its stream runs, then the session's, and `viewing`
    /// only once a picture is up (`waiting_for_frame` while connected without one).
    static func stateName(hub: MacScreenHubPhase?, session: MacScreenSession.Phase?, hasFrame: Bool) -> String {
        switch hub {
        case .idle?: return "idle"
        case .requesting?: return "requesting"
        case .waitingForApproval?: return "waiting_for_approval"
        case .approved?: return "connecting"
        case .streamFailed?: return "failed"
        case .declined?: return "declined"
        case .refused?: return "refused"
        case .revoked?: return "revoked"
        case .ended?: return "ended"
        case .streaming?, nil: break
        }
        switch session {
        case .connecting?: return "connecting"
        case .connected?: return hasFrame ? "viewing" : "waiting_for_frame"
        case .failed?: return "failed"
        case .ended?: return "ended"
        case nil: return "not_started"
        }
    }

    static func hubPhaseName(_ phase: MacScreenHubPhase) -> String {
        switch phase {
        case .idle: "idle"
        case .requesting: "requesting"
        case .waitingForApproval: "waiting_for_approval"
        case .approved: "approved"
        case .streaming: "streaming"
        case .streamFailed: "stream_failed"
        case .declined: "declined"
        case .refused: "refused"
        case .revoked: "revoked"
        case .ended: "ended"
        }
    }

    /// The hub's own words for why it ended the session (`session.revoked` / `session.ended`'s reason,
    /// with `approve_failed`'s step as `approve_failed:relay`); nil in any other phase.
    nonisolated static func hubReason(_ phase: MacScreenHubPhase) -> String? {
        switch phase {
        case let .revoked(reason), let .ended(reason): reason
        default: nil
        }
    }

    private static func scope(_ phase: MacScreenHubPhase) -> SessionScope? {
        switch phase {
        case let .requesting(scope), let .waitingForApproval(_, scope), let .approved(_, scope), let .streaming(_, scope),
             let .streamFailed(_, scope), let .declined(scope), let .refused(_, scope): scope
        case .idle, .revoked, .ended: nil
        }
    }

    /// What the tab's card says went wrong (a failure, refusal, decline, revocation or end), as the
    /// person reads it; nil while it connects, streams or waits for Connect, and for the person's own
    /// Disconnect. The card's words only: never the session's free-form message (it can quote the signaling URL).
    static func errorText(_ model: MacScreenPaneModel) -> String? {
        let name = model.name
        let text: String
        switch model.card {
        case .failed?:
            text = model.failedDetail
        case let .hubRefused(refusal, _)?:
            let title = MacScreenCardView.refusedTitle(refusal, host: name)
            let body = MacScreenCardView.refusedBody(refusal, host: name, platform: model.platform)
            text = title + ": " + body
        case .hubDeclined?:
            text = String(format: L.t("macScreen.hub.declinedBody", "%@ declined your request."), name)
        case let .hubRevoked(reason)?, let .hubEnded(reason)?:
            guard reason != .viewerDisconnected else { return nil }
            let detail = MacScreenCardView.failedDetail(model.card, model)
            text = detail.isEmpty ? reason.text(host: name) : detail
        case .hubAccessLowered?:
            text = String(format: L.t("macScreen.hub.loweredBody", "%@ now lets this Mac view its screen but not control it."), name)
        default:
            return nil
        }
        return text.isEmpty ? nil : text
    }

    static func phaseName(_ phase: MacScreenSession.Phase) -> String {
        switch phase {
        case .connecting: "connecting"
        case .connected: "connected"
        case .failed: "failed"
        case .ended: "ended"
        }
    }
}

/// `mac_screen.state`'s last full answer and when the main actor gave it (``MacScreenPages/answerWithin(_:_:)``).
nonisolated final class MacScreenStateCache: Sendable {
    private nonisolated struct Entry: Sendable { var answer: JSONValue; var at: ContinuousClock.Instant }
    private let entry = Mutex<Entry?>(nil)

    func store(_ answer: JSONValue) { entry.withLock { $0 = Entry(answer: answer, at: .now) } }

    /// The last answer and its age in ms; with none yet, no tabs and no hub row.
    func cached() -> (answer: JSONValue, ageMs: Double?) {
        guard let entry = entry.withLock({ $0 }) else { return (["tabs": .array([]), "hub": .null], nil) }
        let age = ContinuousClock.now - entry.at
        return (entry.answer, (Double(age.components.seconds) * 1000 + Double(age.components.attoseconds) / 1e15).rounded())
    }
}

/// The first of {an answer, the bound} resumes the waiter; the other is dropped.
private nonisolated final class FirstAnswer: Sendable {
    private let state = Mutex<CheckedContinuation<JSONValue?, Never>?>(nil)

    func begin(_ continuation: CheckedContinuation<JSONValue?, Never>) { state.withLock { $0 = continuation } }

    func finish(_ value: JSONValue?) {
        let continuation = state.withLock { state -> CheckedContinuation<JSONValue?, Never>? in
            defer { state = nil }
            return state
        }
        continuation?.resume(returning: value)
    }
}
