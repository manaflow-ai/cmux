import Foundation
import Observation

/// The app's observable state. Sources (mock now, link-backed later) write into it.
@MainActor
@Observable
public final class AppStore {
    public var teams: [Team] { didSet { refreshAttentionCount() } }
    public var activeTeamID: String { didSet { refreshAttentionCount() } }
    /// Every Mac's workspaces. Setting the same value again changes nothing
    /// and notifies no one: a Mac's whole list arrives on every tree update,
    /// and a view reading it rebuilt itself for an unchanged list.
    public var workspaces: [Workspace] {
        get {
            access(keyPath: \.workspaces)
            return workspaceStorage
        }
        set {
            guard newValue != workspaceStorage else { return }
            withMutation(keyPath: \.workspaces) { workspaceStorage = newValue }
            workspacesRevision &+= 1
            refreshAttentionCount()
        }
    }
    @ObservationIgnored private var workspaceStorage: [Workspace]
    /// Moves on every change of `workspaces`: what reads them can key a memo
    /// on it instead of comparing every workspace (read it with `workspaces`).
    @ObservationIgnored public private(set) var workspacesRevision = 0
    /// The active team's workspaces that need attention (the Workspaces tab
    /// badge). Kept as a value that changes only with the count: the
    /// workspaces change on every Mac tree update while an agent works, and a
    /// tab bar reading them re-rendered (and rebuilt its items) each time.
    public private(set) var attentionCount = 0

    private func refreshAttentionCount() {
        let count = activeWorkspaces.count(where: \.needsAttention)
        if count != attentionCount { attentionCount = count }
    }

    /// Where each Mac's workspaces sit in `workspaces` (`[macID: [workspaceID: index]]`, the
    /// first row of an ID, as a linear `firstIndex` found it): `updateWorkspaces` looks a pushed
    /// row up in O(1), not O(workspaces) (RFD 0227 fix 4). Rebuilt on the first push after any
    /// other write (`workspacesRevision` moved: a topology change); a push keeps every index.
    @ObservationIgnored private var rowPositions: [String: [String: Int]] = [:]
    @ObservationIgnored private var rowPositionsRevision: Int?

    private func currentRowPositions() -> [String: [String: Int]] {
        guard rowPositionsRevision != workspacesRevision else { return rowPositions }
        var positions: [String: [String: Int]] = [:]
        for (index, workspace) in workspaceStorage.enumerated() where positions[workspace.macID]?[workspace.id] == nil {
            positions[workspace.macID, default: [:]][workspace.id] = index
        }
        rowPositions = positions
        rowPositionsRevision = workspacesRevision
        return positions
    }
    public var feed: [FeedEvent]
    /// The last tab the user had open per workspace on this device,
    /// persisted across launches through `tabMemory`.
    public private(set) var lastTabByWorkspace: [String: String] = [:]
    @ObservationIgnored private let tabMemory: TabMemory
    /// Load state of the active team's live data (skeletons until the first
    /// `hello` frame; a failure shows the list-level error state).
    public var teamDataState: LoadState = .loaded
    /// Whether the device has network (drives the offline banner).
    public var isOffline = false
    /// Plain live link status per Mac id ("Connected", "Reconnecting…"),
    /// shown in the Workspaces Mac section header. Empty in mock mode.
    public var macLinkStatus: [String: String] = [:]
    /// Raw connection and service details, shown only in Settings diagnostics.
    public var macLinkDiagnostics: [String: String] = [:]
    /// Live mode: where each Mac's workspaces came from (cached, live, ...).
    /// Empty states read this, never `workspaces` alone (`macDataPhase`).
    public var macData: [String: MacDataMachine] = [:]
    /// Live mode: this phone's connection to each Mac it dials. A connected one marks its Mac
    /// ``MacDevice/linked``, so every screen reads it as up.
    public var macConnection: [String: MacConnection] = [:] { didSet { markLinkedMacs() } }
    /// Live mode: why this phone's last try at each Mac failed (``MacReachability``); nil once it works.
    public var macFailure: [String: MacLinkFailure] = [:]
    /// Live mode: a Retry from a Mac's view, step by step (``MacRecoveryAttempt``).
    public var macRecovery: [String: MacRecoveryAttempt] = [:]
    /// What each Mac's host said it does (`version` service `capabilities`), for
    /// Macs this phone has linked to. Absent: unknown (older host, or never linked).
    public var macCapabilities: [String: Set<String>] = [:]
    /// True once live data drives the store (false in mock mode).
    public var tracksMacData = false
    /// How many Macs the signed-in account has in any team or its personal
    /// space (`GET /v1/me/macs`); nil until discovery first answers, and in
    /// mock mode. Zero means the Mac, if any, is signed in to another account.
    public var accountMacCount: Int?
    /// Optimistic workspaces still being created on their Mac. A tree
    /// refresh keeps them until the creation settles.
    public private(set) var pendingWorkspaceIDs: Set<String> = []
    /// Group edits (collapse, rename, color, delete, move) the Mac's list
    /// has not shown back yet: a tree refresh keeps them (`PendingGroupEdits`).
    @ObservationIgnored var groupEdits = PendingGroupEdits()
    /// The clock group edits are confirmed against (tests set it).
    @ObservationIgnored public var now: () -> Date = Date.init

    /// Forgets the group edits not yet shown back (sign-out, another account).
    public func resetGroupEdits() {
        groupEdits.removeAll()
    }
    /// Placeholder id → the real workspace id once its creation succeeds, so
    /// a screen opened on the placeholder follows the real workspace.
    public private(set) var workspaceAliases: [String: String] = [:]

    /// The account's teams or Macs are still on their way (live data, nothing answered yet): an
    /// empty list then means "loading", never "you have none".
    public var awaitsAccountData: Bool {
        teamDataState == .loading || (tracksMacData && accountMacCount == nil)
    }

    /// Phases of a remote load.
    public enum LoadState: Hashable, Sendable {
        case loading, loaded, failed
    }

    public init(teams: [Team], activeTeamID: String, workspaces: [Workspace], feed: [FeedEvent], tabMemory: TabMemory = .standard) {
        self.tabMemory = tabMemory
        lastTabByWorkspace = tabMemory.load()
        self.teams = teams
        self.activeTeamID = activeTeamID
        workspaceStorage = workspaces
        self.feed = feed
        refreshAttentionCount()
    }

    public var activeTeam: Team? {
        teams.first { $0.id == activeTeamID }
    }

    public func selectTeam(_ id: String) {
        guard teams.contains(where: { $0.id == id }) else { return }
        activeTeamID = id
        UserDefaults.standard.set(id, forKey: Self.lastTeamKey)
    }

    /// Setup's "Personal": makes the personal space active when the store
    /// lists it (mock data, or live once the account's spaces have loaded);
    /// false when it isn't listed yet (the live coordinator adds it).
    @discardableResult
    public func selectPersonalSpace() -> Bool {
        guard let id = teams.first(where: \.isPersonalSpace)?.id else { return false }
        selectTeam(id)
        return true
    }

    public func setAppearance(_ appearance: TeamAppearance, for teamID: String) {
        guard let index = teams.firstIndex(where: { $0.id == teamID }) else { return }
        teams[index].appearance = appearance
        if let data = try? JSONEncoder().encode(appearance) {
            UserDefaults.standard.set(data, forKey: Self.appearanceKey(teamID))
        }
    }

    /// Replaces the team list with the signed-in account's Stack teams. Macs
    /// stay mock until the `cmux-mobile-api` presence link exists: each team gets
    /// one of the sample Mac sets by position. Appearance is per user per team
    /// and persists locally until `PUT /v1/teams/:id/prefs` is wired.
    public func applyAccountTeams(_ accountTeams: [AccountTeam], selectedID: String?) {
        #if DEBUG
        let sampleMacs = AppStore.mock().teams.map(\.macs)
        #else
        // No sample Macs outside DEBUG: Macs come only from live data.
        let sampleMacs: [[MacDevice]] = []
        #endif
        teams = accountTeams.enumerated().map { index, team in
            Team(
                id: team.id,
                name: team.name,
                appearance: Self.storedAppearance(team.id),
                macs: sampleMacs.isEmpty ? [] : sampleMacs[index % sampleMacs.count]
            )
        }
        let remembered = UserDefaults.standard.string(forKey: Self.lastTeamKey)
        let candidates = [selectedID, remembered, teams.first?.id].compactMap { $0 }
        activeTeamID = candidates.first { id in teams.contains { $0.id == id } } ?? ""
    }

    /// Live mode: the account's teams with no sample Macs (Macs come from
    /// `GET /v1/teams/:id/macs` and presence). Keeps Macs already loaded.
    public func applyLiveTeams(_ accountTeams: [AccountTeam], selectedID: String?) {
        let known = Dictionary(teams.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        teams = accountTeams.map { team in
            Team(id: team.id, name: team.name, appearance: known[team.id]?.appearance ?? Self.storedAppearance(team.id),
                 macs: known[team.id]?.macs ?? [])
        }
        let remembered = UserDefaults.standard.string(forKey: Self.lastTeamKey)
        let candidates = [selectedID, remembered, teams.first?.id].compactMap { $0 }
        activeTeamID = candidates.first { id in teams.contains { $0.id == id } } ?? ""
    }

    /// Replaces a team's Macs (presence snapshot or update).
    public func setMacs(_ macs: [MacDevice], teamID: String) {
        let macs = linkMarked(macs)
        guard let index = teams.firstIndex(where: { $0.id == teamID }), teams[index].macs != macs else { return }
        teams[index].macs = macs
    }

    /// The Macs with ``MacDevice/linked`` set from this phone's links: the service's presence
    /// (``MacDevice/listedOnline``) arrives without it.
    func linkMarked(_ macs: [MacDevice]) -> [MacDevice] {
        macs.map { mac in
            var mac = mac
            mac.linked = macConnection[mac.id] == .connected
            return mac
        }
    }

    /// A link came up or went down: its Mac's ``MacDevice/linked`` follows, in one write.
    private func markLinkedMacs() {
        var next = teams
        var changed = false
        for team in next.indices {
            for index in next[team].macs.indices {
                let linked = macConnection[next[team].macs[index].id] == .connected
                guard next[team].macs[index].linked != linked else { continue }
                next[team].macs[index].linked = linked
                changed = true
            }
        }
        if changed { teams = next }
    }

    /// The team's picked Mac (``Team/pickedMacID``): the one this phone focuses.
    public func setPickedMac(_ macID: String?, teamID: String) {
        guard let index = teams.firstIndex(where: { $0.id == teamID }), teams[index].pickedMacID != macID else { return }
        teams[index].pickedMacID = macID
    }

    /// Replaces one Mac's workspaces, keeping the others.
    public func replaceWorkspaces(macID: String, with next: [Workspace]) {
        var next = next
        groupEdits.apply(to: &next, now: now())
        let merged = Self.reconciled(workspaces, macID: macID, with: next, keeping: pendingWorkspaceIDs)
        if merged != workspaces { workspaces = merged }
    }

    /// Reconciles metadata for existing rows without rebuilding or comparing
    /// every tab on the Mac. Topology changes still use `replaceWorkspaces`.
    /// O(rows pushed), not O(workspaces) (RFD 0227 fix 4): each row is found through
    /// `rowPositions`, compared alone, written in place, and moves the attention count by its
    /// own change. The result equals the linear lookup and whole recount
    /// (`WorkspaceRowIndexTests`).
    public func updateWorkspaces(macID: String, rows: [Workspace]) {
        var rows = rows
        groupEdits.apply(to: &rows, now: now())
        // A row that names another Mac moves its place off this Mac mid-push: a later row of
        // the same ID then finds the next one (or none) by the linear lookup, not the index's
        // place. Rare (a Mac reporting a row as another's), so it keeps the linear path.
        if rows.contains(where: { $0.macID != macID }) {
            var next = workspaceStorage
            for row in rows {
                guard !pendingWorkspaceIDs.contains(row.id),
                      let index = next.firstIndex(where: { $0.macID == macID && $0.id == row.id }),
                      next[index] != row else { continue }
                next[index] = row
            }
            workspaces = next
            return
        }
        guard let positions = currentRowPositions()[macID] else { return }
        // One write for the whole push: each `workspaces[index] = row` was a copy, a
        // whole-list compare and a notification of every reader, per row, on main.
        var writes: [Int: Workspace] = [:]
        for row in rows {
            guard !pendingWorkspaceIDs.contains(row.id), let index = positions[row.id],
                  (writes[index] ?? workspaceStorage[index]) != row else { continue }
            writes[index] = row
        }
        // A row pushed twice can end where it began: that index is no write.
        writes = writes.filter { workspaceStorage[$0.key] != $0.value }
        guard !writes.isEmpty else { return }
        var attention = 0
        for (index, row) in writes where workspaceStorage[index].needsAttention != row.needsAttention {
            attention += row.needsAttention ? 1 : -1
        }
        withMutation(keyPath: \.workspaces) {
            for (index, row) in writes { workspaceStorage[index] = row }
        }
        workspacesRevision &+= 1
        rowPositionsRevision = workspacesRevision // the same rows at the same places
        if attention != 0, activeTeam?.macs.contains(where: { $0.id == macID }) == true {
            attentionCount += attention
        }
    }

    /// `current` with one Mac's rows replaced by `next` in place: the Mac's
    /// block stays where its first (cached or live) row was, so the first live
    /// answer after a launch does not move that Mac's rows behind every other
    /// Mac's (a reorder the list animates). Other Macs' rows and this phone's
    /// pending creations stay where they are.
    nonisolated static func reconciled(_ current: [Workspace], macID: String, with next: [Workspace],
                                       keeping pending: Set<String>) -> [Workspace] {
        var result: [Workspace] = []
        result.reserveCapacity(current.count + next.count)
        var placed = false
        for workspace in current {
            if workspace.macID == macID, !pending.contains(workspace.id) {
                if !placed {
                    result += next
                    placed = true
                }
            } else {
                result.append(workspace)
            }
        }
        if !placed { result += next }
        return result
    }

    /// A Stack Auth team as the account reports it.
    public struct AccountTeam: Hashable, Sendable, Codable {
        public let id: String
        public let name: String

        public init(id: String, name: String) {
            self.id = id
            self.name = name
        }
    }

    static let lastTeamKey = "cmuxMobile.lastTeamID"
    private static func appearanceKey(_ teamID: String) -> String { "cmuxMobile.teamAppearance.\(teamID)" }

    private static func storedAppearance(_ teamID: String) -> TeamAppearance? {
        guard let data = UserDefaults.standard.data(forKey: appearanceKey(teamID)) else { return nil }
        return try? JSONDecoder().decode(TeamAppearance.self, from: data)
    }

    /// Workspaces on the active team's Macs.
    public var activeWorkspaces: [Workspace] {
        let macIDs = Set(activeTeam?.macs.map(\.id) ?? [])
        return workspaces.filter { macIDs.contains($0.macID) }
    }

    /// The tab a workspace opens to (`WorkspaceOpeningTab`): a tab an open asked for
    /// (`requestOpen`: a notification, a needs-you row, a search result, the relaunch
    /// restore), else the tab last on screen there in this launch (Leo 2026-11-14), else the
    /// active tab of the leftmost, topmost pane of the Mac's layout (user 2026-11-11;
    /// `WorkspaceLayout.topLeftTabID`), else the tab on screen on the Mac, else its first tab.
    /// The tab saved across launches does not pick a plain open; the relaunch restore asks for it.
    public func openingTab(for workspace: Workspace) -> WorkspaceTab? {
        WorkspaceOpeningTab(requested: requestedTabByWorkspace[workspace.id],
                            lastActive: lastActiveTabByWorkspace[workspace.id]).tab(in: workspace)
    }

    /// The tab the person chose in `workspace`, listed or not: the one an open asked for, else the
    /// one last on screen there in this launch. A tab missing from a list the Mac sent while its
    /// link came back is still this.
    public func chosenTab(for workspace: Workspace) -> String? {
        requestedTabByWorkspace[workspace.id] ?? lastActiveTabByWorkspace[workspace.id]
    }

    /// The tab on screen in each workspace in this launch (`noteOpened`): back to the list and
    /// into the workspace again, it opens there. Never saved, so after a relaunch a workspace
    /// first opens at its layout's top-left. Not observed: it only decides where the next
    /// screen of the workspace starts, and a tab switch must not rebuild the screen that is up.
    @ObservationIgnored public internal(set) var lastActiveTabByWorkspace: [String: String] = [:]

    /// Tabs an open asked for, per workspace, until the workspace's screen appears
    /// (`takeRequestedTab`). Never saved.
    public private(set) var requestedTabByWorkspace: [String: String] = [:]

    /// Opens `workspaceID` on `tabID` the next time its screen appears, instead of
    /// its layout's top-left tab; also remembers it as the tab on screen.
    public func requestOpen(tabID: String, in workspaceID: String) {
        let workspaceID = resolvedWorkspaceID(workspaceID)
        if requestedTabByWorkspace[workspaceID] != tabID { requestedTabByWorkspace[workspaceID] = tabID }
        noteOpened(tabID: tabID, in: workspaceID)
    }

    /// Consumes the request when the workspace's screen appears. Writes only when
    /// there is one: an observed write that changes nothing still notifies.
    public func takeRequestedTab(_ workspaceID: String) {
        let workspaceID = resolvedWorkspaceID(workspaceID)
        guard requestedTabByWorkspace[workspaceID] != nil else { return }
        requestedTabByWorkspace[workspaceID] = nil
    }

    /// When this device last opened each workspace (this session): "Done"
    /// stays cleared until the workspace has newer activity.
    public private(set) var seenAt: [String: Date] = [:]

    public func markSeen(_ workspaceID: String, at date: Date = Date()) {
        seenAt[resolvedWorkspaceID(workspaceID)] = date
    }

    /// Records the tab on screen in a workspace (every activation).
    public func noteOpened(tabID: String, in workspaceID: String) {
        let workspaceID = resolvedWorkspaceID(workspaceID)
        lastActiveTabByWorkspace[workspaceID] = tabID
        guard lastTabByWorkspace[workspaceID] != tabID else { return }
        lastTabByWorkspace[workspaceID] = tabID
        tabMemory.save(lastTabByWorkspace)
    }

    public func workspace(id: String) -> Workspace? {
        let id = resolvedWorkspaceID(id)
        return workspaces.first { $0.id == id }
    }

    /// The workspace as this phone last saved it (the live snapshot on disk), for a screen that
    /// opens before `workspaces` lists it: a cold open from a notification while the list loads,
    /// a workspace past the first screen of cached rows. Nil when the phone never saved it.
    /// Live mode sets it (`LiveCoordinator`); it is never observed and reads no network.
    @ObservationIgnored public var savedWorkspace: (String) -> Workspace? = { _ in nil }

    /// Follows a created placeholder to its real workspace id.
    public func resolvedWorkspaceID(_ id: String) -> String {
        workspaceAliases[id] ?? id
    }

    /// Reveal Workspace in List (the Mac's Reveal Workspace in Sidebar): the Workspaces list
    /// scrolls to this workspace's row and flashes it. `id` moves on each request, so the same
    /// workspace can be revealed again.
    public struct RevealRequest: Equatable, Sendable {
        public var workspaceID: String
        public var id: Int
    }

    public private(set) var revealRequest: RevealRequest?

    public func requestReveal(_ workspaceID: String) {
        revealRequest = RevealRequest(workspaceID: resolvedWorkspaceID(workspaceID), id: (revealRequest?.id ?? 0) + 1)
    }

    /// Workspaces this phone just created: their first tab opens ready to
    /// type (keyboard up), like a new chat in ChatGPT or Claude.
    public private(set) var focusOnOpenWorkspaceIDs: Set<String> = []

    public func requestFocusOnOpen(_ workspaceID: String) {
        focusOnOpenWorkspaceIDs.insert(resolvedWorkspaceID(workspaceID))
    }

    /// Whether a workspace has a focus request waiting (placeholder or the
    /// real id it became). A read: building a workspace screen, which a
    /// navigation destination does on every update, calls only this.
    public func wantsFocusOnOpen(_ workspaceID: String) -> Bool {
        focusOnOpenWorkspaceIDs.contains(workspaceID) || focusOnOpenWorkspaceIDs.contains(resolvedWorkspaceID(workspaceID))
    }

    /// True once per request (placeholder or the real id it became). Writes
    /// only when there is a request: `Set.remove` on an observed property
    /// notifies observers even when it removes nothing, and a view update
    /// that notifies what it reads re-runs itself forever (verify/e2e-matrix.md #4).
    public func takeFocusOnOpen(_ workspaceID: String) -> Bool {
        guard wantsFocusOnOpen(workspaceID) else { return false }
        return focusOnOpenWorkspaceIDs.remove(workspaceID) != nil
            || focusOnOpenWorkspaceIDs.remove(resolvedWorkspaceID(workspaceID)) != nil
    }

    public func isPending(_ workspaceID: String) -> Bool {
        pendingWorkspaceIDs.contains(workspaceID)
    }

    /// Adds an optimistic workspace (creation in flight).
    public func insertPending(_ workspace: Workspace) {
        pendingWorkspaceIDs.insert(workspace.id)
        workspaces.append(workspace)
    }

    /// The creation succeeded: the placeholder becomes `real`. When the ids
    /// differ (the Mac assigned its own), the placeholder row is dropped,
    /// `real` is added unless a tree refresh already brought it, and the
    /// placeholder id aliases to it.
    public func resolvePending(_ placeholderID: String, with real: Workspace) {
        pendingWorkspaceIDs.remove(placeholderID)
        if real.id == placeholderID {
            if let index = workspaces.firstIndex(where: { $0.id == placeholderID }) { workspaces[index] = real }
            return
        }
        workspaces.removeAll { $0.id == placeholderID }
        if !workspaces.contains(where: { $0.id == real.id }) { workspaces.append(real) }
        workspaceAliases[placeholderID] = real.id
    }

    /// The creation failed: the placeholder disappears.
    public func removePending(_ placeholderID: String) {
        pendingWorkspaceIDs.remove(placeholderID)
        workspaces.removeAll { $0.id == placeholderID }
        if lastTabByWorkspace.removeValue(forKey: placeholderID) != nil { tabMemory.save(lastTabByWorkspace) }
        lastActiveTabByWorkspace[placeholderID] = nil
        if requestedTabByWorkspace[placeholderID] != nil { requestedTabByWorkspace[placeholderID] = nil }
    }

    /// Renames a workspace in place. Returns the previous title (for a
    /// rollback), or nil when the workspace is unknown.
    @discardableResult
    public func renameWorkspace(_ workspaceID: String, to title: String) -> String? {
        let workspaceID = resolvedWorkspaceID(workspaceID)
        guard let index = workspaces.firstIndex(where: { $0.id == workspaceID }) else { return nil }
        let old = workspaces[index].title
        workspaces[index].title = title
        return old
    }

    /// Removes a closed workspace and forgets its last tab. Returns it with
    /// its position, so a refused close can put it back.
    @discardableResult
    public func removeWorkspace(_ workspaceID: String) -> (workspace: Workspace, index: Int)? {
        let workspaceID = resolvedWorkspaceID(workspaceID)
        guard let index = workspaces.firstIndex(where: { $0.id == workspaceID }) else { return nil }
        let removed = workspaces.remove(at: index)
        if lastTabByWorkspace.removeValue(forKey: workspaceID) != nil { tabMemory.save(lastTabByWorkspace) }
        lastActiveTabByWorkspace[workspaceID] = nil
        return (removed, index)
    }

    /// Puts back a workspace whose close the Mac refused.
    public func restoreWorkspace(_ workspace: Workspace, at index: Int) {
        guard !workspaces.contains(where: { $0.id == workspace.id }) else { return }
        workspaces.insert(workspace, at: min(index, workspaces.count))
    }

    /// Appends a tab to a workspace (new tabs go last, as in Safari).
    public func appendTab(_ tab: WorkspaceTab, to workspaceID: String) {
        let workspaceID = resolvedWorkspaceID(workspaceID)
        guard let index = workspaces.firstIndex(where: { $0.id == workspaceID }) else { return }
        workspaces[index].tabs.append(tab)
        workspaces[index].lastActivityAt = Date()
    }

    /// Renames a tab in place; returns the old title (for a rollback).
    @discardableResult
    public func renameTab(_ tabID: String, in workspaceID: String, to title: String) -> String? {
        let workspaceID = resolvedWorkspaceID(workspaceID)
        guard let index = workspaces.firstIndex(where: { $0.id == workspaceID }),
              let position = workspaces[index].tabs.firstIndex(where: { $0.id == tabID }) else { return nil }
        let old = workspaces[index].tabs[position].title
        workspaces[index].tabs[position].title = title
        return old
    }

    /// Changes a tab in place; returns it as it was (for a rollback).
    @discardableResult
    public func updateTab(_ tabID: String, in workspaceID: String, _ change: (inout WorkspaceTab) -> Void) -> WorkspaceTab? {
        let workspaceID = resolvedWorkspaceID(workspaceID)
        guard let index = workspaces.firstIndex(where: { $0.id == workspaceID }),
              let position = workspaces[index].tabs.firstIndex(where: { $0.id == tabID }) else { return nil }
        let old = workspaces[index].tabs[position]
        change(&workspaces[index].tabs[position])
        return old
    }

    /// Moves a tab to `position` in its workspace; returns where it was (for a rollback).
    @discardableResult
    public func moveTab(_ tabID: String, in workspaceID: String, to position: Int) -> Int? {
        let workspaceID = resolvedWorkspaceID(workspaceID)
        guard let index = workspaces.firstIndex(where: { $0.id == workspaceID }),
              let from = workspaces[index].tabs.firstIndex(where: { $0.id == tabID }) else { return nil }
        let tab = workspaces[index].tabs.remove(at: from)
        workspaces[index].tabs.insert(tab, at: max(0, min(position, workspaces[index].tabs.count)))
        return from
    }

    /// Sets a workspace's pane layout (a drag on the Panes page, before the Mac lists it, or its rollback).
    public func setLayout(_ layout: WorkspaceLayout?, in workspaceID: String) {
        let workspaceID = resolvedWorkspaceID(workspaceID)
        guard let index = workspaces.firstIndex(where: { $0.id == workspaceID }) else { return }
        workspaces[index].layout = layout
    }

    /// Puts back a tab whose close the Mac refused, at its old position.
    public func insertTab(_ tab: WorkspaceTab, at position: Int, in workspaceID: String) {
        let workspaceID = resolvedWorkspaceID(workspaceID)
        guard let index = workspaces.firstIndex(where: { $0.id == workspaceID }),
              !workspaces[index].tabs.contains(where: { $0.id == tab.id }) else { return }
        workspaces[index].tabs.insert(tab, at: min(position, workspaces[index].tabs.count))
    }

    /// Removes a tab. Returns the tab that should be on screen next when the
    /// removed one was the remembered tab: its right neighbor, else its left.
    @discardableResult
    public func removeTab(_ tabID: String, from workspaceID: String) -> WorkspaceTab? {
        let workspaceID = resolvedWorkspaceID(workspaceID)
        guard let index = workspaces.firstIndex(where: { $0.id == workspaceID }),
              let position = workspaces[index].tabs.firstIndex(where: { $0.id == tabID }) else { return nil }
        workspaces[index].tabs.remove(at: position)
        let tabs = workspaces[index].tabs
        let next = tabs.isEmpty ? nil : tabs[min(position, tabs.count - 1)]
        if lastTabByWorkspace[workspaceID] == tabID || lastActiveTabByWorkspace[workspaceID] == tabID {
            if let next {
                noteOpened(tabID: next.id, in: workspaceID)
            } else {
                lastActiveTabByWorkspace[workspaceID] = nil
                if lastTabByWorkspace.removeValue(forKey: workspaceID) != nil { tabMemory.save(lastTabByWorkspace) }
            }
        }
        return next
    }
}
