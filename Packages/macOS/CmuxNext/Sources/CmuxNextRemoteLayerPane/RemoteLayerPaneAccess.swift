import CmuxNextControl
import CmuxRemoteLayerWire
import Foundation

/// One pane's view of its helper's access: what it tells the helper, and what `remoteLayer.state` reports.
@MainActor
final class RemoteLayerPaneAccess {
    private(set) var standing = RemoteLayerHelperStanding()
    private(set) var facts: RemoteLayerCmuxFacts?
    /// The helper asks for a level of access to cmux (``RemoteLayerPanes/accessRequested(_:session:)``).
    var onRequest: ((RemoteLayerMessage.AccessRequest) -> Void)?

    func set(_ standing: RemoteLayerHelperStanding, facts: RemoteLayerCmuxFacts?) {
        self.standing = standing
        self.facts = standing.helper == nil ? nil : facts
    }

    func ended() { set(RemoteLayerHelperStanding(), facts: nil) }

    private var level: RemoteLayerMessage.AccessLevel {
        switch standing.helper?.access {
        case nil: .none
        case .see?: .see
        case .control?: .control
        }
    }

    /// `hello.cmux`.
    var hello: RemoteLayerMessage.CmuxAccess {
        .init(access: level, blocked: standing.blocked, socket: facts?.socket, cli: facts?.cli, env: facts?.env)
    }

    /// The `access` message: the same facts, whenever they change.
    var message: RemoteLayerMessage.Access {
        .init(access: level, blocked: standing.blocked, socket: facts?.socket, cli: facts?.cli, env: facts?.env)
    }

    var report: [String: Any] {
        ["access": level.rawValue, "access_stated": standing.stated?.rawValue ?? "none", "access_blocked": standing.blocked ?? NSNull()]
    }
}
