import Foundation

/// A moved chat's "Handed off to …" divider (Leo, 2026-12-01: "thsi is the handoff state we need"):
/// one quiet line in the transcript where the move happened, from the durable `transferred_in`
/// record the chat's log keeps on the machine it landed on (acpmux `hub/transfer_in.rs`; its
/// `device` from `device_facts.rs`). The Mac's pane draws the same line (webviews
/// `conversation/handoff.ts`). A chat moved there and back keeps both, each after the turn it
/// left from.
public struct AgentHandoff: Hashable, Sendable, Codable {
    /// The chat landed on a cmux Cloud machine (`device.place == "cloud"`).
    public var cloud: Bool
    /// The device's name (`device.name`), when the record names one; an older cmux names none.
    public var device: String?

    public init(cloud: Bool, device: String?) {
        self.cloud = cloud
        let name = device?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.device = name.isEmpty ? nil : name
    }

    /// The divider of a `transferred_in` record's `msg`.
    public init(record msg: JSONValue) {
        let device = msg["device"]
        let place = device?["place"]?.stringValue ?? ""
        self.init(cloud: place == "cloud", device: place.isEmpty ? nil : device?["name"]?.stringValue)
    }

    /// "Handed off to Cloud", "Handed off to <device>", or "Handed off here".
    public var text: String {
        if cloud {
            return String(localized: "mobile.agentChat.handoff.cloud", defaultValue: "Handed off to Cloud", bundle: .module)
        }
        if let device {
            let format = String(localized: "mobile.agentChat.handoff.device", defaultValue: "Handed off to %@", bundle: .module)
            return String(format: format, device)
        }
        return String(localized: "mobile.agentChat.handoff.here", defaultValue: "Handed off here", bundle: .module)
    }
}
