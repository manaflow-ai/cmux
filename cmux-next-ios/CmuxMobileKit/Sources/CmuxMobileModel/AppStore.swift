import Foundation
import Observation

/// The app's observable state. Sources (mock now, link-backed later) write into it.
@MainActor
@Observable
public final class AppStore {
    /// Whether the person is moving the Workspaces list too fast to read it: the list says so,
    /// and what brings it a change of structure waits for it (`ListMotion`).
    @ObservationIgnored public let listMotion = ListMotion()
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
            // Every row shows this phone's fold of its group, never the Mac's (`WorkspaceGroupFolds`).
            var newValue = newValue
            groupFolds.apply(to: &newValue)
            // One pass: equal lists change nothing; rows changed where they were are noted by
            // id (`rowsChanged(since:)`), so what reads the list can update those rows alone.
            var inPlace: Set<String>? = []
            var attention = 0
            if newValue.count == workspaceStorage.count {
                let activeMacIDs = Set(activeTeam?.macs.map(\.id) ?? [])
                for (new, old) in zip(newValue, workspaceStorage) where new != old {
                    guard new.id == old.id, new.macID == old.macID else {
                        inPlace = nil
                        break
                    }
                    inPlace?.insert(new.id)
                    if new.needsAttention != old.needsAttention, activeMacIDs.contains(new.macID) {
                        attention += new.needsAttention ? 1 : -1
                    }
                }
                if inPlace?.isEmpty == true { return }
            } else {
                inPlace = nil
            }
            withMutation(keyPath: \.workspaces) { workspaceStorage = newValue }
            workspacesRevision &+= 1
            noteRowChange(inPlace)
            if inPlace != nil {
                // Rows changed where they were: the badge moves by theirs alone.
                if attention != 0 { attentionCount += attention }
            } else {
                refreshAttentionCount()
            }
        }
    }

    /// One change of `workspaces` that only changed rows where they were (no row came, went or
    /// moved): the revision it made and the rows' ids.
    public struct RowChange: Equatable, Sendable {
        public var revision: Int
        public var ids: Set<String>
    }

    /// The newest in-place changes, oldest first, with consecutive revisions; emptied by any
    /// other change. A few frames' worth: a reader further behind rebuilds.
    @ObservationIgnored public private(set) var rowChanges: [RowChange] = []

    private func noteRowChange(_ ids: Set<String>?) {
        guard let ids else {
            rowChanges.removeAll()
            return
        }
        rowChanges.append(RowChange(revision: workspacesRevision, ids: ids))
        if rowChanges.count > 8 { rowChanges.removeFirst(rowChanges.count - 8) }
    }

    /// The rows changed in place since `revision` (`workspacesRevision` as a reader last saw
    /// it), or nil when the list changed otherwise since (rows came, went or moved) or the
    /// changes are older than the few kept.
    public func rowsChanged(since revision: Int) -> Set<String>? {
        if revision == workspacesRevision { return [] }
        guard revision < workspacesRevision, let first = rowChanges.first, first.revision <= revision &+ 1,
              rowChanges.last?.revision == workspacesRevision else { return nil }
        var ids: Set<String> = []
        for change in rowChanges where change.revision > revision { ids.formUnion(change.ids) }
        return ids
    }
    @ObservationIgnored private var workspaceStorage: [Workspace]
    /// Moves on every change of `workspaces`: what reads them can key a memo
    /// on it instead of comparing every workspace. Observed, so a view or an
    /// `onChange` can follow the workspaces by this one integer (comparing every
    /// workspace on each Mac update ran while the person scrolled).
    public private(set) var workspacesRevision = 0
    /// Where each workspace is in `workspaces`, by id, as of `workspaceIndexRevision`
    /// (`updateWorkspaces` finds a changed row without scanning the list).
    @ObservationIgnored private var workspaceIndex: [String: Int] = [:]
    @ObservationIgnored private var workspaceIndexRevision = -1
    /// Row writes by `updateWorkspaces` (tests: O(changed) per publication).
    @ObservationIgnored public private(set) var rowWrites = 0
    /// The active team's workspaces that need attention (the Workspaces tab
    /// badge). Kept as a value that changes only with the count: the
    /// workspaces change on every Mac tree update while an agent works, and a
    /// tab bar reading them re-rendered (and rebuilt its items) each time.
    public private(set) var attentionCount = 0

    private func refreshAttentionCount() {
        let macIDs = Set(activeTeam?.macs.map(\.id) ?? [])
        var count = 0
        var any = false
        for workspace in workspaceStorage where macIDs.contains(workspace.macID) {
            any = true
            if workspace.needsAttention { count += 1 }
        }
        if count != attentionCount { attentionCount = count }
        if any != hasActiveWorkspaces { hasActiveWorkspaces = any }
    }
    public var feed: [FeedEvent]
    /// The last tab the user had open per workspace on this device,
    /// persisted across launches through `tabMemory` (a row a workspace, never the whole map).
    public internal(set) var lastTabByWorkspace: [String: String] = [:]
    @ObservationIgnored let tabMemory: TabMemory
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
    /// Each connected Mac's live link report (path, round trip, keystroke echo), refreshed about once a
    /// second while a view that shows it is on screen (``followLinkReports()``). Empty in mock mode
    /// unless a DEBUG capture fills it.
    public var macLinkReport: [String: MacLinkReport] = [:]
    /// Reads every connected Mac's report into ``macLinkReport`` (the live coordinator sets it).
    @ObservationIgnored public var readLinkReports: (@MainActor () -> Void)?
    /// Live mode: where each Mac's workspaces came from (cached, live, ...).
    /// Empty states read this, never `workspaces` alone (`macDataPhase`).
    public var macData: [String: MacDataMachine] = [:]
    /// Live mode: this phone's connection to each Mac it dials.
    public var macConnection: [String: MacConnection] = [:]
    /// Live mode: Macs still starting cmux while this phone waits for their list (``MacStarting``).
    public internal(set) var macStarting: [String: MacStarting] = [:]
    /// Live mode: Macs whose host refused this phone's workspace list while the link is up (``MacWorkspacesRefusal``).
    public internal(set) var macWorkspacesRefusal: [String: MacWorkspacesRefusal] = [:]

    /// Live mode: Macs whose workspace list is still being read (a bind, a rebind's try, a paged read
    /// that goes on) and is not whole yet. The list says "Updating…" while one of its Macs is here,
    /// whatever its data phase says: a long read over a slow relay, after a failure or under first
    /// rows, is still coming (the TURN rig, 2026-12-08: dimmed rows for 70 s with nothing said).
    public internal(set) var macListReading: Set<String> = []

    /// Live mode: Macs showing part of their list (a long list's first pages, read on): "Updating…"
    /// shows at once over them, with no slow-refresh wait, since the rows on screen are not the list.
    public internal(set) var macListPartial: Set<String> = []

    public func setMacListReading(_ reading: Bool, macID: String) {
        guard macListReading.contains(macID) != reading else { return }
        if reading { macListReading.insert(macID) } else { macListReading.remove(macID) }
    }

    public func setMacListPartial(_ partial: Bool, macID: String) {
        guard macListPartial.contains(macID) != partial else { return }
        if partial { macListPartial.insert(macID) } else { macListPartial.remove(macID) }
    }
    /// Live mode: which offline Macs this phone can start cmux on, and each start it asked for (``MacStarts``).
    public var macStarts = MacStarts()
    /// Asks a Mac to start cmux (the offline empty state's Start cmux); the live coordinator sets it.
    @ObservationIgnored public var startMac: (@MainActor (String) -> Void)?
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
    /// Group edits (rename, color, delete, move) the Mac's list
    /// has not shown back yet: a tree refresh keeps them (`PendingGroupEdits`).
    @ObservationIgnored var groupEdits = PendingGroupEdits()
    /// This phone's fold of each workspace group, kept apart from the Mac's: every row written to
    /// `workspaces` shows it (`WorkspaceGroupFolds`).
    @ObservationIgnored public let groupFolds: WorkspaceGroupFolds
    /// Bumped by each fold this phone changes (`setGroupCollapsed`). A group with no row here (an
    /// empty group's header) has no row to carry its fold, so what draws such a header reads this:
    /// without it a tap on an empty group saved the fold and nothing redrew.
    public private(set) var groupFoldsRevision = 0
    /// The clock group edits are confirmed against (tests set it).
    @ObservationIgnored public var now: () -> Date = Date.init
    /// What each Mac said it closed, and why (`ClosedLedger`): a screen showing it lands at once.
    @ObservationIgnored public internal(set) var closedOnMac: [String: ClosedLedger] = [:]
    /// The workspace whose page is on screen (its id), set by that page: a close of it keeps its
    /// row until the page has gone, so the list shows the row leave (`releaseClosedRow`).
    @ObservationIgnored public var workspaceOnScreen: String?
    /// Closed workspaces whose rows stay until their page has left the screen.
    @ObservationIgnored public internal(set) var heldClosedRows: Set<String> = []
    /// Bumped by each close a Mac says (`noteClosed`): a page on what closed reads it to leave at
    /// once, even when the list it sees has not changed (its own row is held, `heldClosedRows`).
    public internal(set) var closedRevision = 0
    /// The line for the screen the person was moved to after what they used closed, outside a
    /// workspace page (the Workspaces list, a chat pushed from Home): shown once, then cleared.
    public var closeNotice: CloseNotice?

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

    /// `groupFolds`: the app passes `.standard` (kept across launches); tests and demos get a fresh one.
    public init(teams: [Team], activeTeamID: String, workspaces: [Workspace], feed: [FeedEvent], tabMemory: TabMemory = .standard,
                groupFolds: WorkspaceGroupFolds = .inMemory()) {
        self.tabMemory = tabMemory
        self.groupFolds = groupFolds
        var workspaces = workspaces
        groupFolds.apply(to: &workspaces)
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
        guard let index = teams.firstIndex(where: { $0.id == teamID }), teams[index].macs != macs else { return }
        notePresence(from: teams[index].macs, to: macs)
        teams[index].macs = macs
    }

    // MARK: Presence settling (T134)

    /// How long a Mac that went quiet without a word (presence offline, no reason) counts as not
    /// known to be gone. The Mac's signaling socket resets on its own (a Worker deploy, a network
    /// change, the app returning from the background) and presence says offline meanwhile: most are
    /// back in a second or two, the rig's longest took 13 to 16 s (``MacDevice/following(link:)``).
    /// 20 s outlasts that with margin; a Mac really gone says so 20 s later, and a task sent
    /// meanwhile waits for its link (60 s) before it gives the draft back.
    public static let presenceSettle: TimeInterval = 20

    /// When each Mac went quiet without a word, as this phone saw it go (from online).
    @ObservationIgnored private var quietSince: [String: Date] = [:]
    /// Bumped when a quiet Mac's window ends, so what reads ``isPresenceUnsettled(macID:)`` looks again.
    private var presenceSettled = 0

    /// Whether `macID` went quiet without a word less than ``presenceSettle`` ago: not known to be gone.
    public func isPresenceUnsettled(macID: String) -> Bool {
        _ = presenceSettled
        guard let since = quietSince[macID] else { return false }
        return now().timeIntervalSince(since) < Self.presenceSettle
    }

    /// Stamps a Mac that went from online to quiet without a word; one that is back, or said why it
    /// went, has no stamp. A Mac first listed offline was not seen going: it is settled already.
    private func notePresence(from old: [MacDevice], to new: [MacDevice]) {
        let wasOnline = Set(old.filter(\.isOnline).map(\.id))
        let at = now()
        var stamped = false
        for mac in new {
            if mac.isOnline || mac.offlineReason != nil {
                quietSince[mac.id] = nil
            } else if quietSince[mac.id] == nil, wasOnline.contains(mac.id) {
                quietSince[mac.id] = at
                stamped = true
            }
        }
        let listed = Set(new.map(\.id))
        for id in Set(old.map(\.id)).subtracting(listed) { quietSince[id] = nil }
        // One wake per stamp, each at its own window's end (a later stamp never delays an earlier one).
        guard stamped else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.presenceSettle))
            self?.presenceSettled &+= 1
        }
    }

    /// The team's picked Mac (``Team/pickedMacID``): the one this phone focuses.
    public func setPickedMac(_ macID: String?, teamID: String) {
        guard let index = teams.firstIndex(where: { $0.id == teamID }), teams[index].pickedMacID != macID else { return }
        teams[index].pickedMacID = macID
    }

    /// Collapse or expand one workspace group on this phone only: every member row shows the new
    /// fold at once, and it is saved for the next launch. Nothing goes to the Mac, so nothing can
    /// fail, and the Mac's sidebar keeps its own fold.
    public func setGroupCollapsed(_ groupID: String, on macID: String, _ collapsed: Bool) {
        if groupFolds.set(macID: macID, groupID: groupID, collapsed: collapsed) { groupFoldsRevision &+= 1 }
        // The setter gives every row of the group the fold just saved (a group with no row
        // changes no row: `groupFoldsRevision` tells its header).
        workspaces = workspaceStorage
    }

    /// Replaces one Mac's workspaces, keeping the others.
    public func replaceWorkspaces(macID: String, with next: [Workspace]) {
        var next = next
        groupEdits.apply(to: &next, now: now())
        groupFolds.apply(to: &next)
        if !heldClosedRows.isEmpty { heldClosedRows.subtract(next.map(\.id)) }
        let merged = Self.reconciled(workspaces, macID: macID, with: next, keeping: pendingWorkspaceIDs.union(heldClosedRows))
        if merged != workspaces { workspaces = merged }
    }

    /// Reconciles metadata for existing rows without rebuilding or comparing
    /// every tab on the Mac. Topology changes still use `replaceWorkspaces`.
    /// O(changed rows): each row is found by id (`workspaceIndex`), and every change of one
    /// publication lands in one write, one notification and one revision, with the attention
    /// count moved by the changed rows alone. A busy Mac publishes once a display frame
    /// (`WorkspaceSync`), and each row written on its own copied, compared and recounted the
    /// whole list per row.
    ///
    /// `keepingPlaces`: the rows come from a tree whose order the store does not hold yet (a long
    /// list's whole tree waits its turn, `WorkspaceSync.flushPublication`). Each keeps the place
    /// the store has for it (its position in the Mac's order, its pin, its group) and takes the
    /// rest: a row's position there is its index among every row, so one workspace added at the
    /// top renumbers them all, and a row written with its new number among rows still at their
    /// old ones read as a move.
    public func updateWorkspaces(macID: String, rows: [Workspace], keepingPlaces: Bool = false) {
        guard !rows.isEmpty else { return }
        var rows = rows
        groupEdits.apply(to: &rows, now: now())
        groupFolds.apply(to: &rows)
        var changes: [(index: Int, row: Workspace)] = []
        for var row in rows {
            guard !pendingWorkspaceIDs.contains(row.id), let index = index(ofWorkspace: row.id, macID: macID) else { continue }
            if keepingPlaces {
                let held = workspaceStorage[index]
                row.isPinned = held.isPinned
                row.pinIndex = held.pinIndex
                row.pinItemID = held.pinItemID
                row.isArchived = held.isArchived
                row.isPinnedInGroup = held.isPinnedInGroup
                row.sidebarIndex = held.sidebarIndex
                row.group = held.group
            }
            guard workspaceStorage[index] != row else { continue }
            changes.append((index, row))
        }
        guard !changes.isEmpty else { return }
        let activeMacIDs = Set(activeTeam?.macs.map(\.id) ?? [])
        var attention = attentionCount
        withMutation(keyPath: \.workspaces) {
            for change in changes {
                if activeMacIDs.contains(macID) {
                    attention += (change.row.needsAttention ? 1 : 0) - (workspaceStorage[change.index].needsAttention ? 1 : 0)
                }
                workspaceStorage[change.index] = change.row
            }
        }
        rowWrites += changes.count
        let indexWasCurrent = workspaceIndexRevision == workspacesRevision
        workspacesRevision &+= 1
        noteRowChange(Set(changes.map(\.row.id)))
        // Rows changed in place: every row is still where it was.
        if indexWasCurrent { workspaceIndexRevision = workspacesRevision }
        if attention != attentionCount { attentionCount = attention }
    }

    /// The position of workspace `id` of `macID`, from the id map (rebuilt only after the list
    /// itself changed shape); a repeated id on another Mac falls back to a scan.
    private func index(ofWorkspace id: String, macID: String) -> Int? {
        if workspaceIndexRevision != workspacesRevision {
            var map: [String: Int] = [:]
            map.reserveCapacity(workspaceStorage.count)
            for (offset, workspace) in workspaceStorage.enumerated() where map[workspace.id] == nil { map[workspace.id] = offset }
            workspaceIndex = map
            workspaceIndexRevision = workspacesRevision
        }
        guard let index = workspaceIndex[id] else { return nil }
        if workspaceStorage[index].macID == macID { return index }
        return workspaceStorage.firstIndex { $0.macID == macID && $0.id == id }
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
    public struct AccountTeam: Hashable, Sendable {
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
    /// Whether the active space has a workspace. Kept with the attention count, so a view that
    /// asks reads a flag that changes only when the space empties or fills, not the workspaces
    /// (which change on every Mac update: the Workspaces page re-ran its whole body for each).
    public private(set) var hasActiveWorkspaces = false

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

    /// Tabs a link or a tapped notification shows on its workspace's screen that is already up,
    /// per workspace, until that screen takes them (`takeShownTab`). Never saved.
    public private(set) var shownTabByWorkspace: [String: String] = [:]

    /// Shows `tabID` on `workspaceID`'s screen that is up now, in place: that screen selects it
    /// (`WorkspaceTabsSource`), and no second screen of the workspace is built. Also a request
    /// (`requestOpen`), so a screen not built yet opens on it.
    public func showInPlace(tabID: String, in workspaceID: String) {
        requestOpen(tabID: tabID, in: workspaceID)
        let workspaceID = resolvedWorkspaceID(workspaceID)
        if shownTabByWorkspace[workspaceID] != tabID { shownTabByWorkspace[workspaceID] = tabID }
    }

    /// The tab a link asked the workspace's screen that is up to show (`showInPlace`), if any.
    public func shownTab(in workspaceID: String) -> String? {
        shownTabByWorkspace[resolvedWorkspaceID(workspaceID)]
    }

    /// Consumes the in-place request once the screen shows the tab.
    public func takeShownTab(_ workspaceID: String) {
        let workspaceID = resolvedWorkspaceID(workspaceID)
        guard shownTabByWorkspace[workspaceID] != nil else { return }
        shownTabByWorkspace[workspaceID] = nil
    }

    /// When this device last opened each workspace (this session): "Done"
    /// stays cleared until the workspace has newer activity.
    public private(set) var seenAt: [String: Date] = [:]

    public func markSeen(_ workspaceID: String, at date: Date = Date()) {
        seenAt[resolvedWorkspaceID(workspaceID)] = date
    }

    /// Forgets this device's open of a workspace (Mark as Unread): its row shows the Mac's
    /// unread flag again.
    public func clearSeen(_ workspaceID: String) {
        let workspaceID = resolvedWorkspaceID(workspaceID)
        guard seenAt[workspaceID] != nil else { return }
        seenAt[workspaceID] = nil
    }

    /// Whether the workspace's row shows it unread on this device (`Workspace.showsUnread`).
    public func showsUnread(_ workspace: Workspace) -> Bool {
        workspace.showsUnread(seenAt: seenAt[resolvedWorkspaceID(workspace.id)])
    }

    /// Records the tab on screen in a workspace (every activation).
    public func noteOpened(tabID: String, in workspaceID: String) {
        let workspaceID = resolvedWorkspaceID(workspaceID)
        lastActiveTabByWorkspace[workspaceID] = tabID
        guard lastTabByWorkspace[workspaceID] != tabID else { return }
        lastTabByWorkspace[workspaceID] = tabID
        tabMemory.set(tabID, for: workspaceID)
    }

    /// The workspace `id`. One id can be listed under two of the team's Macs: a Mac that
    /// registered again (a new device id, the same machine) leaves its old registration in the
    /// list, offline, with the rows the phone saved for it. The copy on the Mac answering now
    /// wins, then one on an online Mac, then the first: the stale copy named the old Mac and its
    /// old surfaces, so its terminal pages never attached (2026-12-02).
    public func workspace(id: String) -> Workspace? {
        let id = resolvedWorkspaceID(id)
        var best: Workspace?
        var bestRank = -1
        for workspace in workspaces where workspace.id == id {
            let rank = workspaceRank(macID: workspace.macID)
            if rank > bestRank {
                best = workspace
                bestRank = rank
            }
            if rank == 2 { break }
        }
        return best
    }

    /// Among the active team's Macs only (a team switch keeps the other team's rows a while):
    /// 2: its list is live and its link connected now; 1: presence says it is online; 0: neither.
    private func workspaceRank(macID: String) -> Int {
        guard let mac = activeTeam?.macs.first(where: { $0.id == macID }) else { return 0 }
        if macData[macID]?.source == .live, macConnection[macID] == .connected { return 2 }
        return mac.isOnline ? 1 : 0
    }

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
        if lastTabByWorkspace.removeValue(forKey: placeholderID) != nil { tabMemory.set(nil, for: placeholderID) }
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
        if lastTabByWorkspace.removeValue(forKey: workspaceID) != nil { tabMemory.set(nil, for: workspaceID) }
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
                if lastTabByWorkspace.removeValue(forKey: workspaceID) != nil { tabMemory.set(nil, for: workspaceID) }
            }
        }
        return next
    }
}
