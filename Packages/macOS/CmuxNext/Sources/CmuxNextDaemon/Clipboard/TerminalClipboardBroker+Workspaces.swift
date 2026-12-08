public import CmuxNextCompat

extension TerminalClipboardBroker {
    /// Each workspace's terminals of `store`, one observation per workspace, handed to this broker as they change
    /// (``take(_:)``); not started. The feed does not keep the broker. Its observations are named by the caller's
    /// `#fileID:#line` (``ObservationWakes``), as when the caller made the feed itself.
    public func terminals(of store: DaemonStore, fileID: StaticString = #fileID, line: UInt = #line)
        -> ObservedItemsFeed<WorkspaceModel, [String]> {
        ObservedItemsFeed<WorkspaceModel, [String]>(
            list: { [weak store] in store?.workspaces },
            // By object: a workspace the store replaced is a new model.
            id: { "\(ObjectIdentifier($0))" }, item: { $0.terminalResourceIDs },
            update: { [weak self] update in self?.take(update) }, fileID: fileID, line: line)
    }

    /// What the workspaces' terminals became: every terminal after a pass over the workspaces (the first read, a
    /// workspace that came or went), and after one workspace's change that workspace's terminals before and now,
    /// never the session's. Joining every workspace's terminals at each change made one new tab cost a pass and a
    /// sort over every terminal of the session.
    func take(_ update: ObservedItemsFeed<WorkspaceModel, [String]>.Update) {
        switch update {
        case .items(let workspaces): setTerminals(workspaces.joined())
        case .item(let change): changeTerminals(removing: change.old, adding: change.new)
        }
    }
}
