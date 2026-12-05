public import Foundation

/// A move to Cloud's placement, asked of this Mac's acpmux as every other placement is
/// (`_acpmux/place` with `"to": "cloud"`, acpmux `placement/move_place.rs`): holds, the fleet
/// pause, the plan caps and the admission log are Rust's. The app only asks and obeys. No
/// daemon, a failed call, or an older daemon that does not know the ask (no `to` in its answer)
/// keeps the move's own pick, as before.
///
/// Leo, 2026-12-03: "move to cloud and back i want to see what paths we're using cuz i dont think
/// we're properly doing a broker?"
public enum CloudMoveBroker {
    /// The ask for a move onto `machine` (its id; nil: a new machine), named `title`.
    public static func params(machine: String?, title: String?) -> [String: any Sendable] {
        var params: [String: any Sendable] = ["to": "cloud", "work": "agent", "hubHealth": false]
        if let machine { params["machine"] = machine }
        if let title { params["title"] = title }
        return params
    }

    /// Why the daemon's answer refuses the move; nil when it goes, or when it is not a move's answer.
    public static func refusal(_ data: Data) -> String? {
        guard let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              reply["to"] as? String == "cloud", reply["go"] as? Bool == false else { return nil }
        return (reply["refused"] as? String) ?? (reply["why"] as? String) ?? "the move's placement refused it"
    }

    /// The daemon's refusal of a move onto `machine`, or nil to go on. `call` is the app's acpmux catalog
    /// call (`AcpmuxEnvironment.catalogCall`), nil with no daemon; a failed call goes on.
    public static func refusal(
        call: (@Sendable (String, [String: any Sendable]) async throws -> Data)?,
        machine: String?, title: String?
    ) async -> String? {
        guard let call, let data = try? await call("_acpmux/place", params(machine: machine, title: title)) else { return nil }
        return refusal(data)
    }
}
