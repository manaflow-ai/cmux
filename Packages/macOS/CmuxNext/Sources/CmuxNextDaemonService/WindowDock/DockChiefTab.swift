public import CmuxNextDaemon
import Foundation

/// The empty Dock page's Open Chief (Austin 2026-12-15: "open Chief here... it should open up as a pane right that we
/// can close as well"): the Chief's conversation as the dock workspace's first tab. It is an ordinary conversation tab
/// (`conversation-tabs-v1`), the tab Home's Chief pane shows, so it closes like any tab; the dock then shows its empty
/// page again (a docked workspace outlives its last tab, cmux#83826).
public struct DockChiefTab {
    public init() {}
    /// The creation key's origin of a dock's Chief tab.
    public static let origin = "cmux-next-dock-chief"
    /// How long the first tab's create may wait for a late daemon reply.
    static let budget: Duration = .seconds(30)

    /// Whether a dock on `daemon` offers Open Chief: a Chief is set up (`conversation`) and the daemon is this Mac's,
    /// with conversation tabs (another machine's daemon cannot show this Mac's Chief).
    @MainActor public static func opens(conversation: String?, on daemon: DaemonService) -> Bool {
        conversation?.isEmpty == false && daemon.isLocal && daemon.supports(DaemonCapability.conversationTabs.rawValue)
    }

    /// Opens `conversation` (the Chief's) as the first tab of the empty workspace `key` on `daemon`; its surface.
    @MainActor public static func open(conversation: String, in key: WorkspaceKey, on daemon: DaemonService) async throws -> SurfaceID? {
        guard let connection = daemon.connection, let workspace = daemon.store.workspace(key: key) else {
            throw DaemonError.notConnected
        }
        let request = NewConversationTabRequest(conversation: conversation, workspace: workspace.handle, origin: origin,
                                                mutationID: UUID().uuidString)
        return try await connection.newFirstTab(request, until: .now + budget).surface
    }

    /// `open` bound to `conversation` and `daemon`: the first-tab creator `EmptyWorkspaceRepair.createFirstTab` takes.
    @MainActor public static func opener(conversation: String, on daemon: DaemonService) -> @MainActor (WorkspaceKey) async throws -> SurfaceID? {
        { key in try await open(conversation: conversation, in: key, on: daemon) }
    }
}
