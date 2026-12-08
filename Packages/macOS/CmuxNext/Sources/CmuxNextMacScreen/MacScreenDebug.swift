public import CmuxNextControl
public import Foundation
#if DEBUG
import AppKit
import CmuxNextRemoteView
public import CmuxNextSettings
import CmuxScreenKit

/// `debug.mac_screen` (development builds): Mac Screen tabs, for live
/// checks. (Device hub sessions are `debug.device_hub`; link pairing is gone.)
/// - `state` (default): this Mac's sharing permissions, Relay Only, and one
///   row per tab: URL, route, store tab id (null: app-only, not restored),
///   gate, card, phase, path, stats, picture size, displays;
///   `system_shortcuts` (the setting), `system_shortcuts_tap` (the tap is
///   installed) and `accessibility` (this Mac trusts cmux for Accessibility).
/// - `input` {events}: pointer, button and key events into every tab's session, as the pane
///   sends them (no window focus); `sent_ms` is the wall clock when sent, for latency checks.
/// - `open` {url?, pane?}: opens the record at `url` (default the home page) in a new Mac Screen tab.
/// - `display_fps` {fps?, tab?}: the refresh rate each tab (or `tab`)
///   reports to its Mac instead of its display's; no `fps` reports the
///   display's own again. Returns the tabs as `state` does.
/// - `quality` {quality, tab?}: the Quality menu's choice (auto, smooth,
///   low, medium, high) for each tab (or `tab`), as the menu sets it.
///
/// Each streaming row also has `target_fps` (the rate the Mac says it
/// streams at), `display_fps` (the rate this pane reported), and WebRTC's
/// totals `frames_received`, `frames_decoded`, `frames_dropped` and
/// `kilobytes_per_second`.
extension MacScreenPages {
    /// Registers `debug.mac_screen` (development builds; nothing in Release).
    /// `openTab` opens a record in a new Mac Screen tab of the named pane (or
    /// the focused one), unconfirmed, and returns nil, or an error.
    public func registerDebug(on router: ControlRouter?, openTab: @escaping @MainActor (MacScreenRecord, String?) -> String?) {
        router?.register([
            .async("debug.mac_screen") { [weak self] call in
                guard let self else { return .null }
                return await debug(call.params, openTab: openTab)
            },
        ])
    }

    /// `openTab` opens a record in a new Mac Screen tab of the named pane (or the focused one); nil on success, else an error.
    public func debug(_ params: [String: JSONValue], openTab: @MainActor (MacScreenRecord, String?) -> String?) async -> JSONValue {
        let only = params["tab"]?.stringValue
        let tabs = self.tabs.values.filter { only == nil || $0.key == only }.sorted { $0.key < $1.key }
        func open(_ url: URL) -> JSONValue {
            if let error = openTab(MacScreenRecord(url: url) ?? MacScreenRecord(macID: nil), params["pane"]?.stringValue) { return ["error": .string(error)] }
            return ["opened": .string(url.absoluteString)]
        }
        switch params["action"]?.stringValue ?? "state" {
        case "open":
            let url = params["url"]?.stringValue.flatMap(URL.init(string:)) ?? MacScreenRecord.homeURL
            guard MacScreenRecord.matches(url) else { return ["error": "url must be a cmux://mac-screen record"] }
            return open(url)
        case "display_fps":
            let fps = params["fps"]?.intValue
            if let fps, !(1 ... 1000).contains(fps) { return ["error": "fps must be 1...1000"] }
            for tab in tabs { tab.pane?.view.debugDisplayFrameRate = fps }
            return ["tabs": .array(tabs.map(row))]
        case "quality":
            guard let quality = params["quality"]?.stringValue.flatMap(ScreenQuality.init(rawValue:)) else {
                return ["error": "quality: auto, smooth, low, medium, high"]
            }
            for tab in tabs { tab.pane?.view.chrome.actions.setQuality(quality) }
            return ["tabs": .array(tabs.map(row))]
        case "input":
            // Input as the pane sends it (no window focus): `events` is a list of
            // {"t":"pointer","x","y"} (stream pixels), {"t":"button","down"} (left) or
            // {"t":"key","usage","down"} (HID). `sent_ms` is this Mac's wall clock when sent.
            let events = (params["events"]?.arrayValue ?? []).compactMap(Self.inputEvent)
            guard !events.isEmpty else { return ["error": "events: pointer, button or key objects"] }
            let sessions = tabs.compactMap { $0.pane?.session }
            guard !sessions.isEmpty else { return ["error": "no Mac Screen session"] }
            for session in sessions {
                for event in events { session.send(event) }
            }
            return ["sent": .number(Double(events.count)), "sent_ms": .number((Date().timeIntervalSince1970 * 1000).rounded())]
        case "state":
            systemShortcuts.refreshAccessibility()
            return [
                "share": hostState,
                "relay_only": .bool(relayOnly),
                // Send System Shortcuts to the Remote Mac: the setting, the tap, and this Mac's Accessibility.
                "system_shortcuts": .bool(systemShortcuts.enabled),
                "system_shortcuts_tap": .bool(systemShortcuts.tapInstalled),
                "accessibility": .bool(systemShortcuts.accessibilityGranted),
                "tabs": .array(tabs.map(row)),
            ]
        default:
            return ["error": "unknown action"]
        }
    }

    private static func inputEvent(_ value: JSONValue) -> RemoteInputEvent? {
        switch value["t"]?.stringValue {
        case "pointer":
            guard let x = value["x"]?.intValue, let y = value["y"]?.intValue,
                  let x = Int32(exactly: x), let y = Int32(exactly: y) else { return nil }
            return .pointer(x: x, y: y)
        case "button":
            return .button(.left, down: value["down"]?.boolValue ?? true)
        case "key":
            guard let usage = value["usage"]?.intValue, let usage = UInt32(exactly: usage) else { return nil }
            return .key(usage: usage, down: value["down"]?.boolValue ?? true)
        default:
            return nil
        }
    }

    private var hostState: JSONValue {
        ["screen_recording": .bool(host.screenRecordingGranted), "accessibility": .bool(host.accessibilityGranted),
         "grants_unread": host.grantsUnreadReason.map(JSONValue.string) ?? .null]
    }

    /// A screen-space point rectangle for the benchmark observer. The observer
    /// still proves the source nonce itself; this row only binds its capture to
    /// the selected production pane and its actual window.
    private static func points(_ rect: NSRect?) -> JSONValue {
        guard let rect else { return .null }
        return ["x": .number(Double(rect.minX)), "y": .number(Double(rect.minY)),
                "width": .number(Double(rect.width)), "height": .number(Double(rect.height))]
    }

    private static func displayID(_ screen: NSScreen?) -> CGDirectDisplayID? {
        guard let number = screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
        return CGDirectDisplayID(number.uint32Value)
    }

    private static func contains(_ outer: NSRect, _ inner: NSRect) -> Bool {
        outer.width > 0 && outer.height > 0 && inner.width > 0 && inner.height > 0 && outer.contains(inner)
    }

    private func row(_ tab: MacScreenTab) -> JSONValue {
        var row: [String: JSONValue] = ["tab": .string(tab.key), "url": .string(tab.record.url.absoluteString),
                                        "route": route(for: tab.key).map(JSONValue.string) ?? .null,
                                        "store_tab": events.storeTabID(tab.key).map(JSONValue.string) ?? .null]
        guard let pane = tab.pane else { return .object(row) }
        row["gate"] = .string("\(pane.model.gate)")
        row["card"] = pane.model.card.map { .string("\($0)") } ?? .null
        row["has_frame"] = .bool(pane.model.hasFrame)
        row["relay_only"] = .bool(pane.model.relayOnly)
        row["captures_keyboard"] = .bool(pane.model.capturesKeyboard)
        row["displays"] = .array(pane.model.displays.map { .string("\(Int($0.width))x\(Int($0.height))") })
        row["current_display"] = .number(Double(pane.model.currentDisplay))
        row["video_frame"] = .string(NSStringFromRect(pane.view.debugVideoFrame))
        if let window = pane.view.window, window.windowNumber > 0 {
            let windowContent = pane.view.convert(pane.view.debugVideoFrame, to: nil)
            let windowScreen = window.screen
            let primaryScreen = NSScreen.screens.first { Self.displayID($0) == CGMainDisplayID() }
            row["window_pid"] = .number(Double(ProcessInfo.processInfo.processIdentifier))
            row["window_id"] = .number(Double(window.windowNumber))
            row["window_frame_points"] = Self.points(window.frame)
            // Why a window the app calls on-screen can still get no presented time from macOS
            // (every drawable's handler reports 0): hidden, covered, on another Space, see-through.
            row["window_visible"] = .bool(window.isVisible)
            row["window_occluded"] = .bool(!window.occlusionState.contains(.visible))
            row["window_on_active_space"] = .bool(window.isOnActiveSpace)
            row["window_miniaturized"] = .bool(window.isMiniaturized)
            row["window_alpha"] = .number(Double(window.alphaValue))
            row["window_level"] = .number(Double(window.level.rawValue))
            row["app_active"] = .bool(NSApp.isActive)
            row["content_rect_points"] = Self.points(window.convertToScreen(windowContent))
            row["screen_frame_points"] = Self.points(windowScreen?.frame)
            row["primary_screen_frame_points"] = Self.points(primaryScreen?.frame)
            if let primaryScreen, let windowDisplay = Self.displayID(windowScreen), let primaryDisplay = Self.displayID(primaryScreen) {
                row["window_display_id"] = .number(Double(windowDisplay))
                row["primary_display_id"] = .number(Double(primaryDisplay))
                row["window_on_primary_display"] = .bool(windowDisplay == primaryDisplay && Self.contains(primaryScreen.frame, window.frame))
            } else {
                row["window_display_id"] = .null
                row["primary_display_id"] = .null
                row["window_on_primary_display"] = .bool(false)
            }
            row["geometry_coordinate_space"] = .string("screen points (AppKit, bottom-left origin)")
            row["geometry_origin"] = .string("bottom-left")
            row["window_attestation"] = .bool(true)
        } else {
            row["window_pid"] = .null
            row["window_id"] = .null
            row["window_frame_points"] = .null
            row["content_rect_points"] = .null
            row["screen_frame_points"] = .null
            row["primary_screen_frame_points"] = .null
            row["window_display_id"] = .null
            row["primary_display_id"] = .null
            row["window_on_primary_display"] = .bool(false)
            row["geometry_coordinate_space"] = .string("screen points (AppKit, bottom-left origin)")
            row["geometry_origin"] = .string("bottom-left")
            row["window_attestation"] = .bool(false)
        }
        if let hub = pane.model.hub {
            row["host_device"] = .string(hub.deviceID)
            row["hub_session"] = hub.phase.sessionID.map(JSONValue.string) ?? .null
            row["session_scope"] = hub.phase.streamingScope.map { .string($0.rawValue) } ?? .null
        } else {
            row["host_device"] = .null
            row["hub_session"] = .null
            row["session_scope"] = .null
        }
        if let session = pane.session {
            row["phase"] = .string(Self.phaseName(session.phase))
            row["reconnecting"] = .bool(session.isReconnecting)
            row["path"] = .string(session.streamPath)
            // The validated carrier the benchmark rig gates on (live.py pane_attestation); null with no stream.
            row["transport"] = (session.selectedTransport ?? session.transportCarrier).map(JSONValue.string) ?? .null
            row["fps"] = .number(session.stats.fps)
            row["rtt_ms"] = session.stats.latencyMs.map(JSONValue.number) ?? .null
            row["encoding"] = .string(session.stats.encoding)
            row["frame"] = .string("\(Int(session.frameSize.width))x\(Int(session.frameSize.height))")
            row["quality"] = .string(session.preferences.quality.rawValue)
            row["target_fps"] = session.stats.targetFps.map { .number(Double($0)) } ?? .null
            row["display_fps"] = session.displayMaximumFrameRate.map { .number(Double($0)) } ?? .null
            row["frames_received"] = .number(session.stats.framesReceived)
            row["frames_decoded"] = .number(session.stats.framesDecoded)
            row["frames_dropped"] = .number(session.stats.framesDropped)
            row["kilobytes_per_second"] = .number(session.stats.kilobytesPerSecond)
        }
        return .object(row)
    }
}
#else
extension MacScreenPages {
    public func registerDebug(on router: ControlRouter?, openTab: @escaping @MainActor (MacScreenRecord, String?) -> String?) {}
}
#endif
