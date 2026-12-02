/// The Cloud chat a Mac tab shows in place (cmux#47677): its machine, tab and the workspace that holds it there,
/// plus optional persisted chat metadata (`session`, `host`, `surface`, `title`) so a paused or disconnected
/// Cloud chat can open directly on its local disk tail (`AgentPaneTailDisk`) or Cloud saved copy (`CloudSavedChat`)
/// across relaunches without waking the VM or waiting for its daemon tree.
/// Kept across relaunches as JSON (`machine`, `key`, `workspace`, and optional `session`, `host`, `surface`, `title`).
public nonisolated struct AgentTabCloudFront: Codable, Hashable, Sendable {
    public let machine: String
    public let key: String
    public let workspace: String
    public var session: String?
    public var host: String?
    public var surface: UInt64?
    public var title: String?

    public init(
        machine: String,
        key: String,
        workspace: String,
        session: String? = nil,
        host: String? = nil,
        surface: UInt64? = nil,
        title: String? = nil
    ) {
        self.machine = machine
        self.key = key
        self.workspace = workspace
        self.session = session
        self.host = host
        self.surface = surface
        self.title = title
    }

    public var tab: AgentTabKey { AgentTabKey(machine: machine, key: key) }
}
