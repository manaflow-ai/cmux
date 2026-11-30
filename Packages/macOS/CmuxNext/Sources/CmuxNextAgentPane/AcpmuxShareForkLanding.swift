public import CmuxNextActions
public import Foundation

/// A guest's `cmux://share-fork` link, landed by this app's acpmux (`_acpmux/share_fork_land {link}`,
/// `hub/share_fork_land.rs`): it reads the bundle with the link's claim and makes the new chat in the
/// person's Cloud. Only on a person line (``AcpmuxPersonLine``): a fork lands as the person.
@MainActor public enum AcpmuxShareForkLanding {
    /// `link.open`'s work for a fork link: land it, then `open` the new chat; a refusal is `refused(acpmux's reason)`.
    public static func work(_ link: String, environment: AcpmuxEnvironment?, open: @escaping @MainActor (String) throws -> Void,
                            refused: @escaping @MainActor (String) -> String) -> ActionWork {
        Task {
            guard let environment else { return ActionWorkFailure(refusal: .unavailable, reason: refused("acpmux")) }
            switch await land(link, environment: environment) {
            case .success(let id):
                do { try open(id); return nil } catch { return ActionWorkFailure(refusal: .unavailable, reason: "\(error)") } // an ActionFailure prints its message
            case .failure(let why): return ActionWorkFailure(refusal: .unavailable, reason: refused(why.reason))
            }
        }
    }

    /// The new chat's id, or acpmux's reason it did not land.
    public static func land(_ link: String, environment: AcpmuxEnvironment) async -> Result<String, ForkNotLanded> {
        guard let line = await AcpmuxPersonLine.open(environment) else { return .failure(ForkNotLanded(reason: "acpmux")) }
        defer { line.close() }
        guard let reply = await line.call("_acpmux/share_fork_land", ["link": link]) else { return .failure(ForkNotLanded(reason: line.lastError ?? "acpmux")) }
        guard let id = sessionID(reply) else { return .failure(ForkNotLanded(reason: "acpmux named no chat")) }
        return .success(id)
    }

    /// The new chat's id in acpmux's answer, `{session: <summary>, …}`.
    nonisolated public static func sessionID(_ reply: [String: Any]) -> String? {
        let session = reply["session"] as? [String: Any]
        return (session?["id"] as? String) ?? (session?["sessionId"] as? String)
    }

    public struct ForkNotLanded: Error, Sendable { public let reason: String }
}
