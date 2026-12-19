import CmuxNextControl
import CmuxRemoteLayerWire
import Foundation

extension RemoteLayerPanes {
    /// Every running helper's level is read again, from the person's list and the code its process runs, and is in
    /// effect on the control socket when this returns. Every pane, not the ones a path names: a helper is added by
    /// its code, and a tab may name that code by another path (a symbolic link, a copy).
    public func rereadAccess() async {
        for session in Array(sessions.values) { await session.readAccess() }
        for runtime in runtimes.values { await runtime.refreshAccess() }
    }

    /// A pane's helper asked, over its own socket, for a level of access to cmux (`accessRequest`).
    ///
    /// SECURITY: the message only asks. A level it does not already have is given by the person's click on cmux's
    /// card and nothing else (``setAccess(_:to:read:requester:)``), never past what its signed code asks for, never
    /// for code that is not sealed. It can only raise: a request for less than it has changes nothing. A helper the
    /// person has not added, a build in Preview and one reached by its socket are refused without a card.
    func accessRequested(_ request: RemoteLayerMessage.AccessRequest, session: RemoteLayerPaneSession) {
        let standing = session.access.standing
        let wanted: ControlHelperAccess? = switch request.access {
        case .none: nil
        case .see: .see
        case .control: .control
        }
        // task-owner: one question to the person; the session answers its helper when it is still that helper.
        Task { [weak self, weak session] in
            let pid = session?.pid ?? 0
            var answer = "refused"
            if let self, let wanted, let id = standing.id, pid > 0, session?.preview == nil {
                if let has = standing.helper?.access, has >= wanted {
                    answer = "granted"
                } else {
                    let reply = await setAccess(id, to: wanted, requester: .insideCmux(standing.name))
                    answer = switch reply["code"] as? String {
                    case nil: "granted"
                    case "declined": "declined"
                    case "timed_out": "timed_out"
                    default: "refused"
                    }
                }
            }
            guard let session, session.pid == pid else { return }
            await session.readAccess(answering: request.id, answer)
        }
    }
}
