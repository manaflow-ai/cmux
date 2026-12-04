import CmuxNextBridge
public import CmuxNextDaemon
public import CmuxNextLayout

/// What ``WindowRegistry/record(_:state:localMachine:order:isFullScreen:selectedTabs:machines:)`` reads for one
/// window: equal inputs build an equal record. Main actor: `WindowRegistry.Window`'s `Equatable` is.
@MainActor
public struct WindowRecordInputs: Equatable, Sendable {
    public var window: WindowRegistry.Window
    public var incognito: Bool
    public var state: WindowRecordState?
    public var order: Int
    public var isFullScreen: Bool
    public var selectedTabs: [String: String]
    public var machines: [String: String]
    /// `window.dockedWorkspaces` (`LayoutTunables.dockedWorkspaces`): the record keeps the docks only while it is on.
    public var docks: Bool

    public init(window: WindowRegistry.Window, incognito: Bool, state: WindowRecordState?, order: Int, isFullScreen: Bool,
                selectedTabs: [String: String], machines: [String: String], docks: Bool) {
        (self.window, self.incognito, self.state, self.order, self.isFullScreen) = (window, incognito, state, order, isFullScreen)
        (self.selectedTabs, self.machines, self.docks) = (selectedTabs, machines, docks)
    }
}

/// Each window's last saved record and what it was built from, so a save after a workspace switch builds no record
/// whole and passes over no workspace the window lists:
///
/// - equal inputs give the last record;
/// - a change of only what a switch changes (the shown workspace, its active screen, its space's last shown
///   workspace) gives the last record with the fields that name them set again, as the whole build sets them;
/// - any other change, and a window with no record yet, builds the record whole (`build`).
///
/// An owner instance keeps it (the App's `WindowRecordSaver`); it holds the windows of the last save only.
@MainActor
public struct WindowRecordMemo {
    private var built: [String: (inputs: WindowRecordInputs, record: WindowRecord?)] = [:]
    /// Each window's listed workspaces as a set (kept while its list is the same array).
    private var listed: [String: (ids: [String], set: Set<String>)] = [:]
    /// Records built whole since the owner was made (tests: a switch builds none).
    public private(set) var builds = 0

    public init() {}

    /// The record for `inputs`: the last one, the last one patched for a switch, or `build()`.
    public mutating func record(_ inputs: WindowRecordInputs, build: () -> WindowRecord?) -> WindowRecord? {
        let id = inputs.window.id
        let record: WindowRecord?
        if let last = built[id], last.inputs == inputs {
            record = last.record
        } else if let last = built[id], let patched = switched(last, to: inputs) {
            record = patched
        } else {
            record = build()
            builds += 1
        }
        built[id] = (inputs, record)
        return record
    }

    /// Forgets the windows a save no longer has.
    public mutating func keep(_ windows: [WindowRegistry.Window]) {
        let ids = Set(windows.map(\.id))
        built = built.filter { ids.contains($0.key) }
        listed = listed.filter { ids.contains($0.key) }
    }

    /// The workspaces `window` lists, as a set.
    public mutating func listedSet(_ window: WindowRegistry.Window) -> Set<String> {
        let set = listed[window.id].flatMap { $0.ids == window.workspaceIDs ? $0.set : nil } ?? Set(window.workspaceIDs)
        listed[window.id] = (window.workspaceIDs, set)
        return set
    }

    /// The last record with the fields a switch changes set again as `WindowRegistry.record` sets them (from the
    /// window's list as a set); nil when anything else changed.
    private mutating func switched(_ last: (inputs: WindowRecordInputs, record: WindowRecord?), to inputs: WindowRecordInputs) -> WindowRecord? {
        guard var record = last.record, let state = inputs.state, var before = last.inputs.state else { return nil }
        (before.workspaceID, before.activeScreenID, before.profileWorkspaces) = (state.workspaceID, state.activeScreenID, state.profileWorkspaces)
        var expected = last.inputs
        expected.state = before
        guard expected == inputs else { return nil }
        let window = inputs.window, listed = listedSet(window)
        let selected = state.workspaceID.flatMap { listed.contains($0) ? $0 : nil } ?? window.workspaceIDs.first
        record.workspaceKey = selected.map(WorkspaceKey.init(rawValue:))
        record.screenID = state.activeScreenID.map(ResourceID.init(rawValue:))
        record.profileWorkspaces = Dictionary(state.profileWorkspaces.compactMap { profile, workspace in
            listed.contains(workspace) ? (profile.rawValue, WorkspaceKey(rawValue: workspace)) : nil }, uniquingKeysWith: { first, _ in first })
        record.multiView = state.viewSet?.pruned(keeping: listed.contains).flatMap { $0.ids.count > 1 && $0.contains(selected ?? "") ? $0.record : nil }
        return record
    }
}
