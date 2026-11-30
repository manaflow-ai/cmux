import CmuxNextActions
import CmuxNextAgentPane
import Foundation

/// A `cmux://share-fork` link, landed by acpmux (`_acpmux/share_fork_land {link}`, `hub/share_fork_land.rs`):
/// it reads the bundle with the link's claim and makes the new chat. A refusal carries acpmux's words.
@MainActor
enum ShareForkLanding {
    static func land(_ link: String, services: AppServices) async throws -> String {
        guard let environment = QuitAgents.environment(services), let line = await AcpmuxPersonLine.open(environment) else {
            throw ActionFailure(message: RefusalStrings.shareForkNotLanded("acpmux"))
        }
        defer { line.close() }
        guard line.isPerson else { throw ActionFailure(message: RefusalStrings.shareForkNotLanded(line.notPersonReason?.description ?? "acpmux")) }
        guard let reply = await line.call("_acpmux/share_fork_land", ["link": link]) else {
            throw ActionFailure(message: RefusalStrings.shareForkNotLanded(line.lastError ?? "acpmux"))
        }
        guard let id = sessionID(reply) else { throw ActionFailure(message: RefusalStrings.shareForkNotLanded("acpmux named no chat")) }
        return id
    }

    /// The new chat's id in acpmux's answer, `{session: <summary>, …}`.
    nonisolated static func sessionID(_ reply: [String: Any]) -> String? {
        let session = reply["session"] as? [String: Any]
        return (session?["id"] as? String) ?? (session?["sessionId"] as? String)
    }
}
