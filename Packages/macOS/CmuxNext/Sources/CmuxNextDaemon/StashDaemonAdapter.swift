public import CmuxNextCompat

public extension StateResourceClient.ReopenedItem {
    nonisolated init(_ item: StashReopenedItem) {
        self.init(workspaceID: item.workspaceID.map(ResourceID.init(rawValue:)),
                  screenIDs: item.screenIDs.map(ResourceID.init(rawValue:)),
                  tabIDs: item.tabIDs.map(ResourceID.init(rawValue:)),
                  window: item.window)
    }

    nonisolated var stashReopenedItem: StashReopenedItem {
        StashReopenedItem(workspaceID: workspaceID?.rawValue,
                          screenIDs: screenIDs.map(\.rawValue),
                          tabIDs: tabIDs.map(\.rawValue),
                          window: window)
    }
}

public extension DaemonServiceEndpoint {
    var stashCapability: String { DaemonCapability.stash.rawValue }
    var stashWorkspacesCapability: String { DaemonCapability.stashWorkspaces.rawValue }
    static func isActionFailure(_ error: any Error) -> Bool { error is ActionFailure }
    static func makeActionFailure(_ message: String) -> any Error { ActionFailure(message: message) }

    private func stashState() throws -> (DaemonConnection, StateResourceClient) {
        guard let connection else {
            throw ActionFailure(message: notConnectedReason ?? daemonConnectingMessage)
        }
        guard isLocal, supports(DaemonCapability.stash.rawValue) else {
            throw ActionFailure(message: missingCapabilityMessage(DaemonCapability.stash.rawValue))
        }
        return (connection, connection.state)
    }

    func stashTabs(_ tabs: [String]) async throws -> String {
        let (_, state) = try stashState()
        return try await state.stashTabs(tabs.map(ResourceID.init(rawValue:))).stashID
    }

    func stashWorkspaces(_ workspaces: [String], name: String?) async throws -> String {
        let (_, state) = try stashState()
        return try await state.stashWorkspaces(workspaces.map(ResourceID.init(rawValue:)), name: name).stashID
    }

    func restoreStash(_ id: String, members: [String]?, inNewWorkspace: Bool, pane: String?) async throws -> StashReopenedItem? {
        let (connection, state) = try stashState()
        let reopened = try await state.restoreStash(id, members: members, target: inNewWorkspace ? .newWorkspace : .here,
                                                    pane: pane.map(ResourceID.init(rawValue:)))
        await appliedThroughReply(on: connection, after: "restore stash")
        return reopened.stashReopenedItem
    }

    func deleteStash(_ id: String, members: [String]?) async throws {
        let (_, state) = try stashState()
        try await state.deleteStash(id, members: members)
    }
}
