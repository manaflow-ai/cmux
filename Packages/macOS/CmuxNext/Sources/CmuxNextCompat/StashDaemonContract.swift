/// Reopened item identifiers returned by a stash restore (`StateResourceClient.ReopenedItem`),
/// decoupled from `CmuxNextDaemon`.
public nonisolated struct StashReopenedItem: Sendable, Equatable {
    public var workspaceID: String?
    public var screenIDs: [String]
    public var tabIDs: [String]
    public var window: String?

    public init(workspaceID: String?, screenIDs: [String], tabIDs: [String], window: String? = nil) {
        self.workspaceID = workspaceID
        self.screenIDs = screenIDs
        self.tabIDs = tabIDs
        self.window = window
    }
}

/// Narrow stash surface of a local daemon service (`DaemonServiceEndpoint`) so `CmuxNextStash`
/// does not import `CmuxNextDaemon`.
@MainActor
public protocol StashDaemonEndpoint: AnyObject {
    var isLocal: Bool { get }
    var notConnectedReason: String? { get }
    var daemonConnectingMessage: String { get }
    var stashCapability: String { get }
    var stashWorkspacesCapability: String { get }
    func supports(_ capability: String) -> Bool
    func missingCapabilityMessage(_ capability: String) -> String
    func describeFailure(_ error: any Error) -> String
    static func isActionFailure(_ error: any Error) -> Bool
    static func makeActionFailure(_ message: String) -> any Error
    func stashTabs(_ tabs: [String]) async throws -> String
    func stashWorkspaces(_ workspaces: [String], name: String?) async throws -> String
    func restoreStash(_ id: String, members: [String]?, inNewWorkspace: Bool, pane: String?) async throws -> StashReopenedItem?
    func deleteStash(_ id: String, members: [String]?) async throws
}
