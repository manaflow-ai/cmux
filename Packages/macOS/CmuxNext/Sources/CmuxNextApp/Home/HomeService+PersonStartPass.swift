import CmuxNextAgentPane
import CmuxNextHomeEngine
import Foundation

extension HomeService {
    /// How long a send waits for the pass at most: connect, prove, grant on the local socket.
    static let personStartPassDeadline: Duration = .milliseconds(1500)

    /// The person's pass through the fleet hold of the Chief home's acpmux for the message
    /// `clientMsgID` (acpmux `hub/person_start.rs`, `_acpmux/person_start_grant`): the Chief host names
    /// the message on its turn's `session/new`, so the turn answering the person's own message starts
    /// while the machine's sessions are held, and an agent's start still does not. Only a line this
    /// app proved as the person asks; no answer within ``personStartPassDeadline`` and the message
    /// goes out without one (Leo-ask c5e5fc139e).
    @MainActor static func grantPersonStart(_ home: ChiefHome?, clientMsgID: String) async {
        guard let home, let environment = ChiefHomeAcpmux.environment(home: home),
              let line = await AcpmuxPersonLine.open(environment, deadline: personStartPassDeadline) else { return }
        defer { line.close() }
        guard line.isPerson else { return }
        _ = await line.call("_acpmux/person_start_grant", ["clientMsgId": clientMsgID])
    }
}
