import CmuxNextCompat

/// A personal workspace's address: its session and its workspace key.
public struct PersonalWorkspaceAddress: Sendable, Hashable {
    public var session: String
    public var key: String

    public init(session: String, key: String) {
        self.session = session
        self.key = key
    }
}

/// What a person chose for one workspace besides its place (`PersonalWorkspace.index`): its group, browser profile,
/// theme and remote-localhost choice. A reorder moves every row's index and none of these.
public struct PersonalWorkspaceChoices: Sendable, Hashable {
    public var group: WorkspaceGroupID?
    public var browserProfileID: BrowserProfileKey?
    public var theme: String?
    public var remoteLocalhost: Bool?

    public init(_ row: PersonalWorkspace) {
        group = row.group
        browserProfileID = row.browserProfileID
        theme = row.theme
        remoteLocalhost = row.remoteLocalhost
    }
}

/// Readers of ONE workspace's personal choices (a browser tab item's profile badge, the sidebar's profile control, a
/// workspace's theme, its remote-localhost choice) read that workspace's own cell, never `workspaces`. The daemon
/// sends the whole personal list on every personal change (a reorder, a pin, a group change, a notification's move to
/// the top), so a read of `workspaces` woke every such reader for each of them: O(session) per change in a session of
/// 1,451 workspaces. A cell changes only when its own workspace's choices change (`ObservedMap` notifies nobody on an
/// equal write).
extension PersonalStore {
    /// Workspace `key` of `session`'s choices; observes that workspace's cell only.
    public func choices(session: String, key: String) -> PersonalWorkspaceChoices? {
        choiceCells.value(of: PersonalWorkspaceAddress(session: session, key: key))
    }

    /// The list was set: each workspace's cell takes its row's choices (the first row of a key wins, as
    /// `workspace(session:key:)` answers), a workspace that left loses its cell, and `workspaceThemesRevision` moves
    /// when any workspace's own theme changed. Costs one pass over the rows the set already paid for; it wakes only
    /// the readers of the workspaces whose choices changed.
    func refreshChoices(_ index: [String: [String: PersonalWorkspace]]) {
        var present = Set<PersonalWorkspaceAddress>()
        var themes: [PersonalWorkspaceAddress: String] = [:]
        for (session, rows) in index {
            for (key, row) in rows {
                let address = PersonalWorkspaceAddress(session: session, key: key)
                present.insert(address)
                choiceCells[address] = PersonalWorkspaceChoices(row)
                if let theme = row.theme { themes[address] = theme }
            }
        }
        if !choiceAddresses.isSubset(of: present) { choiceCells.compact(keeping: present.contains) }
        choiceAddresses = present
        if themes != workspaceThemes {
            workspaceThemes = themes
            workspaceThemesRevision &+= 1
        }
    }
}
