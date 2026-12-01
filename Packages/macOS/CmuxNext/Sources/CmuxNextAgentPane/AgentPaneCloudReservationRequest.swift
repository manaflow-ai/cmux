public import CmuxNextDaemon
public import Foundation
import os

/// Transparent native envelope; shared web owns compose lifetime and Rust owns the API calls.
public nonisolated struct AgentPaneCloudReservationRequest: Equatable, Sendable {
    public static let methods: Set<String> = ["cloud.reserve", "cloud.releaseReservation"]
    public let release: Bool
    public let params: JSONValue
    public let composeKey: String?
    /// The page's empty local chat the compose's Send would replace (webviews App.tsx `emptyLocalChat`, the
    /// same id `cloud.startChat` sends as `replacesChat`): the pane reserves for it only while it shows that
    /// chat (``AgentPaneModel/reserveReplaces(_:)``). Nil: a compose with no chat. Never forwarded to Rust.
    public let replacesChat: String?
    /// The page asks at its composer's open, with no gesture (cloudComposeReservation.ts `opened`): the pane
    /// takes it only under ``AgentPaneCloudLeaseOnOpenFlag`` (``AgentPaneModel/takeCloudOpenLease(_:)``). Never forwarded to Rust.
    public let atOpen: Bool
    /// The page reserves for Auto (AutoCloud) picked on its New Tab page, not Cloud (cloudComposeReservation.ts
    /// `auto`): only the log line says so. Never forwarded to Rust.
    public let auto: Bool

    init?(method: String, params: [String: Any]?) {
        var object = params ?? [:]
        let replaces = object.removeValue(forKey: "replacesChat")
        let atOpen = object.removeValue(forKey: "atOpen")
        let auto = object.removeValue(forKey: "auto")
        if let atOpen, !(atOpen is Bool) { return nil }
        if let auto, !(auto is Bool) { return nil }
        if let replaces, !((replaces as? String).map { !$0.isEmpty && $0.count <= 128 } ?? false) { return nil }
        guard Self.methods.contains(method),
              let data = try? JSONSerialization.data(withJSONObject: object),
              let params = try? JSONDecoder().decode(JSONValue.self, from: data) else { return nil }
        release = method == "cloud.releaseReservation"
        self.params = params
        composeKey = params["composeKey"]?.stringValue
        replacesChat = replaces as? String
        self.atOpen = atOpen as? Bool ?? false
        self.auto = auto as? Bool ?? false
    }

    /// Instance-owned gate limiting speculative `atOpen` reserves to one in flight at a time across panes:
    /// two New Tab panes opening simultaneously otherwise race the platform's per-user warm pool and stall
    /// ~33 s on `reservation.unavailable`.
    @MainActor
    public final class OpenLeaseGate {
        private var inFlight = false
        public init() {}
        func tryBegin() -> Bool {
            guard !inFlight else { return false }
            inFlight = true
            return true
        }
        func end() { inFlight = false }
    }

    nonisolated static let log = Logger(subsystem: "com.cmuxterm.app.next", category: "app.agent-pane")
}

extension AgentPaneModel {
    /// A reserve for the pane's empty local chat (``AgentPaneCloudReservationRequest/replacesChat``), taken under
    /// the checks `cloud.startChat` applies to a start replacing that chat (``AgentPaneHandOff``'s `cloudChecked`
    /// and `held`): a Cloud start runner, a chat on this Mac, the pane showing that very chat, and no start or open
    /// of another chat out in it (a harness switch), whose session would replace the chat the reserve names.
    func reserveReplaces(_ chat: String?) -> Bool {
        guard let chat, chat == sessionId, onCloudStartChat != nil, !chatIsElsewhere else { return false }
        return transport.replacements.admits(replacingOpened: true)
    }
}
