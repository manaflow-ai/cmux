public import CmuxNextControl
import CmuxRemoteLayerWire
import CryptoKit
public import Foundation

/// What one running helper may use of cmux itself, and why not (plans/cmux-next/helper-access-DESIGN.md).
///
/// SECURITY: the level in effect is the lower of what the person gave the helper (its entry in their list, set only
/// by their click on cmux's card) and what the code that runs asks for (`CMUXHelperAccess` in its signed Info.plist).
/// Code that is not sealed gets none even when shown once: cmux cannot say which code that process loaded, so it
/// cannot attach the person's word to it. A new build in Preview gets none until they choose Use This Build.
public nonisolated struct RemoteLayerHelperStanding: Sendable, Equatable {
    /// The level in effect, with the helper's id and name; nil for none.
    public var helper: ControlHelperPeer?
    /// What the code asks for.
    public var stated: ControlHelperAccess?
    /// Why a level the person gave is not in effect: `preview` or `not_sealed`.
    public var blocked: String?
    /// The helper's id in the person's list, when it is in it (also with no level): the daemon is told its level.
    public var id: String?
    public var name: String = ""

    public init(helper: ControlHelperPeer? = nil, stated: ControlHelperAccess? = nil, blocked: String? = nil, id: String? = nil,
                name: String = "") {
        self.helper = helper
        self.stated = stated
        self.blocked = blocked
        self.id = id
        self.name = name
    }

    public static let previewBlock = "preview"
    public static let notSealedBlock = "not_sealed"

    /// cmux's own code that cmux itself started (a DEV build's sample): part of cmux, so it has what cmux has.
    static func own(_ code: RemoteLayerCode) -> Self {
        let id = "cmux:" + code.signer.identifier
        return Self(helper: ControlHelperPeer(id: id, name: code.signer.identifier, access: .control), stated: .control, id: id,
                    name: code.signer.identifier)
    }

    /// The standing of `code` under the person's list.
    static func of(_ code: RemoteLayerCode, verdict: RemoteLayerHelperVerdict) -> Self {
        switch verdict {
        case .notAdded: return Self(stated: code.statedAccess)
        case .changed(let entry):
            return Self(stated: code.statedAccess, blocked: entry.access == nil ? nil : previewBlock, id: entry.id, name: entry.name)
        case .added(let entry):
            guard let level = lower(entry.access, code.statedAccess) else {
                return Self(stated: code.statedAccess, id: entry.id, name: entry.name)
            }
            guard code.sealed else { return Self(stated: code.statedAccess, blocked: notSealedBlock, id: entry.id, name: entry.name) }
            return Self(helper: ControlHelperPeer(id: entry.id, name: entry.name, access: level), stated: code.statedAccess, id: entry.id,
                        name: entry.name)
        }
    }

    /// The lower of two levels; nil when either is none.
    static func lower(_ granted: ControlHelperAccess?, _ stated: ControlHelperAccess?) -> ControlHelperAccess? {
        guard let granted, let stated else { return nil }
        return min(granted, stated)
    }

    /// The name the terminal daemon knows the helper by: letters and digits only, the same for one helper each time.
    public static func daemonKey(_ id: String) -> String {
        "h" + SHA256.hash(data: Data(id.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

/// Where cmux is, for a helper that may use it: the control socket, the bundled `cmux`, and the variables that
/// command needs, the ones every terminal of this app gets (PROTOCOL.md, "Using cmux from a helper"). Never cmux's
/// secrets file or a token of cmux's own environment.
public nonisolated struct RemoteLayerCmuxFacts: Sendable, Equatable {
    public var socket: String
    public var cli: String?
    public var env: [String: String]

    public init(socket: String, cli: String?, env: [String: String]) {
        self.socket = socket
        self.cli = cli
        self.env = env
    }

    /// The variables a helper cmux starts with access gets, beside ``RemoteLayerHelperLauncher/inheritedEnvironment``.
    var startEnvironment: [String: String] {
        var all = env
        if let cli { all["CMUX_HELPER_CLI"] = cli }
        return all
    }
}

/// How cmux hands a helper its access: the App gives the paths, and tells the terminal daemon the helper's level
/// (it names the helper in a launch credential, and checks each request against the level it was last told).
public nonisolated struct RemoteLayerCmuxHandover: Sendable {
    /// The facts for the helper `id` (its daemon key, its name) at `access`; nil access tells the daemon it has
    /// none, and gives no facts. `pid`: the helper's running process, once it has one (0 before): the daemon then
    /// knows every connection from that process and what it starts as the helper's.
    public var facts: @Sendable (_ id: String, _ name: String, _ access: ControlHelperAccess?, _ pid: pid_t) async -> RemoteLayerCmuxFacts?

    public init(facts: @escaping @Sendable (_ id: String, _ name: String, _ access: ControlHelperAccess?, _ pid: pid_t) async
        -> RemoteLayerCmuxFacts?) {
        self.facts = facts
    }

    /// The handover every build uses. `paths`: cmux's control socket, its bundled CLI, and the variables that say
    /// which build and daemon it is (never a secret). `credential`: asks the daemon to name the helper `key` at a
    /// level and returns the credential, nil at none or when the daemon is away; the helper then reaches the app's
    /// socket and the daemon refuses it, which fails closed.
    public static func make(paths: @escaping @Sendable () async -> RemoteLayerCmuxFacts?,
                            credential: @escaping @Sendable (_ key: String, _ name: String, _ access: String, _ pid: pid_t) async -> String?)
        -> Self {
        Self { id, name, access, pid in
            let key = RemoteLayerHelperStanding.daemonKey(id)
            let credential = await credential(key, name, access?.rawValue ?? "none", pid)
            guard access != nil, var facts = await paths() else { return nil }
            facts.env["CMUX_SOCKET_PATH"] = facts.socket
            facts.env["CMUX_HELPER_ID"] = id
            facts.env["CMUX_LAUNCH_CREDENTIAL"] = credential
            return facts
        }
    }
}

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
