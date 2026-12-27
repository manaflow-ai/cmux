public import CmuxNextPageContract
public import CmuxNextDesign
public import CmuxNextDictation
public import CmuxNextSettings
import CryptoKit
public import Foundation

/// One push from the host to the agent page on the shared page host, an event of the stream
/// ``AgentPageProvider/hostEvents``. Each kind replaces a script the old host evaluated; the
/// page's `hostEvents.ts` runs the same `cmuxAcpmuxBridge` function with `value`.
public nonisolated struct AgentPageEvent: Equatable, Sendable {
    /// `theme`, `shortcuts`, `preview`, `liveTree`, `editedFiles`, `customization`, `registry`, `dictation`, `revealTurn`,
    /// `command`, `stopTurn`, `sideQuestion`, `focusLocation` or `transport`.
    public let kind: String
    public let value: JSONValue
    let deliveryID: UInt64?

    public init(kind: String, value: JSONValue = .null, deliveryID: UInt64? = nil) {
        self.kind = kind
        self.value = value
        self.deliveryID = deliveryID
    }

    /// The stream event: `{kind, value}`.
    public var data: JSONValue { ["kind": .string(kind), "value": value] }

    /// The shared web theme for `surface` (`web`, `--cmux-*`) and the pane's own values (`agent`),
    /// and `key`, a digest of both: a chat's drawn copy is drawn only under the theme it was drawn in
    /// (``AgentPaneChatSnapshots``, chatSnapshot/shared.ts), which the page knows only by this key.
    @MainActor private static func themePayload(_ tokens: ThemeTokens, surface: SurfaceKind) -> [String: JSONValue]? {
        guard let web = try? JSONValue.parse(Data(AgentPaneTheme.webTheme(tokens, surface: surface).payloadJSON.utf8)),
              let agent = JSONValue(foundation: AgentPaneTheme.values(tokens, surface: surface)) else { return nil }
        let theme: JSONValue = ["web": web, "agent": agent]
        let digest = SHA256.hash(data: Data(theme.compactText.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return ["web": web, "agent": agent, "key": .string(digest)]
    }

    @MainActor public static func theme(_ tokens: ThemeTokens, surface: SurfaceKind) -> AgentPageEvent? {
        guard var payload = themePayload(tokens, surface: surface) else { return nil }
        // Carry the destination .agentPane theme on New Tab pages so leaving New Tab switches surface
        // tokens synchronously on frame 0 without waiting for a newTab.viewShown -> theme IPC round-trip.
        if surface == .newTabPage, let chat = themePayload(tokens, surface: .agentPane) {
            payload["chatTheme"] = .object(chat)
        }
        return AgentPageEvent(kind: "theme", value: .object(payload))
    }

    /// The shortcut labels the page shows.
    public static func shortcuts(_ shortcuts: AgentPaneShortcuts) -> AgentPageEvent {
        AgentPageEvent(kind: "shortcuts", value: .object(shortcuts.labels.mapValues(JSONValue.string)))
    }

    /// Whether preview features show.
    public static func preview(_ on: Bool) -> AgentPageEvent { AgentPageEvent(kind: "preview", value: .bool(on)) }
    /// Whether the live-tree experiment shows.
    public static func liveTree(_ on: Bool) -> AgentPageEvent { AgentPageEvent(kind: "liveTree", value: .bool(on)) }
    /// Whether agents suggest tasks (``AgentPaneSuggestedTasks``, cx-lo9yf).
    public static func suggestedTasks(_ on: Bool) -> AgentPageEvent { AgentPageEvent(kind: "suggestedTasks", value: .bool(on)) }

    /// `{themeCSS, layout}`. A missing theme sends `""`, which clears the style a deleted `theme.css`
    /// left; a bad layout sends `{}`. The user's `registry.js` is not an event: the view evaluates it
    /// (``AgentPaneCustomization/registryScript``), since the page's CSP refuses a script the page
    /// makes itself.
    public static func customization(_ customization: AgentPaneCustomization) -> [AgentPageEvent] {
        var events: [AgentPageEvent] = []
        var layout = JSONValue.object([:])
        if let text = customization.layoutJSON, let parsed = try? JSONValue.parse(Data(text.utf8)), case .object = parsed {
            layout = parsed
        }
        events.append(AgentPageEvent(kind: "customization", value: [
            "themeCSS": .string(customization.themeCSS ?? ""), "layout": layout,
        ]))
        return events
    }

    /// A dictation update for the composer.
    @MainActor public static func dictation(_ update: DictationUpdate) -> AgentPageEvent? {
        JSONValue(foundation: AgentPaneDictation.payload(update)).map { AgentPageEvent(kind: "dictation", value: $0) }
    }

    /// A hand-off from the Toggle Dictation shortcut that did not happen (`{code}`): the composer
    /// shows why, as for the mic's click (webviews dictation.ts).
    public static func dictationHandoff(failure code: String) -> AgentPageEvent {
        AgentPageEvent(kind: "dictationHandoff", value: ["code": .string(code)])
    }

    /// Shows the turn a `#turn-<id>` link names (or opens a subagent pane with optional tone and session).
    public static func revealTurn(_ turnId: String, tone: Int? = nil, session: String? = nil) -> AgentPageEvent {
        guard tone != nil || session != nil else { return AgentPageEvent(kind: "revealTurn", value: .string(turnId)) }
        let payload = ["turn": JSONValue.string(turnId), "tone": tone.map { JSONValue($0) }, "session": session.map(JSONValue.string)].compactMapValues { $0 }
        return AgentPageEvent(kind: "revealTurn", value: .object(payload))
    }

    /// A dispatcher command (`searchChats`, `continueIn`, `createCheckpoint`, `permissionAllowOnce`, ...).
    public static func command(_ name: String) -> AgentPageEvent { AgentPageEvent(kind: "command", value: .string(name)) }

    /// A native tab-row control or one of its menu items was invoked.
    public static func tabRowToolInvoked(id: String, menuItemId: String? = nil) -> AgentPageEvent {
        var value: [String: Any] = ["id": id]
        if let menuItemId { value["menuItemId"] = menuItemId }
        return AgentPageEvent(kind: "tabRowToolInvoked", value: JSONValue(foundation: value) ?? .null)
    }

    /// A native tab-row button whose click menu the page draws (`PaneTabRowTool.popup`): open it at `rect`, the
    /// button's frame in the page's CSS pixels, or close it (`rect` nil) when the same button is pressed again. `folded`:
    /// the tools a narrow row folded into it (the chat's "..."), which the page lists first; omitted when none.
    public static func tabRowToolPopup(id: String, rect: CGRect?, folded: [String] = []) -> AgentPageEvent {
        let popup: Any = rect.map { ["x": Double($0.minX), "y": Double($0.minY), "width": Double($0.width),
                                     "height": Double($0.height)] } ?? NSNull()
        var value: [String: Any] = ["id": id, "popup": popup]
        if rect != nil, !folded.isEmpty { value["folded"] = folded }
        return AgentPageEvent(kind: "tabRowToolInvoked", value: JSONValue(foundation: value) ?? .null)
    }

    /// The palette's side-question command, carrying the session selected when it was invoked.
    public static func sideQuestion(_ sessionId: String) -> AgentPageEvent {
        AgentPageEvent(kind: "sideQuestion", value: .string(sessionId))
    }

    /// A batch of the host socket's frames, or its close (``AgentPaneTransport``, bridgeSocket.ts).
    public static func transport(_ event: AgentPaneTransportEvent) -> AgentPageEvent {
        AgentPageEvent(kind: "transport", value: event.value)
    }

    /// A newly listening port on the Cloud machine running this chat.
    public static func cloudPreviewPort(port: Int, process: String?, machineID: String? = nil,
                                        state: String = "up", known: Bool = false) -> AgentPageEvent {
        var value: [String: Any] = ["port": port]
        if let process, !process.isEmpty { value["process"] = process }
        if let machineID, !machineID.isEmpty { value["machineID"] = machineID }
        value["state"] = state
        value["known"] = known
        return AgentPageEvent(kind: "cloudPreviewPort", value: JSONValue(foundation: value) ?? .null)
    }

    /// The old host's script for a ``cloudPreviewPort(port:process:machineID:state:known:)`` event.
    var cloudPreviewPortScript: String { "window.cmuxAcpmuxCloudPreviewPort?.(\(value.compactText));" }

    /// Focus Location Bar on a new tab page.
    public static let focusLocation = AgentPageEvent(kind: "focusLocation")

    /// Write the chat's drawn copy now: the page was hidden (``AgentPaneChatSnapshots``).
    public static let chatSnapshotWrite = AgentPageEvent(kind: "chatSnapshot.write")
}
