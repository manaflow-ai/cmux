#if os(iOS)
#if DEBUG
import CmuxMobileAgentChat
#endif
import CmuxMobileDesign
import CmuxMobileModel
import CmuxSpinner
import CmuxTelemetryUplink
import SwiftUI
import os

private let theme = CmuxMobileTheme.standard
/// PROBE (scratch): every row menu built, in either list, and a switch that makes every build return nil.
private let probeMenuLog = Logger(subsystem: "dev.cmux.mobile", category: "metal-hold")

/// SPEC 11.1: the Workspaces tab, an inbox ordered by what needs the user.
///
/// - **Needs You** (only when not empty), then **Recent** (newest activity
///   first), then one folded line per offline Mac that expands in place.
/// - Two-line rows, Mail style: the name and its time, then the status in
///   words naming the agent and its task ("Claude is waiting · Refactor
///   transport layer"), or the branch when idle. A leading gutter holds a
///   warning disc, a spinner or a dot.
/// - The Mac filter is a toolbar menu, remembered per team (`MacFilter`).
///   The navigation subtitle says what is filtered or how many need you.
/// - A tap opens the last tab used here (else the Mac's active tab); a
///   needs-you workspace opens on its waiting tab. Hold a row for its tabs,
///   Rename and Close; swipe left for Close and Rename.
public struct WorkspacesList: View {
    let store: AppStore
    let creator: WorkspaceCreator
    /// Pushes a workspace (the new one, right after a tap).
    let open: (Workspace) -> Void
    /// The signed-in account, for "sign in as …" in the empty state.
    var accountEmail: String?
    /// Links a Mac (live only): a Mac whose list the phone does not have.
    var reconnect: ((String) -> Void)?
    /// Moves the link to a Mac (live only; nothing when it is already the
    /// link's Mac). Called whenever the list is filtered to an online Mac or
    /// one of its workspaces opens (`MacScope.macToLink`).
    var linking: MacLinking?
    /// Pull to refresh (live only).
    var refresh: (() async -> Void)?
    /// Moves to another team (the empty state offers the team where a Mac is).
    var switchTeam: ((String) -> Void)?
    /// Opens Settings → Account (the empty state, when no Mac uses this account).
    var openAccount: (() -> Void)?
    /// The terminal pages: a pressed row starts its opening tab's attach ahead of the page.
    var terminal: (any TerminalTabContent)?
    /// The workspace open beside the list (the Workspaces split view, as the Mac's sidebar
    /// selection): its row keeps the press fill. Nil when the page is pushed over the list.
    var selectedWorkspaceID: String?
    @State private var filter: MacFilter
    /// Reloads the failed team/Mac discovery, not just already-connected workspaces.
    var retryLoad: (() async -> Void)?
    @State private var query = ""
    /// Counts the bar's Search tab taps (``ShellModel``'s `openWorkspacesSearch`): each new count
    /// opens the search field, focused, keyboard up (``openSearch()``).
    var searchRequest = 0
    /// The last ``searchRequest`` acted on, so a list built after the tap (its first visit) opens
    /// the field once, and one shown again later does not.
    @State private var handledSearchRequest = 0
    @State private var searchPresented = false
    @FocusState private var searchFocused: Bool
    /// Offline Macs whose rows are unfolded (this session).
    @State private var unfolded: Set<String> = []
    /// Holds "Updating…" until a refresh over the rows has run ``QuietStatusGate/threshold``
    /// (``updatesOverRows``): a quick refresh says nothing.
    @State private var updatingGate = QuietStatusGate()
    /// "Updating…" for the shell's top toast (``ConnectionBannerState/updating(id:identity:)``),
    /// which says it under any connection banner's place, never in the page's own subtitle (Aziz,
    /// 2026-12-05: one toast for "Reconnecting" and "Updating" alike).
    var updatingNotice: Binding<Bool>?
    /// The page's placeholder rows showed in this load: the list's own (below Mac lines) take
    /// over from them at once.
    @State private var placeholdersShown = false
    /// The offline workspace whose tap is being explained.
    @State private var unavailable: Workspace?
    @State private var renaming: Workspace?
    @State private var renameText = ""
    @State private var closing: Workspace?
    /// Close Other / Above / Below: what was chosen, on which workspace, and what it closes.
    @State private var bulkClosing: BulkClose?
    /// Set Icon…: the workspace whose icon picker is open.
    @State private var iconPicking: Workspace?
    /// New Workspace Group…: the Mac it goes on (one name field with the other group names).
    @State private var newGroupOnMac: String?
    /// Group by None / Group by Folder (this iPhone's view of the list).
    @AppStorage(WorkspaceListGrouping.defaultsKey) private var groupingRaw = WorkspaceListGrouping.none.rawValue
    var grouping: WorkspaceListGrouping { WorkspaceListGrouping(rawValue: groupingRaw) ?? .none }
    /// Move Workspace to New Group: the workspace; Rename Group… and Delete
    /// Group: the group. One name field for both.
    @State private var newGroupFor: Workspace?
    @State private var renamingGroup: GroupTarget?
    @State private var deletingGroup: GroupTarget?
    @State private var groupNameText = ""
    /// The rows' status gutter (32 pt at Large): the separators, section
    /// titles, group titles and Mac lines start after it, at the text column.
    @Environment(\.dynamicTypeSize) private var typeSize
    private var gutter: CGFloat { CmuxMobileListColumn.plain(typeSize).text }
    /// Scrolls the UIKit list and reads its visible area (unfolding scrolls
    /// when the first new row would open below it).
    @State private var listControl = WorkspacesListControl()
    /// Settings → Compact Workspace List.
    @AppStorage(CmuxMobilePreferences.Key.compactWorkspaceList) private var compactList = false
    /// Each row's frame in the list (read on demand, never drawn from).
    @State var rowFrames = RowFrames()
    /// The inbox, built once per change of what it reads.
    @State private var inboxMemo = WorkspaceInbox.Memo()
    /// The Macs' names and Filter rows, memoized (verify/perf-latency.md).
    @State private var macText = MacFilterMemo()
    /// The collection's sections and items, modeled once per change of what they show.
    @State private var listMemo = BuiltOncePerInput<ListModelInput, WorkspacesListModel>()
    /// The last whole-list model's rows, for the next whole build (`WorkspacesListRowReuse`).
    @State private var rowReuse = WorkspacesListRowReuse()
    /// The pages of workspaces the list shows (`WorkspacesListPages`): the first, then the ones
    /// around what is on screen as the list is scrolled (the list asks, `showListPages`).
    @State private var listPages = 0..<1
    /// Developer switch `workspaces.paging`: `off` shows every workspace at once.
    @AppStorage("devswitch.workspaces.paging") private var pagingSwitch = ""
    /// The Metal list (`WorkspacesMetalList`): read here so a flip applies live.
    @AppStorage("devswitch.workspaces.metal") private var metalSwitch = ""
    @State private var closingFrame: CGRect = .zero
    /// The reveal request this list already answered (one back from the workspace's page).
    @State private var revealedRequest: Int?
    /// The list is on screen (not under a pushed workspace page): a reveal waits for it.
    @State private var isShown = false
    /// This list's name to its minute clock (`SurfaceMinuteClock.setShowing`).
    @State private var clockHold = UUID().uuidString
    /// A Mac's "Starting cmux on …" waits the shared quiet bound (`WorkspacesList+MacStarting.swift`).
    @State var startingNotice = QuietStatusGate()

    public init(store: AppStore, creator: WorkspaceCreator, accountEmail: String? = nil,
                reconnect: ((String) -> Void)? = nil, linking: MacLinking? = nil,
                refresh: (() async -> Void)? = nil, retryLoad: (() async -> Void)? = nil,
                switchTeam: ((String) -> Void)? = nil, openAccount: (() -> Void)? = nil,
                terminal: (any TerminalTabContent)? = nil,
                filter: MacFilter = MacFilter(),
                selectedWorkspaceID: String? = nil,
                updating: Binding<Bool>? = nil,
                searchRequest: Int = 0,
                open: @escaping (Workspace) -> Void) {
        self.store = store
        self.updatingNotice = updating
        self.creator = creator
        self.accountEmail = accountEmail
        self.reconnect = reconnect
        self.linking = linking
        self.refresh = refresh
        self.retryLoad = retryLoad
        self.switchTeam = switchTeam
        self.openAccount = openAccount
        self.terminal = terminal
        _filter = State(initialValue: filter)
        self.selectedWorkspaceID = selectedWorkspaceID
        self.searchRequest = searchRequest
        self.open = open
    }

    /// The listed Macs: every cmux build as its own Mac (`MacRoster`).
    var macs: [MacDevice] { macText.roster(store.activeTeam, connection: store.macConnection).visible }
    /// A remembered Mac that is no longer listed reads as All Macs.
    var scope: MacScope { MacFilter.resolve(filter.scope(in: store.activeTeam), macs: macs) }
    private var scopedMac: MacDevice? { scope.macID.flatMap { id in macs.first { $0.id == id } } }
    /// An offline Mac this phone can start cmux on (its standby helper is connected), the picked Mac first.
    private var startableMac: MacDevice? {
        guard store.startMac != nil else { return nil }
        let offline = macs.filter { !$0.isOnline && store.macStarts.phase($0.id) != .unavailable }
        return offline.first { $0.id == store.activeTeam?.pickedMacID } ?? offline.first
    }
    private var target: MacDevice? {
        scope.newWorkspaceMac(available: creator.availableMacs, fallback: creator.targetMac)
    }

    func mac(_ id: String) -> MacDevice? { macs.first { $0.id == id } }

    /// Every Mac on the account (all teams): the scope of the same-name tags,
    /// as in Settings → Devices.
    private var accountMacs: [MacDevice] { MacRoster.accountMacs(store.teams) }

    /// Tags for the account's Macs that share a name, so every place that
    /// names a Mac says which one ("Aziz's MacBook Pro 3F2A").
    private var sameNames: MacNameDisambiguation { macText.names(accountMacs) }

    func displayName(_ mac: MacDevice) -> String { sameNames.displayName(mac) }

    /// Memoized: the body reads it for the rows, the subtitle, the refresh
    /// state and the animations, and it is built once per change.
    var inbox: WorkspaceInbox {
        // Rows a busy Mac changed in place since the last inbox: the memo updates those alone.
        let changed = inboxMemo.revision.flatMap { since in store.rowsChanged(since: since).map { (since, $0) } }
        // Rows that came or went, for the Metal list's whole model (`WorkspacesListSplicePatch`); the UIKit list's asks none.
        let metal = metalSwitch == "on" || WorkspacesMetalList.isOn
        if store.notesRowSplices != metal { store.notesRowSplices = metal }
        let splice = metal ? inboxMemo.revision.flatMap { store.rowSplice(since: $0) } : nil
        #if DEBUG
        let (whole, patches) = (inboxMemo.wholeBuilds, inboxMemo.patches)
        defer {
            ListApplyProbe.shared.count("ws.inbox.whole", inboxMemo.wholeBuilds - whole)
            ListApplyProbe.shared.count("ws.inbox.patch", inboxMemo.patches - patches)
        }
        #endif
        let input = WorkspaceInbox.Memo.Input(scope: scope, macs: macs, workspaces: store.workspaces,
                                              workspacesRevision: store.workspacesRevision, query: query,
                                              context: WorkspaceInbox.Context(pending: store.pendingWorkspaceIDs, seenAt: store.seenAt,
                                                                              phases: phases),
                                              changedRows: changed, splice: splice)
        #if DEBUG
        return ListApplyProbe.shared.phase("ws.inbox") { inboxMemo.inbox(input) }
        #else
        return inboxMemo.inbox(input)
        #endif
    }

    /// The Macs with rows on screen whose list is live, for the connect timeline.
    private func liveRowMacs(_ inbox: WorkspaceInbox) -> Set<String> {
        guard store.tracksMacData else { return [] }
        return inbox.rowMacIDs.filter { store.macDataPhase($0) == .live }
    }

    /// Live mode: each Mac's data phase (nil in mock mode: every list is live).
    private var phases: [String: MacDataMachine.Phase]? {
        guard store.tracksMacData else { return nil }
        return Dictionary(macs.map { ($0.id, store.macDataPhase($0.id)) }, uniquingKeysWith: { first, _ in first })
    }

    private func listState(_ macID: String) -> WorkspaceInbox.ListState {
        store.tracksMacData ? WorkspaceInbox.ListState(store.macDataPhase(macID)) : .live
    }

    /// Refreshing: the team is loading, or the linked Mac's list has not arrived.
    var isRefreshing: Bool {
        store.teamDataState == .loading || inbox.isUpdating || macs.contains { store.macListReading.contains($0.id) }
    }

    /// A refresh runs over the rows: not the first load or a failure (the page says those), not
    /// over the list's own placeholder rows, not while a Mac says it is starting (its words show).
    /// The shell's top toast says "Updating…" once this has lasted ``QuietStatusGate/threshold``.
    var updatesOverRows: Bool {
        guard isRefreshing, launchState.allowsUpdatingNotice, startingWait == nil else { return false }
        return !Self.listShowsPlaceholder(inbox)
    }

    /// Which read keeps the list refreshing, as the session timeline's word (the first that applies).
    var updatingRule: TimelineWord {
        if store.teamDataState == .loading { return "team_loading" }
        if showsPartialList { return "mac_list_partial" }
        if macs.contains(where: { store.macListReading.contains($0.id) }) { return "mac_list_reading" }
        return inbox.isUpdating ? "inbox_updating" : "none"
    }

    /// A Mac shows only part of its list while the rest is read: "Updating…" shows at once (the
    /// slow-refresh wait is for a whole list refreshed under the person, never for a part).
    var showsPartialList: Bool {
        macs.contains { store.macListPartial.contains($0.id) && store.macListReading.contains($0.id) }
    }

    /// Whether the top toast says "Updating…": a refresh over the rows past the quiet bound, or at
    /// once over a part of a list.
    static func showsUpdating(gateShown: Bool, updatesOverRows: Bool, partial: Bool) -> Bool {
        gateShown || (updatesOverRows && partial)
    }

    /// The page's one state for the team's data (CMUX-49): first load, the list, no Mac, or failed.
    private var launchState: WorkspacesLaunchState {
        WorkspacesLaunchState.resolve(team: store.teamDataState, hasMacs: !macs.isEmpty,
                                      hasWorkspaces: store.hasActiveWorkspaces, isOffline: store.isOffline)
    }

    public var body: some View {
        #if DEBUG
        let _ = ListApplyProbe.shared.count("ws.list.body")
        #endif
        groupDialogs(page)
            // The list's minute clock moves only while the list shows (`SurfaceMinuteClock`): not
            // in a tab that is not selected, nor under a pushed workspace page, where a tick
            // rebuilt these rows inside a frame of what was on screen.
            .onAppear { SurfaceMinuteClock.workspaces.setShowing(true, by: clockHold) }
            .onDisappear { SurfaceMinuteClock.workspaces.setShowing(false, by: clockHold) }
    }

    private var page: some View {
        // The page reads no workspace: the rows, the subtitle and the toolbar's recent folders
        // are their own views (`WorkspacesListRows`, `WorkspacesToolbarHost`), so a Mac update re-runs
        // those, not this body with its dialogs, sheets and toolbar host.
        content
            // Browse Folders…: the first-use alert and the folder browser (their own modifier, which
            // reads only `creator.folders`).
            .modifier(MacFolderPrompts(folders: creator.folders,
                                       startsAgents: { creator.options(on: $0).agentsInAnyFolder },
                                       choose: { path, macID in creator.taskDraft.chooseFolder(path, on: macID) }) { path, macID, agent in
                create(agent ? .agent("") : .terminal, directory: path, on: macID)
            })
            .navigationTitle(MobileNavigationText.workspaces)
            .background { WorkspacesToolbarHost(host: self) }
            // New Workspace and new task: the compose button and the inline composer beside it above
            // the tab bar (one line, the button's height), and the room the rows leave under them.
            .environment(\.cmuxMobileFloatingBottomRoom, WorkspaceComposeButton.room)
            .overlay { WorkspaceComposeHost(host: self) }
            // "Updating…" (the shell's top toast) only when a refresh is slow: it reads the inbox
            // (every workspace), so it is its own view, re-run by a Mac update instead of this page.
            .background { WorkspacesRefreshWatch(host: self, gate: updatingGate, shows: updatingNotice) }
            .background { MacStartingWatch(host: self, gate: startingNotice) }
            // The chosen Mac is the linked Mac: on a choice, on launch with a
            // remembered choice, and when the chosen Mac comes online.
            .onChange(of: scope.macToLink(in: macs), initial: true) { _, id in
                if let id { linking?.link(id) }
            }
            .alert(unavailableTitle, isPresented: isPresented($unavailable), presenting: unavailable) { _ in
                Button("OK", role: .cancel) {}
            } message: { ws in
                Text(unavailableMessage(ws))
            }
            .sheet(item: $iconPicking) { ws in
                WorkspaceIconPicker(workspace: ws) { icon in creator.setIcon(ws, icon) }
            }
            .modifier(WorkspaceRenameAlert(renaming: $renaming, text: $renameText) { ws, name in creator.rename(ws, to: name) })
    }

    /// Move Workspace to New Group, Rename Group… and Delete Group's questions.
    private func groupDialogs(_ view: some View) -> some View {
        view
            .modifier(WorkspaceNewGroupAlert(workspace: $newGroupFor, name: $groupNameText) { ws, name in
                withAnimation(theme.motion.smooth.animation.unlessReduceMotion) { creator.moveToNewGroup(ws, name: name) }
            })
            .alert("New Workspace Group", isPresented: isPresented($newGroupOnMac), presenting: newGroupOnMac) { (macID: String) in
                TextField(MacWorkspaceGroup.newGroupName, text: $groupNameText)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .accessibilityIdentifier("workspaces.newGroup.name")
                Button("Cancel", role: .cancel) {}
                Button("Create") { creator.newGroup(on: macID, name: groupNameText) }
                    .keyboardShortcut(.defaultAction)
            } message: { (macID: String) in
                Text("An empty group on \(mac(macID).map(displayName) ?? "the Mac"). Add workspaces with New Workspace in Group or Move Workspace to Group.")
            }
            .alert("Rename Group", isPresented: isPresented($renamingGroup), presenting: renamingGroup) { (target: GroupTarget) in
                TextField("Name", text: $groupNameText)
                    // Names and prompts are code-like: no autocorrect, no capitals (full verify D5).
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .submitLabel(.done)
                Button("Cancel", role: .cancel) {}
                Button("Rename") { creator.renameGroup(target.group, on: target.macID, to: groupNameText) }
                    .disabled(groupNameText.trimmingCharacters(in: .whitespaces).isEmpty)
                    .keyboardShortcut(.defaultAction)
            }
            .confirmationDialog(deleteGroupTitle, isPresented: isPresented($deletingGroup), titleVisibility: .visible,
                                presenting: deletingGroup) { (target: GroupTarget) in
                Button("Delete Group", role: .destructive) {
                    withAnimation(theme.motion.smooth.animation.unlessReduceMotion) { creator.deleteGroup(target.group, on: target.macID) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { (target: GroupTarget) in
                Text(deleteGroupMessage(target))
            }
    }

    /// "Delete “Backend”?"
    private var deleteGroupTitle: String {
        guard let target = deletingGroup else { return "" }
        return "Delete \u{201C}\(target.group.displayName)\u{201D}?"
    }

    /// The Mac keeps the workspaces (Delete Group is not Close All Workspaces in Group).
    private func deleteGroupMessage(_ target: GroupTarget) -> String {
        let name = mac(target.macID).map(displayName) ?? "the Mac"
        return "Its workspaces stay open on \(name)."
    }

    /// Filtered: the Mac and its presence. Else "2 need you", or with several Macs how many are
    /// online. A slow refresh says "Updating…" in the top toast, not here (``updatesOverRows``).
    /// It takes the inbox (nil before the list loads): only `WorkspacesListRows` reads the workspaces.
    func subtitle(_ inbox: WorkspaceInbox?) -> String {
        // cmux on the Mac the page waits on is still starting: said over the cached rows too.
        if let starting = startingMac { return startingSubtitle(starting) }
        // The link is up but the Mac's host refuses its list: why its rows stay dimmed, never a plain "Online".
        if let mac = scopedMac ?? (macs.count == 1 ? macs.first : nil), mac.isOnline,
           let refusal = store.workspacesRefusalNow(mac.id) {
            return refusal.subtitle(macName: displayName(mac))
        }
        if let mac = scopedMac { return Self.scopedSubtitle(mac, name: displayName(mac), now: SurfaceMinuteClock.workspaces.now) }
        // Rows are the last known only while none of their Macs is live (a live Mac's rows are current).
        if case .content(refreshFailed: true) = launchState, let inbox, !inbox.rowMacIDs.isEmpty, liveRowMacs(inbox).isEmpty {
            return store.isOffline ? "Offline · last known" : "Couldn't refresh · last known"
        }
        let waiting = inbox?.needsYouCount ?? 0
        if waiting > 0 { return waiting == 1 ? "1 needs you" : "\(waiting) need you" }
        if macs.count > 1 { return "\(macs.filter(\.isOnline).count) of \(macs.count) Macs online" }
        return ""
    }

    /// The header's subtitle filtered to one Mac: "Mac Studio · Online", "Mac Studio · Asleep · Last seen 5m ago".
    static func scopedSubtitle(_ mac: MacDevice, name: String, now: Date) -> String {
        "\(name) · " + RelativeStamp(now: now).presence(isOnline: mac.isOnline, lastSeenAt: mac.lastSeenAt, reason: mac.offlineReason)
    }

    private func isPresented<T>(_ item: Binding<T?>) -> Binding<Bool> {
        Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } })
    }

    private var unavailableTitle: String {
        Self.unavailableAlert(unavailable.flatMap { mac($0.macID) }, name: unavailable.flatMap { mac($0.macID) }.map(displayName),
                              workspace: unavailable, now: SurfaceMinuteClock.workspaces.now).title
    }

    private func unavailableMessage(_ ws: Workspace) -> String {
        Self.unavailableAlert(mac(ws.macID), name: mac(ws.macID).map(displayName), workspace: ws, now: SurfaceMinuteClock.workspaces.now).message
    }

    /// The alert a tap on an offline Mac's workspace shows. A Mac that said why: its own words
    /// (``MacOfflineCopy``), as its empty state and Home say it; else that it is offline.
    static func unavailableAlert(_ mac: MacDevice?, name: String?, workspace: Workspace?, now: Date) -> (title: String, message: String) {
        if let mac, let name, mac.offlineReason != nil {
            let copy = offlineCopy(mac, name: name, now: now)
            return (copy.title, copy.message)
        }
        let title = name.map { "\($0) is offline" } ?? "Mac is offline"
        let seen = mac.map { RelativeStamp(now: now).presence(isOnline: false, lastSeenAt: $0.lastSeenAt) } ?? "Offline"
        let message = workspace.map { "\(seen). \u{201C}\($0.title)\u{201D} opens when the Mac is awake with cmux running." } ?? seen
        return (title, message)
    }

    /// An offline Mac in this tab's words (``MacOfflineCopy``).
    func offlineCopy(_ mac: MacDevice, lastSeen: Bool = true) -> MacOfflineCopy {
        Self.offlineCopy(mac, name: displayName(mac), now: SurfaceMinuteClock.workspaces.now, lastSeen: lastSeen)
    }

    /// An offline Mac in Workspaces' words (``MacOfflineCopy``): why it went, when it said, and when
    /// it was last seen ("Last seen 5m ago": the reason is already the title, so it is not repeated).
    /// `lastSeen`: false where the Mac's fold line already says it.
    static func offlineCopy(_ mac: MacDevice, name: String, now: Date, lastSeen: Bool = true) -> MacOfflineCopy {
        let seen: String? = if !lastSeen || (mac.offlineReason != nil && mac.lastSeenAt == nil) {
            nil
        } else {
            RelativeStamp(now: now).presence(isOnline: false, lastSeenAt: mac.lastSeenAt)
        }
        return MacOfflineCopy(macName: name, shows: .workspaces, lastSeen: seen, reason: mac.offlineReason)
    }

    func select(_ value: MacScope) {
        guard let team = store.activeTeam, value != scope else { return }
        theme.haptics.selection()
        withAnimation(theme.motion.smooth.animation.unlessReduceMotion) { filter.select(value, in: team.id) }
        // Live: the phone links one Mac at a time; showing another links it
        // (the scope's onChange). A failed Mac is dialed again on a choice.
        if let id = value.macID, mac(id)?.isOnline == true, case .failed = listState(id) {
            reconnect?(id)
        }
    }

    /// Creates a workspace and pushes it at once; the row is optimistic
    /// until the Mac confirms (ShellModel handles a refusal).
    func create(_ start: NewWorkspaceStart, directory: String?, on macID: String?, placement: NewWorkspacePlacement? = nil) {
        guard let workspace = creator.create(start: start, directory: directory, macID: macID, placement: placement) else {
            theme.haptics.warning()
            return
        }
        theme.haptics.impactLight()
        open(workspace)
    }

    /// New Workspace's plain tap (the empty list's button too): `WorkspaceCreator.tapStart`.
    func createTapStart(on macID: String) {
        let tap = creator.tapStart(on: macID)
        create(tap.start, directory: tap.directory, on: macID)
    }

    /// Opens a workspace: a needs-you one on its waiting tab, else the tab left on screen
    /// there in this launch, else the active tab of its layout's top-left pane
    /// (`AppStore.openingTab`). Clears its "Done".
    func openWorkspace(_ ws: Workspace, status: WorkspaceStatus, tab: WorkspaceTab? = nil) {
        ProbeHoldRemove.opened(ws.id)
        LaunchMarks.shared.mark("workspace_row_tap")
        if status == .offline {
            theme.haptics.warning()
            unavailable = ws
            return
        }
        if let tab = tab ?? (status == .needsYou ? ws.agentTab(for: .needsYou) : nil) {
            store.requestOpen(tabID: tab.id, in: ws.id)
        }
        store.markSeen(ws.id)
        // Its tabs come from its Mac: opening a workspace links that Mac.
        if let id = MacScope.macToLink(opening: ws, in: macs) { linking?.link(id) }
        open(ws)
    }

    /// A row's press began (the finger is down and the list did not take it as a scroll):
    /// the tab `openWorkspace` will show starts its Mac attach now, so the page built after
    /// the lift shows the Mac's screen in its first frames. A press that becomes a scroll lets
    /// it go (`listScrollBegan`); one never lifted is let go after its grace.
    func rowPressBegan(_ ws: Workspace, status: WorkspaceStatus) {
        guard status != .offline, let terminal else { return }
        let tab = (status == .needsYou ? ws.agentTab(for: .needsYou) : nil) ?? store.openingTab(for: ws)
        guard let tab, tab.kind == .terminal else { return }
        terminal.attachAhead(for: tab, in: ws)
    }

    /// The list began to scroll under a finger: a press that started an attach ahead was a scroll.
    func listScrollBegan() {
        terminal?.letGoAttachAhead()
    }

    /// The list asks for other pages (`WorkspacesListController.askForPages`): the next one near
    /// its end, the one before near its start, and without the ones far from the screen.
    func showListPages(_ pages: Range<Int>) {
        guard !pages.isEmpty, pages.lowerBound >= 0 else { return }
        if listPages != pages {
            listPages = pages
            prepareRowContents(around: pages)
        }
    }

    /// Has the tabs, panes and screens of the workspaces in `pages` and one page past either end
    /// read back into memory, off the main thread, where they wait on disk (`WorkspacePayloads`):
    /// a row the scroll reaches opens from memory. A row's own drawing never reads them.
    private func prepareRowContents(around pages: Range<Int>) {
        let size = WorkspacesListPages.size
        let lower = max(0, pages.lowerBound - 1) * size, upper = (pages.upperBound + 1) * size
        var rows: [Workspace] = []
        var place = 0
        for run in listRuns(inbox) {
            let end = place + run.count
            if end > lower, place < upper { rows += run[max(lower - place, 0)..<min(upper - place, run.count)] }
            place = end
            if place >= upper { break }
        }
        WorkspacePayloads.shared.prepare(rows)
    }

    /// The list's model with `pages`, now, and the list shows them from here on (the list as
    /// long as all its rows: `WorkspacesIndicatorMode.length`). The pages under the screen come
    /// in the frame the screen reaches them, so the model is built here, in the list's call,
    /// and the body's next pass finds it built. Nil when the list shows every workspace at once.
    func listModel(forPages pages: Range<Int>) -> WorkspacesListModel? {
        guard !pages.isEmpty, pages.lowerBound >= 0, pagingSwitch != "off", !WorkspacesListPages.benchShowsAll else { return nil }
        if listPages != pages {
            listPages = pages
            prepareRowContents(around: pages)
        }
        return listModel(inbox, pages: pages)
    }

    /// The page that holds row `row` of the whole list, counted over the rows that draw: a
    /// collapsed group's workspaces count toward the pages and draw no row (`buildListModel`).
    /// Past the last row, the last page.
    func listPage(ofRow row: Int) -> Int {
        var rows = 0, place = 0
        func page(in count: Int, drawn: Bool) -> Int? {
            defer { place += count }
            guard drawn else { return nil }
            if row < rows + count { return (place + max(0, row - rows)) / WorkspacesListPages.size }
            rows += count
            return nil
        }
        if let found = page(in: inbox.needsYou.count, drawn: true) ?? page(in: inbox.pinned.count, drawn: true) { return found }
        for section in WorkspaceListGrouping.arrange(inbox.recentSections, by: grouping) {
            if let found = page(in: section.workspaces.count, drawn: section.group?.isCollapsed != true) { return found }
        }
        for fold in inbox.folds where fold.isForcedOpen || unfolded.contains(fold.mac.id) {
            if let found = page(in: fold.workspaces.count, drawn: true) { return found }
        }
        return max(0, place - 1) / WorkspacesListPages.size
    }

    /// The list's workspaces in the order it shows them (`buildListModel`), for
    /// `WorkspacesListPages.page(of:in:)`.
    private func listRuns(_ inbox: WorkspaceInbox) -> [[Workspace]] {
        var runs = [inbox.needsYou, inbox.pinned]
        runs += WorkspaceListGrouping.arrange(inbox.recentSections, by: grouping).map(\.workspaces)
        for fold in inbox.folds where fold.isForcedOpen || unfolded.contains(fold.mac.id) {
            runs.append(fold.workspaces)
        }
        return runs
    }

    /// The placeholder rows show while the team loads (`firstLoad`) and then while the Macs'
    /// lists load (`showsPlaceholderRows`). Both phases draw this one view in one place, so the
    /// hand-off between them keeps it: two copies were two views, and the second started
    /// hidden for its show delay, so the rows blinked out for a quarter second mid-load.
    /// The skeleton is its own view (`WorkspacesSkeletonHost`): whether it shows reads the
    /// inbox, and the page reads no workspace.
    private var content: some View {
        ZStack {
            launchContent
            // placeholder-ok: nothing cached for this team (no list ever loaded); cached rows draw instead.
            WorkspacesSkeletonHost(host: self)
        }
    }

    /// Whether the page's skeleton shows (`WorkspacesSkeletonHost`'s body); `inbox` is nil on
    /// the team's first load.
    func showsSkeleton(_ inbox: WorkspaceInbox?) -> Bool {
        switch launchState {
        case .firstLoad: true
        case .noMacs, .content: !macs.isEmpty && Self.listShowsPlaceholder(inbox)
        case .failed: false
        }
    }

    /// The list's own placeholder rows fill the page (Macs known, no rows yet).
    static func listShowsPlaceholder(_ inbox: WorkspaceInbox?) -> Bool {
        guard let inbox else { return false }
        return inbox.isLoading && inbox.folds.isEmpty
    }

    /// The skeleton and the load flag the list's own placeholder rows read: set when the page's
    /// placeholders show, kept while this load lasts, so the list's rows that replace them (a
    /// Mac line arrived) skip their show delay.
    func skeletonHost() -> some View {
        let inbox: WorkspaceInbox? = if case .firstLoad = launchState { nil } else { self.inbox }
        // placeholder-ok: nothing cached for this team (no list ever loaded); cached rows draw instead.
        let shows = showsSkeleton(inbox)
        return Group {
            if shows {
                skeleton(store.isOffline ? "Waiting for a connection…" : startingMac.map(startingCaption) ?? "Loading workspaces…")
            }
        }
        .onChange(of: shows || inbox?.isLoading == true, initial: true) { _, loading in
            placeholdersShown = loading && (placeholdersShown || shows)
        }
    }

    @ViewBuilder private var launchContent: some View {
        switch launchState {
        case .firstLoad:
            Color.clear
                .cmuxMobileNavigationSubtitle(subtitle(nil))
        case .failed(let offline):
            EmptyState(symbol: offline ? "wifi.slash" : "cloud", title: "Couldn't load workspaces",
                       message: offline ? "This \(CmuxMobileDevice.name) is offline. Workspaces load when it's back online."
                           : "cmux couldn't reach the service. It tries again on its own.",
                       // The offline pill is status only: Retry stays here (the one on screen).
                       retry: retryLoad == nil ? nil : retry)
                .accessibilityIdentifier("workspaces.retry")
                .cmuxMobileNavigationSubtitle(subtitle(nil))
        case .noMacs, .content:
            if macs.isEmpty {
                ConnectMacEmptyState(
                    email: accountEmail,
                    teamName: store.teams.count > 1 ? store.activeTeam?.name : nil,
                    elsewhere: store.teamWithMacsElsewhere(),
                    switchTeam: switchTeam,
                    noMacsForAccount: store.accountMacCount == 0,
                    openAccount: openAccount
                )
                .cmuxMobileNavigationSubtitle(subtitle(nil))
            } else {
                WorkspacesListRows(host: self)
            }
        }
    }

    /// The first load's placeholder rows, captioned with what they wait for.
    private func skeleton(_ caption: LocalizedStringKey) -> some View {
        ScrollView { SkeletonList(rows: 6, leadingSquare: nil, caption: caption).padding(.top, 8) }
            .scrollDisabled(true)
            .accessibilityIdentifier("workspaces.loading")
    }

    /// The inbox as the UIKit list shows it: one collection view with a
    /// diffable data source (`WorkspacesCollection`), fed plain values. The
    /// empty states, the placeholders and the close popover's anchor stay
    /// SwiftUI over it.
    /// The rows and the subtitle over them: `WorkspacesListRows`'s body, so the workspaces it
    /// reads re-run it alone.
    func rows() -> some View {
        let inbox = inbox
        return list(inbox)
            .cmuxMobileNavigationSubtitle(subtitle(inbox))
    }

    private func list(_ inbox: WorkspaceInbox) -> some View {
        Group {
            if metalSwitch == "on" || WorkspacesMetalList.isOn {
                // The renderer holds every row, so its model is every page's: one stable input for the model's memo,
                // which then patches each update's rows (`memoizedListModel`) instead of building 5000 rows twice.
                WorkspacesMetalCollection(model: listModel(inbox, pages: 0..<WorkspacesListPages.wholeListPages),
                                          actions: collectionActions, metal: metalActions,
                                          control: listControl, membershipKey: inboxMemo.workspaceIDsKey &* 31 &+ inboxMemo.needsYouKey)
            } else {
                WorkspacesCollection(model: listModel(inbox, pages: listPages), actions: collectionActions, control: listControl,
                                     membershipKey: inboxMemo.workspaceIDsKey &* 31 &+ inboxMemo.needsYouKey)
            }
        }
            // Under the bars, as the Feed's list: UIKit insets the content by them. Under the
            // keyboard too: the list's bottom inset follows it (`WorkspacesListController.setBottomRoom`),
            // so the keyboard never resizes the list (a resize in its spring drew the rows 164 pt up
            // as search opened on iOS 27).
            .ignoresSafeArea(edges: .vertical)
            .overlay(alignment: .topLeading) { closeAnchor }
            .overlay {
                // Loading with no Mac line yet: the page's one skeleton (`content`) covers the list.
                if !inbox.isLoading, inbox.isEmpty {
                    emptyState(inbox)
                }
            }
            .cmuxMobilePullDownSearch(text: $query, isPresented: $searchPresented)
            .searchFocused($searchFocused)
            .onChange(of: searchRequest) { _, _ in openSearch() }
            // A filter change is the person's: the list animates it.
            .animation(theme.motion.smooth.animation.unlessReduceMotion, value: inbox.scope)
            // verify/fast-connect.md: a Mac's rows turn live (one check for the list, not one per row).
            .onChange(of: liveRowMacs(inbox)) { old, new in
                if !new.subtracting(old).isEmpty { ConnectTimeline.shared.mark("workspace_row_live") }
            }
            // Reveal Workspace in List (a workspace's page menu): once the list shows again, its row
            // scrolls into view and flashes.
            .onChange(of: store.revealRequest) { _, request in
                guard let request, isShown else { return }
                reveal(request.workspaceID)
            }
            .onAppear {
                isShown = true
                openSearch()
                if let request = store.revealRequest, request.id != revealedRequest { reveal(request.workspaceID) }
            }
            .onDisappear { isShown = false }
    }

    /// Everything the collection's model reads besides the inbox (named by its memo's build):
    /// a body pass with the same input models no row. The minute clock is not here: a Mac
    /// line reads it in its own view (`OnMinute`), so a tick redraws that line alone.
    private struct ListModelInput: Equatable {
        var inboxBuild: Int
        var names: [String: String]
        var rights: [String: WorkspaceCreator.MacRights]
        var pending: Set<String>
        var tracks: Bool
        var compact: Bool
        var grouping: WorkspaceListGrouping
        var unfolded: Set<String>
        var searching: Bool
        var scopeMacID: String?
        var typeSize: DynamicTypeSize
        var canReconnect: Bool
        var sameNames: MacNameDisambiguation
        /// The Mac groups (`emptyGroups(on:)` reads them): the phone's own changes, and each
        /// listed Mac's groups as it lists them (a group made or deleted on the Mac), in Mac order only.
        var groupsRevision: Int
        var macGroups: [String: [MacWorkspaceGroup]]
        /// This phone's folds (`AppStore.groupFoldsRevision`): an empty group's header has no row
        /// to carry its fold, so a tap on it changes only this.
        var groupFolds: Int
        var selected: String?
        /// The pages of workspaces the list shows (`WorkspacesListPages`; nil: all of them).
        var pages: Range<Int>?
    }

    /// Sections and items for the collection, built once per change of their input. `pages`: the
    /// pages of workspaces to show (the body's are `listPages`).
    private func listModel(_ inbox: WorkspaceInbox, pages: Range<Int>) -> WorkspacesListModel {
        #if DEBUG
        let copied = WorkspacesListItemsCopies.entries
        let model = ListApplyProbe.shared.phase("ws.model") { memoizedListModel(inbox, pages: pages) }
        // The items a patch copied out of tables the last model still holds (`WorkspacesListItems`).
        ListApplyProbe.shared.count("ws.model.itemsCopied", WorkspacesListItemsCopies.entries - copied)
        WorkspacesListModelProbe.note(model, by: listMemo)
        return model
        #else
        return memoizedListModel(inbox, pages: pages)
        #endif
    }

    /// The list model: the last one patched in place, or built whole (`listModel`).
    private func memoizedListModel(_ inbox: WorkspaceInbox, pages: Range<Int>) -> WorkspacesListModel {
        var rights: [String: WorkspaceCreator.MacRights] = [:]
        for mac in macs { rights[mac.id] = creator.rights(onMac: mac.id) }
        // The Macs whose empty groups the model lists (one per Mac group run, not per row).
        var macGroups: [String: [MacWorkspaceGroup]] = [:]
        if inbox.isMacOrder {
            for section in inbox.recentSections where macGroups[section.macID] == nil {
                macGroups[section.macID] = creator.listedGroups(on: section.macID)
            }
        }
        let input = ListModelInput(inboxBuild: inboxMemo.builds, names: macNames(), rights: rights,
                                   pending: store.pendingWorkspaceIDs, tracks: store.tracksMacData, compact: compactList,
                                   grouping: grouping, unfolded: unfolded, searching: !query.isEmpty, scopeMacID: scope.macID,
                                   typeSize: typeSize, canReconnect: reconnect != nil, sameNames: sameNames,
                                   groupsRevision: creator.groupsRevision, macGroups: macGroups,
                                   groupFolds: store.groupFoldsRevision, selected: selectedWorkspaceID,
                                   pages: pagingSwitch == "off" || WorkspacesListPages.benchShowsAll ? nil : pages)
        let patch = inboxMemo.lastPatch
        let version = inboxMemo.builds
        return listMemo.value(input, patch: { last, model in
            // The inbox changed rows in place, or moved rows within their lists (an active workspace
            // jumping to the top), and nothing else the model reads changed: those rows' items and
            // places alone. Group by Folder buckets rows by their folders, so it builds whole. In the
            // Mac's order a row's run and group header come from its place: a row that kept it (a busy
            // agent's title, its new activity time) is patched; one that moved builds whole.
            guard let patch, input.grouping == .none, !(inbox.isMacOrder && patch.moved),
                  last.inboxBuild == input.inboxBuild - 1 else { return false }
            var same = last
            same.inboxBuild = input.inboxBuild
            if patch.spliced { return spliced(patch, into: &model, inbox, input, same: same, version: version, pages: pages) }
            // A fold moves this phone's fold revision too (`AppStore.setGroupCollapsed`).
            if patch.folded { same.groupFolds = input.groupFolds }
            guard same == input else { return false }
            // A group folded or opened: the Metal list's whole model hides or shows that run's rows alone. The UIKit
            // list's model of a few pages builds whole, as it did.
            var folds = WorkspacesListFoldPatch.Change()
            if patch.folded {
                guard metalSwitch == "on" || WorkspacesMetalList.isOn, inbox.isMacOrder, !patch.moved,
                      pages.lowerBound == 0, pages.upperBound >= WorkspacesListPages.wholeListPages else { return false }
                let canArchive = creator.archiveTest()
                guard let change = WorkspacesListFoldPatch.apply(to: &model, sections: inbox.recentSections, changed: patch.rows,
                                                                   workspace: { inbox.workspace($0) }, row: { ws in
                    rowModel(ws, inbox, input.names, rights: input.rights[ws.macID] ?? .none, pending: input.pending,
                             tracks: input.tracks, canArchive: canArchive)
                }) else { return false }
                folds = change
            }
            var moved: Set<String> = []
            if patch.moved {
                for (section, list) in [("needs", inbox.needsYou), ("pinned", inbox.pinned), ("recent", inbox.recent)] {
                    guard list.contains(where: { patch.rows.contains($0.id) }) else { continue }
                    guard let s = model.sections.firstIndex(where: { $0.id == section }) else { return false }
                    guard Self.move(rows: patch.rows, in: &model.sections[s], to: list, moved: &moved) else { return false }
                }
            }
            var items: Set<String> = []
            let canArchive = creator.archiveTest()
            for id in patch.rows.union(patch.runEnds) {
                let key = WorkspacesListModel.rowID(id)
                guard !folds.items.contains(key), case .row? = model.items[key], let ws = inbox.workspace(id) else { continue }
                model.items[key] = .row(rowModel(ws, inbox, input.names, rights: input.rights[ws.macID] ?? .none,
                                                 pending: input.pending, tracks: input.tracks, canArchive: canArchive))
                items.insert(key)
            }
            model.patchedFrom = model.version
            model.version = version
            model.derivedFrom = model.serial
            model.serial = WorkspacesListModel.nextSerial()
            items.formUnion(folds.items)
            model.patchedItems = items
            // A fold's rows came or went: the sections differ (`WorkspacesListRowReuse.structural`).
            model.patchedMoves = patch.folded ? [WorkspacesListRowReuse.structural] : moved
            rowReuse.patched(items, from: model.patchedFrom, to: version)
            #if DEBUG
            ListApplyProbe.shared.count(patch.folded ? "ws.model.fold" : "ws.model.patch")
            if patch.folded {
                let made = folds.rowsMade + items.count - folds.items.count
                ListApplyProbe.shared.count("ws.model.rowsMade", made)
                ListApplyProbe.shared.count("ws.model.rowsRead", made)
            }
            #endif
            return true
        }) {
            #if DEBUG
            ListApplyProbe.shared.count("ws.model.whole")
            #endif
            // The whole list (the Metal list's model): the rows nothing changed are the last build's.
            let whole = input.pages.map { $0.lowerBound == 0 && $0.upperBound >= WorkspacesListPages.wholeListPages } ?? true
            let reuse = whole ? rowReuse : nil
            if !whole { rowReuse.reset() }
            reuse?.begin(WorkspacesListRowReuse.Basis(names: input.names, rights: input.rights, pending: input.pending,
                                                      tracks: input.tracks, compact: input.compact,
                                                      showsMacNames: inbox.showsMacNames, stale: inbox.stale),
                         inbox: inbox)
            #if DEBUG
            let read = reuse.map { $0.reused + $0.made } ?? 0
            #endif
            var model = buildListModel(inbox, input, reuse: reuse)
            // The Metal list draws again only the items a build that reused rows changed (its sections may differ:
            // rows came or went). The UIKit list's patched path keeps its sections, so it compares the whole model.
            if metalSwitch == "on" || WorkspacesMetalList.isOn, let changed = reuse?.changedItems() {
                model.patchedFrom = changed.from
                model.patchedItems = changed.items
                model.patchedMoves = [WorkspacesListRowReuse.structural]
            }
            #if DEBUG
            if let reuse {
                ListApplyProbe.shared.count(reuse.isReusing ? "ws.model.reusing" : "ws.model.fresh")
                ListApplyProbe.shared.count("ws.model.rowsMade", reuse.madeKeys.count)
                ListApplyProbe.shared.count("ws.model.rowsRead", reuse.reused + reuse.made - read)
            }
            #endif
            reuse?.end(version: version)
            model.version = version
            model.serial = WorkspacesListModel.nextSerial()
            return model
        }
    }

    /// The Metal list's whole model with the rows the store spliced in and out (`WorkspacesListSplicePatch`), when
    /// nothing else the model reads changed; false: build it whole (the UIKit list's always does).
    private func spliced(_ patch: WorkspaceInbox.Memo.Patch, into model: inout WorkspacesListModel, _ inbox: WorkspaceInbox,
                         _ input: ListModelInput, same: ListModelInput, version: Int, pages: Range<Int>) -> Bool {
        guard same == input, metalSwitch == "on" || WorkspacesMetalList.isOn, !input.searching, pages.lowerBound == 0,
              pages.upperBound >= WorkspacesListPages.wholeListPages else { return false }
        let canArchive = creator.archiveTest()
        guard let change = WorkspacesListSplicePatch.apply(
            to: &model, inbox: inbox, placed: patch.rows, removed: patch.removed, runEnds: patch.runEnds,
            row: { ws in
                rowModel(ws, inbox, input.names, rights: input.rights[ws.macID] ?? .none, pending: input.pending,
                         tracks: input.tracks, canArchive: canArchive)
            },
            header: { section, group in
                let canEdit = section.workspaces.first.map { !input.pending.contains($0.id) && input.rights[$0.macID]?.group == true }
                    ?? (input.rights[section.macID]?.group == true)
                return WorkspaceGroupHeaderModel(group: group, macID: section.macID, count: section.workspaces.count, canEdit: canEdit)
            }) else { return false }
        model.patchedFrom = model.version
        model.version = version
        model.derivedFrom = model.serial
        model.serial = WorkspacesListModel.nextSerial()
        model.patchedItems = change.items
        model.patchedMoves = [WorkspacesListRowReuse.structural]
        rowReuse.patched(change.items, from: model.patchedFrom, to: version)
        #if DEBUG
        ListApplyProbe.shared.count("ws.model.splice")
        ListApplyProbe.shared.count("ws.model.rowsMade", change.rowsMade)
        ListApplyProbe.shared.count("ws.model.rowsRead", change.rowsMade)
        #endif
        return true
    }

    /// Puts `rows` of `section` (the list's rows after any title) where they are in `list`, the
    /// inbox's new order: each moved row taken out and put back at its place (O(rows moved) edits,
    /// with a scan of the ids to find each). False when the section is not the list's rows.
    static func move(rows: Set<String>, in section: inout ListSectionIDs, to list: [Workspace], moved: inout Set<String>) -> Bool {
        let offset = section.items.first?.hasPrefix("title.") == true ? 1 : 0
        guard section.items.count == list.count + offset else { return false }
        var targets: [(index: Int, key: String, was: Int)] = []
        for (index, ws) in list.enumerated() where rows.contains(ws.id) {
            let key = WorkspacesListModel.rowID(ws.id)
            guard let was = section.items.firstIndex(of: key) else { return false }
            targets.append((index + offset, key, was))
        }
        for target in targets.sorted(by: { $0.was > $1.was }) { section.items.remove(at: target.was) }
        for target in targets.sorted(by: { $0.index < $1.index }) {
            section.items.insert(target.key, at: target.index)
            if target.index != target.was { moved.insert(target.key) }
        }
        // The result must be the list's order (a row of another section never moves in here).
        for target in targets where section.items[target.index] != target.key { return false }
        return true
    }

    /// Sections and items for the collection, in the SwiftUI list's order:
    /// the asleep note (over kept rows only: with none, the page's empty state says it),
    /// Needs You, Pinned, Recent (with its group headers), each Mac's fold, then the placeholders.
    private func buildListModel(_ inbox: WorkspaceInbox, _ input: ListModelInput,
                                reuse: WorkspacesListRowReuse? = nil) -> WorkspacesListModel {
        let names = input.names
        let rights = input.rights
        let pending = input.pending
        let tracks = input.tracks
        // The arrangement backend found once for every row (`archiveTest`), not twice a row.
        let canArchive = creator.archiveTest()
        var model = WorkspacesListModel()
        // The whole list's rows (the last build's, or the inbox's on a first build): room for them, in tables of a few
        // items each (`WorkspacesListItems`), so a fold's or a splice's writes copy a few rows' tables, not 5000 rows'.
        if let reuse {
            model.items.reserveCapacity(max(reuse.count, inbox.needsYou.count + inbox.pinned.count + inbox.recent.count) + 64)
        }
        func put(_ section: String, _ entries: [(String, WorkspacesListItem)]) {
            model.sections.append(ListSectionIDs(id: section, items: entries.map(\.0)))
            // An id's first item stands (one look-up per item; an id twice puts the first back).
            for (id, item) in entries {
                if let reuse, !item.isRow { reuse.noteOther(id) }
                if let first = model.items.updateValue(item, forKey: id) { model.items[id] = first }
            }
        }
        func add(_ section: String, _ entries: [(String, WorkspacesListItem)]) {
            guard !entries.isEmpty else { return }
            #if DEBUG
            ListApplyProbe.shared.phase("ws.model.add") { put(section, entries) }
            #else
            put(section, entries)
            #endif
        }
        // The window of pages shown: workspaces before it are passed over, and the first one after
        // it ends the list there.
        let size = WorkspacesListPages.size
        var pages = WorkspacesListPages(window: input.pages.map { ($0.lowerBound * size)..<($0.upperBound * size) })
        func listRows(_ list: [Workspace]) -> [(String, WorkspacesListItem)] {
            let first = pages.position
            let shown = pages.take(list)
            var entries: [(String, WorkspacesListItem)] = []
            entries.reserveCapacity(shown.count)
            for index in shown.indices {
                let ws = list[index]
                let entry: (String, WorkspacesListItem)
                if let reuse {
                    entry = reuse.row(ws, inbox: inbox, selected: selectedWorkspaceID, canArchive: canArchive) {
                        rowModel(ws, inbox, names, rights: rights[ws.macID] ?? .none, pending: pending, tracks: tracks,
                                 canArchive: canArchive)
                    }
                } else {
                    entry = (WorkspacesListModel.rowID(ws.id),
                             .row(rowModel(ws, inbox, names, rights: rights[ws.macID] ?? .none, pending: pending, tracks: tracks,
                                           canArchive: canArchive)))
                }
                pages.mark(entry.0, at: first + index)
                entries.append(entry)
            }
            return entries
        }
        func rows(_ list: [Workspace]) -> [(String, WorkspacesListItem)] {
            #if DEBUG
            return ListApplyProbe.shared.phase("ws.model.rows") { listRows(list) }
            #else
            return listRows(list)
            #endif
        }
        // Every row the list would draw with no window, for where the window is in it (`rowsAfter`).
        var rowsInAll = inbox.needsYou.count + inbox.pinned.count
        // A run's title or header draws on the page its first row is on (`WorkspacesListPages.header`).
        if inbox.asleepNote == .overRows, pages.skip == 0 { add("asleep", [("asleep", .asleep(allOfflineNote(inbox, overRows: true)))]) }
        if !inbox.needsYou.isEmpty {
            let titled = pages.header(inbox.needsYou.count)
            add("needs", (titled ? [("title.needs", .title("Needs You"))] : []) + rows(inbox.needsYou))
        }
        if !inbox.pinned.isEmpty {
            let titled = pages.header(inbox.pinned.count)
            add("pinned", (titled ? [("title.pinned", .title("Pinned"))] : []) + rows(inbox.pinned))
        }
        if !inbox.recent.isEmpty {
            var entries: [(String, WorkspacesListItem)] = []
            if pages.header(inbox.recent.count), !inbox.needsYou.isEmpty || !inbox.pinned.isEmpty || !inbox.folds.isEmpty {
                // The Mac's sidebar order when the phone knows it, else newest first.
                entries.append(("title.recent", .title(inbox.isMacOrder ? MobileNavigationText.workspaces : "Recent")))
            }
            var sections = WorkspaceListGrouping.arrange(inbox.recentSections, by: input.grouping)
            if inbox.isMacOrder {
                // The Mac's groups with no row here (none yet, every one needing you, or, while
                // searching, none at all): a header each, where the Mac draws it (Group by Folder
                // keeps them last, as its folders are the phone's own order).
                var waiting: [String: [MacWorkspaceGroup]] = [:]
                for macID in Set(inbox.recentSections.map(\.macID)).sorted() where !macID.isEmpty {
                    let shown = input.searching
                        ? Set(store.workspaces.filter { $0.macID == macID }.compactMap(\.group?.id))
                        : Set(inbox.recentSections.filter { $0.macID == macID }.compactMap(\.group?.id))
                    waiting[macID] = creator.groups(on: macID, without: shown)
                }
                if input.grouping == .none {
                    sections = WorkspaceListGrouping.place(waiting, in: sections)
                } else {
                    for macID in waiting.keys.sorted() {
                        for group in waiting[macID] ?? [] {
                            sections.append(.init(id: "empty.\(group.id)", macID: macID, group: group, folder: nil, workspaces: []))
                        }
                    }
                }
            }
            for section in sections where section.group?.isCollapsed != true { rowsInAll += section.workspaces.count }
            for section in sections {
                guard !pages.cut else { break }
                if let bucket = section.folder {
                    if pages.header(section.workspaces.count) {
                        entries.append(("folder.\(section.macID).\(bucket)", .folder(WorkspaceFolderHeaderModel(folder: bucket, count: section.workspaces.count))))
                    }
                    entries += rows(section.workspaces)
                } else if let group = section.group {
                    // A collapsed group's workspaces count toward the page, though none draws.
                    let titled = group.isCollapsed ? pages.collapsed(section.workspaces.count) : pages.header(section.workspaces.count)
                    if titled {
                        // A header with no rows (`empty.<id>`) can be edited where the Mac's groups can.
                        let canEdit = section.workspaces.first.map { !pending.contains($0.id) && rights[$0.macID]?.group == true }
                            ?? (rights[section.macID]?.group == true)
                        entries.append(("group.\(section.id)", .group(WorkspaceGroupHeaderModel(group: group, macID: section.macID,
                                                                                                  count: section.workspaces.count, canEdit: canEdit))))
                    }
                    if !group.isCollapsed { entries += rows(section.workspaces) }
                } else {
                    entries += rows(section.workspaces)
                }
            }
            add("recent", entries)
        }
        for fold in inbox.folds where fold.isForcedOpen || input.unfolded.contains(fold.mac.id) { rowsInAll += fold.workspaces.count }
        for fold in inbox.folds {
            guard !pages.cut else { break }
            let isOpen = fold.isForcedOpen || input.unfolded.contains(fold.mac.id)
            // A closed fold's line costs nothing; an open one starts where there is room for a row.
            let lined = pages.header(isOpen ? fold.workspaces.count : 0)
            var entries: [(String, WorkspacesListItem)] = []
            // Filtered to this Mac: its rows alone; the navigation subtitle already says when it was last seen.
            if lined, input.scopeMacID != fold.mac.id {
                entries.append(("fold.\(fold.mac.id)", .fold(WorkspaceFoldLineModel(
                    fold: fold, isOpen: isOpen, showsLine: true, typeSize: input.typeSize, canReconnect: input.canReconnect,
                    sameNames: input.sameNames))))
            }
            if isOpen { entries += rows(fold.workspaces) }
            add("fold.\(fold.mac.id)", entries)
        }
        // Loading with Mac lines shown: the placeholder rows go below them, never over
        // them (full verify D7, D11: an overlay drew over the lines and took their Connect taps).
        if inbox.isLoading, !inbox.folds.isEmpty, !pages.cut { add("loading", [("loading", .loading)]) }
        model.pageWindow = input.pages
        model.hasMore = pages.cut
        model.pageBreaks = pages.breaks
        if input.pages != nil {
            model.rowsBefore = pages.rowsBefore
            model.rowsHeld = pages.rowsTaken
            model.rowsAfter = max(0, rowsInAll - pages.rowsBefore - pages.rowsTaken)
        }
        return model
    }

    /// The collection's per-item content and swipe actions, read when a cell
    /// is configured or swiped.
    private var collectionActions: WorkspacesCollectionActions {
        let host = self
        ProbeHoldRemove.store = store
        #if os(iOS)
        ProbeTouchLog.install()
        #endif
        return WorkspacesCollectionActions(
            row: { model in WorkspaceListRow(model: model, host: host).equatable() },
            content: { _, item in host.content(item) },
            menu: { _, item in
                let built = ProcessInfo.processInfo.environment["CMUX_PROBE_MENU_NIL"] == "1" ? nil : host.menu(item)
                probeMenuLog.notice("MENU-BUILT nil=\(built == nil, privacy: .public) now=\(ProcessInfo.processInfo.systemUptime, privacy: .public)")
                return built
            },
            swipe: { _, item in host.swipeActions(item) },
            refresh: refresh,
            scrollBegan: { host.listScrollBegan() },
            page: { pages in host.showListPages(pages) },
            pageOfRow: { row in host.listPage(ofRow: row) },
            modelForPages: { pages in host.listModel(forPages: pages) },
            motion: store.listMotion,
            canDrag: { section, item in host.canDragRow(section, item) },
            drop: { item, gap, answered in host.dropRow(item, gap, answered: answered) },
            refusesDrop: { item, gap in host.refusesDrop(item, gap) }
        )
    }

    /// Drag to reorder (cmux-next-ios/docs/workspace-drag-reorder.md): a row of Pinned or of the list
    /// lifts while the list shows the Mac's order as it is (no search, Group by None) and its Mac
    /// takes moves. Needs You is sorted by status, and a Mac's folded rows are not linked.
    private func canDragRow(_ section: String, _ item: WorkspacesListItem) -> Bool {
        guard case let .row(model) = item, section == "pinned" || section == "recent", query.isEmpty, grouping == .none,
              inbox.isMacOrder, store.pendingWorkspaceIDs.contains(model.workspace.id) == false else { return false }
        // Pinned moves its band rows only: a member pinned inside its group moves with its group.
        if section == "pinned", !model.workspace.isPinned { return false }
        let workspace = store.workspaces.first { $0.id == model.workspace.id } ?? model.workspace
        return creator.canDrag(workspace)
    }

    private func refusesDrop(_ item: WorkspacesListItem, _ gap: WorkspaceDropGap) -> Bool {
        guard case let .row(model) = item else { return true }
        let workspace = store.workspaces.first { $0.id == model.workspace.id } ?? model.workspace
        return creator.refusesDrop(workspace, at: gap)
    }

    private func dropRow(_ item: WorkspacesListItem, _ gap: WorkspaceDropGap, answered: @escaping @MainActor (Bool) -> Void) {
        guard case let .row(model) = item, let workspace = store.workspaces.first(where: { $0.id == model.workspace.id }) else {
            answered(false)
            return
        }
        creator.drop(workspace, at: gap, answered: answered)
    }

    private func content(_ item: WorkspacesListItem) -> AnyView {
        switch item {
        case let .row(model):
            AnyView(WorkspaceListRow(model: model, host: self).equatable())
        case let .title(title):
            AnyView(SectionTitle(title: title))
        case let .asleep(note):
            AnyView(asleepNote(note))
        case let .group(header):
            AnyView(groupHeader(header))
        case let .folder(header):
            AnyView(FolderHeaderLabel(folder: header.folder, count: header.count))
        case let .fold(line):
            // The line's "Last seen 4m ago" reads the minute clock in its own view: a tick redraws this line only.
            AnyView(OnMinute { now in foldLine(line.fold, now: now) })
        case .loading:
            // Its show delay keeps a quick load from flashing rows. Taking over from the page's
            // rows, already on screen, it waited with nothing shown: the rows blinked out.
            AnyView(SkeletonList(rows: 4, leadingSquare: nil,
                                 delay: placeholdersShown ? .zero : theme.motion.skeletonDelay,
                                 caption: startingMac.map(startingCaption))
                .allowsHitTesting(false)
                .accessibilityIdentifier("workspaces.loading"))
        }
    }

    /// A row's or a group header's long-press menu, built when it opens.
    private func menu(_ item: WorkspacesListItem) -> UIMenu? {
        switch item {
        case let .row(model): rowMenu(model.workspace.id)
        case let .group(header): groupMenu(header)
        default: nil
        }
    }

    /// Close, Mark as Read / Unread and Rename, trailing only: a rightward swipe from the leading
    /// edge belongs to the team sidebar, so the read mark Mail and Messages put on the leading
    /// edge sits beside Close here.
    private func swipeActions(_ item: WorkspacesListItem) -> UISwipeActionsConfiguration? {
        guard case let .row(model) = item, model.canManage else { return nil }
        let ws = model.workspace
        var actions: [UIContextualAction] = []
        let close = UIContextualAction(style: .destructive, title: "Close") { _, _, done in
            confirmClose(ws)
            done(true)
        }
        close.image = UIImage(systemName: "xmark")
        let rename = UIContextualAction(style: .normal, title: "Rename") { _, _, done in
            startRename(ws)
            done(true)
        }
        rename.image = UIImage(systemName: "pencil")
        rename.backgroundColor = .systemGray
        actions.append(close)
        if model.canArrange {
            // What the row shows as the finger swipes (`AppStore.showsUnread`), not the row's model
            // from its last configure.
            let unread = store.showsUnread(store.workspace(id: ws.id) ?? ws)
            let mark = UIContextualAction(style: .normal, title: WorkspaceActionCopy.unreadSwipeTitle(unread: unread)) { _, _, done in
                theme.haptics.selection()
                creator.setUnread(ws, !unread)
                done(true)
            }
            mark.image = CmuxSymbol.image(WorkspaceActionCopy.unreadSymbol(unread: unread))
            mark.backgroundColor = .systemBlue
            actions.append(mark)
        }
        actions.append(rename)
        let configuration = UISwipeActionsConfiguration(actions: actions)
        configuration.performsFirstActionWithFullSwipe = false
        return configuration
    }

    /// Each listed Mac's name as the list writes it (with its same-name tag),
    /// worked out once per pass for every row.
    private func macNames() -> [String: String] {
        let sameNames = sameNames
        return Dictionary(macs.map { ($0.id, sameNames.displayName($0)) }, uniquingKeysWith: { first, _ in first })
    }

    /// A row's values. `rights` is its Mac's (`WorkspaceCreator.rights(onMac:)`),
    /// worked out once per pass: the same answers as `canManage`, `canArrange`
    /// and `canDuplicate` for this workspace.
    private func rowModel(_ ws: Workspace, _ inbox: WorkspaceInbox, _ names: [String: String], rights: WorkspaceCreator.MacRights,
                          pending: Set<String>, tracks: Bool, canArchive: (Workspace) -> Bool) -> WorkspaceRowModel {
        WorkspaceRowModel.make(ws, inbox: inbox, names: names, rights: rights, pending: pending, tracks: tracks,
                               compact: compactList, selected: selectedWorkspaceID, canArchive: canArchive)
    }

    /// A Mac workspace group's header, as its sidebar shows it: a tap folds or
    /// unfolds it on this phone only (the Mac's sidebar keeps its own fold, so the
    /// tap needs no Mac and cannot fail); hold it for the Mac's group actions. An
    /// empty group folds and opens too (Aziz, 2026-12-04: "i should be able to open /
    /// close empty groups as well"): its fold is kept for when a workspace joins it.
    private func groupHeader(_ header: WorkspaceGroupHeaderModel) -> some View {
        let (group, canEdit) = (header.group, header.canEdit)
        return Button {
            theme.haptics.selection()
            withAnimation(theme.motion.smooth.animation.unlessReduceMotion) { creator.setGroupCollapsed(group, on: header.macID, !group.isCollapsed) }
        } label: {
            GroupHeaderLabel(group: group, count: header.count)
                // One identity per group: a cell reused for another group's header shows its fold at once.
                .id(group.id)
                // The row's spacing is part of the target (it was the text's
                // line only, about 17 pt): same layout, a 32 pt tap target.
                .padding(.top, 10)
                .padding(.bottom, 4)
                .contentShape(Rectangle())
        }
        .buttonStyle(.cmuxPressFill)
        // From the screen edge, as the rows: the chevron in their gutter, the
        // name at their titles' x.
        .accessibilityAddTraits(.isHeader)
        .accessibilityActions { groupAccessibilityActions(group, macID: header.macID, canEdit: canEdit) }
        .accessibilityIdentifier("workspace.group.\(group.id)")
    }

    @ViewBuilder private func groupAccessibilityActions(_ group: MacWorkspaceGroup, macID: String, canEdit: Bool) -> some View {
        if canEdit {
            Button("Rename Group…") { startRenameGroup(group, macID: macID) }
            Button("Delete Group", role: .destructive) { deletingGroup = GroupTarget(group: group, macID: macID) }
        }
    }

    func startRenameGroup(_ group: MacWorkspaceGroup, macID: String) {
        groupNameText = group.name
        renamingGroup = GroupTarget(group: group, macID: macID)
    }

    /// The bar's Search tab asked for the search (a ``searchRequest`` not yet acted on): the field
    /// comes out of its tuck under the bar, takes focus, and the keyboard comes up. The query
    /// stays as the person left it.
    private func openSearch() {
        guard searchRequest != handledSearchRequest else { return }
        handledSearchRequest = searchRequest
        searchPresented = true
        Task { @MainActor in
            // The field takes focus once the search controller is active, a turn later.
            await Task.yield()
            searchFocused = true
        }
    }

    /// Brings a workspace's row into the middle of the list and flashes it (the Mac's Reveal
    /// Workspace in Sidebar). A row in a closed fold or behind the filter shows first.
    func reveal(_ workspaceID: String) {
        revealedRequest = store.revealRequest?.id
        guard let ws = store.workspace(id: workspaceID) else { return }
        if let macID = scope.macID, macID != ws.macID { select(.all) }
        // Out of the search and out of a collapsed group, as the Mac opens the row's folds.
        if !query.isEmpty { query = "" }
        if let group = ws.group, group.isCollapsed { creator.setGroupCollapsed(group, on: ws.macID, false) }
        // An offline Mac's rows sit in its fold: open it (`unfolded` is read only for folds).
        unfolded.insert(ws.macID)
        Task { @MainActor in
            // The list applies a filter or fold change on the next turn; the row exists then.
            await Task.yield()
            // A row outside the pages shown: its page and the ones beside it show with the row
            // in the middle, in one pass of the list (`WorkspacesListController.reveal(_:showing:)`).
            if let page = WorkspacesListPages.page(of: ws.id, in: listRuns(inbox)), !listPages.contains(page) {
                listControl.reveal(WorkspacesListModel.rowID(ws.id), showing: max(0, page - 1)..<(page + 2))
            } else {
                listControl.reveal(WorkspacesListModel.rowID(ws.id))
            }
        }
    }

    /// Asks before closing, in a popover pointing at the row (Mail).
    func confirmClose(_ ws: Workspace) {
        let present = {
            // Where the row is, from its cell (`WorkspacesListControl.rowFrame`). Each row used to
            // carry a UIKit probe view for this: one more platform view to make, place and trait
            // for every row a fast scroll brings on screen.
            closingFrame = rowFrames.anchor.flatMap { listControl.rowFrame(WorkspacesListModel.rowID(ws.id), in: $0) } ?? .zero
            closing = ws
        }
        // At accessibility sizes the popover is about as tall as the screen
        // and fits only under a row near the top: bring the row up first, then
        // point at it where it is (round 2 review: it pointed 80 pt off).
        guard typeSize.isAccessibilitySize else { return present() }
        listControl.scrollTo(WorkspacesListModel.rowID(ws.id), atTop: true, animated: true, completion: present)
    }

    /// The close popover's anchor: a view over the list at the row's place.
    /// Not on the row itself: a row's own presentation is dropped while its
    /// swipe actions close.
    private var closeAnchor: some View {
        Color.clear
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background { FrameProbe(id: "anchor") { rowFrames.anchor = $0 } }
            .overlay(alignment: .topLeading) { anchor }
            .allowsHitTesting(false)
    }

    private var anchor: some View {
        Color.clear
            .frame(width: max(closingFrame.width, 1), height: max(closingFrame.height, 1))
            // Padding, not an offset: the popover points at the layout frame.
            .padding(.leading, max(closingFrame.minX, 0))
            .padding(.top, max(closingFrame.minY, 0))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .confirmationDialog(bulkClosing.map { WorkspaceBulkClose.question($0.targets.count) } ?? "", isPresented: isPresented($bulkClosing),
                                titleVisibility: .visible, presenting: bulkClosing) { bulk in
                Button(bulk.targets.count == 1 ? "Close Workspace" : "Close Workspaces", role: .destructive) {
                    theme.haptics.impactLight()
                    withAnimation(theme.motion.smooth.animation.unlessReduceMotion) {
                        if bulk.groups.isEmpty {
                            creator.close(bulk.targets)
                        } else {
                            creator.closeGroups(bulk.groups, on: bulk.workspace.macID)
                        }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: { bulk in
                Text(bulk.message(macName: mac(bulk.workspace.macID).map(displayName) ?? "the Mac"))
            }
            .modifier(WorkspaceCloseDialog(closing: $closing, macName: { ws in mac(ws.macID).map(displayName) }) { ws in
                withAnimation(theme.motion.smooth.animation.unlessReduceMotion) { creator.close(ws) }
            })
    }

    /// Set Icon…: the symbol picker.
    func startIconPicker(_ ws: Workspace) { iconPicking = ws }

    /// New Workspace Group…: asks for the name.
    func startNewEmptyGroup(on macID: String) {
        groupNameText = ""
        newGroupOnMac = macID
    }

    /// Group by None / Group by Folder.
    func setGrouping(_ value: WorkspaceListGrouping) {
        theme.haptics.selection()
        withAnimation(theme.motion.smooth.animation.unlessReduceMotion) { groupingRaw = value.rawValue }
    }

    /// Move Workspace to New Group: asks for the name.
    func startNewGroup(_ ws: Workspace) {
        groupNameText = ""
        newGroupFor = ws
    }

    /// Close Other / Above / Below: asks first, in the popover.
    func confirmBulkClose(_ bulk: BulkClose) { bulkClosing = bulk }

    func confirmDeleteGroup(_ target: GroupTarget) { deletingGroup = target }

    /// Rename asks in the alert over either list (`WorkspaceRenameAlert`), the Metal list's too: the same question,
    /// Cancel and Rename.
    func startRename(_ ws: Workspace) {
        renameText = ws.title
        renaming = ws
    }

    /// "Aziz's Mac Studio · feat-cmux-next-ios", "· Offline" for an offline Mac ("· Asleep" when it
    /// said why, ``MacOfflineReason/detail``).
    func menuHeader(_ ws: Workspace, macName: String, offline: Bool, reason: MacOfflineReason? = nil) -> String {
        var parts = [macName]
        if !ws.place.isEmpty { parts.append(ws.place) }
        if offline { parts.append(reason?.detail ?? "Offline") }
        return parts.joined(separator: " · ")
    }

    /// A fold line's words after the Mac's name ("Asleep · Last seen 2h ago") and its glyph (the
    /// moon only for a Mac that said it sleeps, or one that said nothing).
    static func foldDetail(_ fold: WorkspaceInbox.Fold, now: Date) -> (text: String, symbol: String) {
        switch fold.reason {
        case .offline:
            (RelativeStamp(now: now).presence(isOnline: false, lastSeenAt: fold.mac.lastSeenAt, reason: fold.mac.offlineReason),
             fold.mac.offlineReason?.symbol ?? MacOfflineCopy.symbol)
        case .notConnected: ("Not connected", "bolt.horizontal.circle")
        case .failed: ("Can't connect", "bolt.horizontal.circle")
        }
    }

    /// One line for an offline Mac ("MacBook Pro · Last seen 2h ago  3 ›"),
    /// unfolding its rows in place; or for an online Mac the phone is not
    /// linked to (live), linking it on a tap.
    private func foldLine(_ fold: WorkspaceInbox.Fold, now: Date) -> some View {
        let isOpen = fold.isForcedOpen || unfolded.contains(fold.mac.id)
        let (detail, glyph) = Self.foldDetail(fold, now: now)
        return Button {
            switch fold.reason {
            case .offline:
                theme.haptics.selection()
                let opening = !unfolded.contains(fold.mac.id)
                withAnimation(theme.motion.smooth.animation.unlessReduceMotion) {
                    if opening { unfolded.insert(fold.mac.id) } else { unfolded.remove(fold.mac.id) }
                }
                // Rows opening below the visible area: bring the first into view.
                if opening, let first = fold.workspaces.first,
                   (rowFrames.frame(of: "fold.\(fold.mac.id)")?.maxY ?? 0) + WorkspaceRow.minHeight > listControl.visibleBottom {
                    Task { @MainActor in
                        await Task.yield()
                        listControl.scrollTo(WorkspacesListModel.rowID(first.id), atTop: false, animated: true)
                    }
                }
            case .notConnected, .failed:
                reconnect?(fold.mac.id)
            }
        } label: {
            HStack(spacing: 0) {
                // The glyph in the rows' gutter, the Mac's name at their titles' x.
                // An offline Mac's glyph says why when it said (the moon only for one that sleeps).
                Image(systemName: glyph)
                    .frame(width: gutter)
                    .accessibilityHidden(true)
                // The name with its tag capsule, as Settings → Devices shows it;
                // the plain text form when the capsule line doesn't fit.
                // At accessibility sizes: name (never broken mid-word), the tag
                // on its own line, then the presence, as Devices does.
                Group {
                    if typeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 4) {
                            UnbrokenText(fold.mac.name, style: .footnote, weight: .semibold)
                            if let tag = sameNames.tag(for: fold.mac.id) { MacNameTag(tag) }
                            UnbrokenText(detail, style: .footnote, weight: .semibold)
                        }
                    } else {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 6) {
                                Text(fold.mac.name).lineLimit(1)
                                if let tag = sameNames.tag(for: fold.mac.id) { MacNameTag(tag) }
                                Text("· \(detail)").lineLimit(1)
                            }
                            Text("\(displayName(fold.mac)) · \(detail)")
                                .lineLimit(3)
                        }
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text("\(displayName(fold.mac)) · \(detail)"))
                Spacer(minLength: 8)
                if fold.reason != .offline {
                    if reconnect != nil { Text(fold.reason == .notConnected ? "Connect" : "Retry") }
                } else if !fold.isForcedOpen {
                    Text("\(fold.workspaces.count)")
                        .monospacedDigit()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                        .animation(theme.motion.snap.animation.unlessReduceMotion, value: isOpen)
                        .padding(.leading, 6)
                        .accessibilityHidden(true)
                }
            }
            .font(theme.type.meta.weight(.semibold))
            .foregroundStyle(theme.colors.label2)
            .frame(minHeight: 32)
            .contentShape(.rect)
        }
        .buttonStyle(.cmuxPressFill)
        .disabled(fold.isForcedOpen || (fold.reason != .offline && reconnect == nil))
        .accessibilityValue(fold.reason == .offline && !fold.isForcedOpen ? (isOpen ? "Expanded" : "Collapsed") : "")
        .background { FrameProbe(id: "fold.\(fold.mac.id)") { rowFrames.rows["fold.\(fold.mac.id)"] = WeakProbe(view: $0) } }
        .accessibilityIdentifier("workspaces.fold.\(fold.mac.id)")
    }


    /// What the page says when every Mac is offline (``WorkspaceInbox/asleepNote``). One Mac that
    /// said why says it in its own words (``MacOfflineCopy``, as its empty state and Home do); else
    /// "Your Macs are offline", and each Mac's fold line says its own reason.
    struct AllOfflineNote: Hashable, Sendable {
        var symbol: String
        var title: String
        var message: String
    }

    func allOfflineNote(_ inbox: WorkspaceInbox, overRows: Bool) -> AllOfflineNote {
        Self.allOfflineNote(only: inbox.onlyOfflineMac, name: inbox.onlyOfflineMac.map(displayName), overRows: overRows,
                            now: SurfaceMinuteClock.workspaces.now)
    }

    /// `only`: the one Mac in scope (``WorkspaceInbox/onlyOfflineMac``), `name` as the list names it.
    /// `overRows`: the note over the kept rows (their fold lines already say when each Mac was last
    /// seen); else the page's empty state.
    static func allOfflineNote(only mac: MacDevice?, name: String?, overRows: Bool, now: Date) -> AllOfflineNote {
        if let mac, let name, mac.offlineReason != nil {
            let copy = offlineCopy(mac, name: name, now: now, lastSeen: !overRows)
            return AllOfflineNote(symbol: copy.symbol, title: copy.title, message: copy.message)
        }
        // The Macs gave no single reason (several Macs, or one that went without saying): the
        // service only knows no Mac has cmux connected (quit, restarting, no network or asleep),
        // so never claim a Mac sleeps (Aziz, 2026-11-25: "it says mac is asleep incorrect").
        return AllOfflineNote(
            symbol: MacOfflineCopy.symbol,
            title: "Your Macs are offline",
            message: overRows
                ? "Open cmux on a Mac and make sure it's awake and online to open its workspaces."
                : "Open cmux on a Mac and make sure it's awake and online to see its workspaces."
        )
    }

    /// The all-offline note over the offline Macs' kept rows (`WorkspaceInbox.asleepNote`
    /// `.overRows`): the list's first item. With every Mac offline the banner over the list is the
    /// moon "Offline · Retry" pill, which covered the note's moon while it floated over the list (Aziz,
    /// TestFlight, 2026-12-04); the list now starts under the banner's slot (`BannerContentInset`),
    /// so the note keeps only some air above its moon.
    private func asleepNote(_ note: AllOfflineNote) -> some View {
        VStack(spacing: 16) {
            VStack(spacing: 8) {
                Image(systemName: note.symbol)
                    .font(.system(size: 28))
                    .foregroundStyle(theme.colors.label)
                    .accessibilityHidden(true)
                Text(note.title)
                    .font(theme.type.emptyTitle)
                    .foregroundStyle(theme.colors.label)
                    .multilineTextAlignment(.center)
                Text(note.message)
                    .font(theme.type.rowSubtitle)
                    .foregroundStyle(theme.colors.label2)
                    .multilineTextAlignment(.center)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("workspaces.asleep.note")
            // A Mac whose standby helper is connected: start cmux on it from here.
            if let mac = startableMac { MacStartLine(store: store, macID: mac.id, macName: displayName(mac)) }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 20)
        .padding(.bottom, 28)
    }

    /// The list's empty state. Every Mac offline is the inbox's call (`asleepNote`): here only
    /// when it kept no row, so it never shows under the list's own note.
    @ViewBuilder private func emptyState(_ inbox: WorkspaceInbox) -> some View {
        if !query.trimmingCharacters(in: .whitespaces).isEmpty {
            ContentUnavailableView.search(text: query)
        } else if let mac = scopedMac {
            scopedEmptyState(mac)
        } else if let target {
            EmptyState(
                symbol: "macwindow",
                title: "No workspaces",
                message: "New workspaces open right away on \(displayName(target)).",
                primaryTitle: "New Workspace",
                primary: { createTapStart(on: target.id) }
            )
            .accessibilityIdentifier("workspaces.empty.all")
        } else if inbox.asleepNote == .emptyPage, let mac = startableMac {
            // A Mac whose standby helper is connected: Start cmux on it (``OfflineMacEmptyState``).
            OfflineMacEmptyState(store: store, macID: mac.id, macName: displayName(mac), offline: offlineCopy(mac))
        } else if inbox.asleepNote == .emptyPage {
            // Same words as the note over rows (``allOfflineNote``).
            let note = allOfflineNote(inbox, overRows: false)
            EmptyState(symbol: note.symbol, title: "\(note.title)", message: "\(note.message)")
                .accessibilityIdentifier("workspaces.empty.asleep")
        } else {
            // A Mac is online, nothing is listed and no Mac takes a new workspace from here: never
            // "offline" for an online Mac.
            EmptyState(symbol: "macwindow", title: "No workspaces")
                .accessibilityIdentifier("workspaces.empty.all")
        }
    }

    /// Filtered to an online Mac with no rows (`MacEmptyState`). Never
    /// "can't take new workspaces" while the phone is still linking it.
    @ViewBuilder private func scopedEmptyState(_ mac: MacDevice) -> some View {
        let canCreate = target != nil
        switch MacEmptyState.resolve(isOnline: mac.isOnline, list: listState(mac.id), connection: store.macConnection[mac.id],
                                     tracksLive: store.tracksMacData, reach: linking?.reach(mac.id) ?? .none, canCreate: canCreate) {
        case .offline:
            // Home's words for the same Mac (``MacOfflineCopy``), and why it went when it said; with
            // Start cmux when the Mac's standby helper is connected (``OfflineMacEmptyState``).
            OfflineMacEmptyState(store: store, macID: mac.id, macName: displayName(mac), offline: offlineCopy(mac))
        case .failed where store.workspacesRefusalNow(mac.id) == .needsPairing:
            // The link is up, but the Mac's host has not approved this iPhone: only pairing again helps.
            EmptyState(
                symbol: "lock.iphone",
                verbatimTitle: MacWorkspacesRefusal.needsPairing.title(macName: displayName(mac)),
                verbatimMessage: MacWorkspacesRefusal.needsPairing.message(macName: displayName(mac)),
                // retry-prompt-ok: pairing again asks the Mac's Allow prompt (a side effect on the Mac)
                primaryTitle: reconnect == nil ? nil : LocalizedStringKey(MacWorkspacesRefusal.pairAgain),
                primary: reconnect.map { reconnect in { reconnect(mac.id) } }
            )
            .accessibilityIdentifier("workspaces.needs-pairing")
        case .failed where store.workspacesRefusalNow(mac.id) == .notAnswering:
            // The link is up; cmux on the Mac is stopped or restarting, and the list binds again by itself.
            EmptyState(
                symbol: "hourglass",
                verbatimTitle: MacWorkspacesRefusal.notAnswering.title(macName: displayName(mac)),
                verbatimMessage: MacWorkspacesRefusal.notAnswering.message(macName: displayName(mac))
            )
            .accessibilityIdentifier("workspaces.mac-not-answering")
        case .failed:
            EmptyState(
                symbol: "bolt.horizontal.circle",
                title: "Can't connect to \(displayName(mac))",
                message: "\(displayName(mac)) is online, but this \(CmuxMobileDevice.name) can't reach it.",
                primaryTitle: reconnect == nil ? nil : "Retry",
                primary: reconnect.map { reconnect in { reconnect(mac.id) } }
            )
            .accessibilityIdentifier("workspaces.failed")
        case .notConnected:
            EmptyState(
                symbol: "link",
                title: "\(displayName(mac)) isn't connected",
                message: "Connect to this Mac to view its workspaces.",
                primaryTitle: reconnect == nil ? nil : "Connect",
                primary: reconnect.map { reconnect in { reconnect(mac.id) } }
            )
            .accessibilityIdentifier("workspaces.empty.not-connected")
        case .othersMac:
            EmptyState(
                symbol: "person.crop.circle.badge.questionmark",
                title: "\(displayName(mac)) belongs to a teammate",
                message: "Only the account that added \(displayName(mac)) can open its workspaces."
            )
            .accessibilityIdentifier("workspaces.empty.others-mac")
        case .connecting:
            VStack(spacing: 12) {
                CmuxSpinner(role: .connecting)
                Text("Connecting to \(displayName(mac))…")
                    .font(theme.type.rowSubtitle)
                    .foregroundStyle(theme.colors.label2)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("workspaces.empty.connecting")
        case .empty(let canCreate):
            EmptyState(
                symbol: "macwindow",
                title: "No workspaces on \(displayName(mac))",
                message: canCreate ? "New workspaces open right away." : "\(displayName(mac)) can't take new workspaces yet. Update cmux on the Mac.",
                primaryTitle: canCreate ? "New Workspace" : nil,
                primary: canCreate ? { createTapStart(on: mac.id) } : nil
            )
            .accessibilityIdentifier("workspaces.empty.mac")
        }
    }

    func toolbarHost() -> some View {
        let macs = macs
        let entries = macs.count > 1 ? macText.entries(MacFilterMemo.Input(macs: macs, accountMacs: accountMacs, connection: store.macConnection,
                                                                           linkStatus: store.macLinkStatus, live: store.tracksMacData,
                                                                           now: SurfaceMinuteClock.workspaces.now)) : []
        let filterValue = scopedMac.map { mac in
            [displayName(mac), entries.first { $0.id == mac.id }?.detail].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: ", ")
        } ?? "All Macs"
        let model = WorkspacesToolbar.Model(
            showsFilter: macs.count > 1, entries: entries, scope: scope, filterValue: filterValue, grouping: grouping
        )
        return WorkspacesToolbar(model: model, host: self).equatable()
    }

    /// What the compose panel lists (`WorkspaceComposeButton`), read from the store: the target Mac's
    /// recent folders follow its activity, so each Mac update re-reads them. `WorkspaceComposeHost`
    /// reads it through a `MenuSnapshot`, so an open panel keeps what it showed when it opened.
    func composeModel() -> WorkspaceComposeModel {
        let target = target
        return WorkspaceComposeModel(
            target: target, showsMacPicker: scope == .all, sameNames: sameNames,
            recents: target.map { creator.recentDirectories(on: $0.id) } ?? [],
            tap: target.map { creator.tapStart(on: $0.id) },
            options: target.map { creator.options(on: $0.id) }, macs: creator.availableMacs,
            canNewGroup: target.map { creator.canCreateGroup(on: $0.id) } ?? false,
            agentDestinations: NewAgentChatDestination.all(creator),
            browsesFolders: target.map { creator.options(on: $0.id).directories && creator.folders.offersBrowsing(on: $0.id) } ?? false
        )
    }

    /// The compose button at the bottom trailing corner (`WorkspaceComposeButton`): New Workspace on
    /// the target Mac, and the other ways to start in its panel, drawn from `model` (a snapshot of
    /// `composeModel()`, `WorkspaceComposeHost`). `presented` tells the snapshot the panel opened or closed.
    func composeButton(_ model: WorkspaceComposeModel, presented: @escaping (Bool) -> Void) -> some View {
        let target = model.target
        return WorkspaceComposeButton(
            creator: creator, target: target, showsMacPicker: model.showsMacPicker, sameNames: model.sameNames,
            recents: model.recents, tap: model.tap, options: model.options, macs: model.macs,
            canNewGroup: model.canNewGroup,
            newGroup: { if let id = target?.id { startNewEmptyGroup(on: id) } },
            agentDestinations: model.agentDestinations,
            createOn: { start, directory, macID in create(start, directory: directory, on: macID) },
            browsesFolders: model.browsesFolders,
            unavailable: { newWorkspaceUnavailable() },
            presented: presented
        ) { start, directory in
            create(start, directory: directory, on: target?.id)
        }
        .equatable()
    }

    /// New task, inline (`InlineTaskComposer`): the composer bar beside the compose button.
    func inlineComposer(composeOpen: Bool, expanded: Binding<Bool>) -> some View {
        InlineTaskComposer(creator: creator, sameNames: sameNames, composeOpen: composeOpen, expanded: expanded) { ws in
            openWorkspace(ws, status: .working)
        }
    }

    /// On for the chosen scope; turning one on chooses it (turning the chosen one off does nothing).
    func chosen(_ value: MacScope) -> Binding<Bool> {
        Binding(get: { scope == value }, set: { if $0 { select(value) } })
    }

    func retry() async {
        await retryLoad?()
    }
}

/// The Workspaces rows and the subtitle over them: the part of the page that reads the
/// workspaces, so a busy Mac's updates re-run this view, not the page with its dialogs.
struct WorkspacesListRows: View {
    let host: WorkspacesList

    var body: some View {
        #if DEBUG
        let _ = ListApplyProbe.shared.count("ws.rows.body")
        #endif
        host.rows()
    }
}

/// The page's one skeleton: whether it shows reads the inbox, so it is its own view.
struct WorkspacesSkeletonHost: View {
    let host: WorkspacesList

    // placeholder-ok: nothing cached for this team (no list ever loaded); cached rows draw instead.
    var body: some View { host.skeletonHost() }
}

/// The page's slow-refresh watch (`WorkspacesList.updatesOverRows`): "Updating…" shows in the
/// shell's top toast only once a refresh over the rows has run the shared quiet bound
/// (``QuietStatusGate/threshold``, 10 s: it has nothing to tap), not on every refresh. Its own view
/// because it reads the inbox, which every Mac update changes.
struct WorkspacesRefreshWatch: View {
    let host: WorkspacesList
    let gate: QuietStatusGate
    let shows: Binding<Bool>?

    var body: some View {
        Color.clear
            .onChange(of: host.updatesOverRows, initial: true) { was, on in
                // Why "Updating…" would show, for the session timeline: what is still being read.
                if on, SessionTimeline.shared.isOn { SessionTimeline.shared.setCause("banner", ["trigger": "list_refresh", "rule": host.updatingRule]) }
                gate.update(down: on)
                // The refresh over the rows ended: where "Updating…" goes (shown or not yet past
                // its quiet bound), the end of each Mac's list load (`WorkspaceListLoad`).
                if was, !on { WorkspaceListLoadRecorder.shared.updatingCleared() }
            }
            .onChange(of: WorkspacesList.showsUpdating(gateShown: gate.isShown, updatesOverRows: host.updatesOverRows,
                                                       partial: host.showsPartialList), initial: true) { _, shown in
                if let shows, shows.wrappedValue != shown { shows.wrappedValue = shown }
            }
    }
}

/// The toolbar's model (its New Workspace menu lists recent folders by the Mac's activity): its
/// own view, so reading the workspaces for it does not re-run the page.
struct WorkspacesToolbarHost: View {
    let host: WorkspacesList

    var body: some View { host.toolbarHost() }
}

/// A row's inputs as plain values: SwiftUI compares them and skips the row
/// (its body, menu and accessibility actions) when none changed, so an update
/// costs O(changed rows), not O(rows).
struct WorkspaceRowModel: Equatable {
    var workspace: Workspace
    var status: WorkspaceStatus
    /// Named on idle rows when Recent mixes several Macs.
    var macName: String?
    var offlineMacName: String?
    /// A last-known (cached) row, dimmed.
    var isStale: Bool
    var tracksMacData: Bool
    var canManage: Bool
    var canArrange: Bool
    var canDuplicate: Bool
    /// Archive / Unarchive Workspace (its Mac keeps the sidebar document).
    var canArchive = false
    var canMoveUp: Bool
    var canMoveDown: Bool
    /// Settings → Compact Workspace List: the name line only.
    var compact = false
    /// Open beside the list (``WorkspacesList/selectedWorkspaceID``).
    var isSelected = false

    /// Whether a row drawn from `other` shows what one drawn from this would: every value equal
    /// but the workspace's place in its Mac's order (`Workspace.sidebarIndex`), which no row draws
    /// (whether Move Up and Move Down apply are values of their own here).
    func looksLike(_ other: WorkspaceRowModel) -> Bool {
        if workspace.sidebarIndex == other.workspace.sidebarIndex { return self == other }
        var placed = other
        placed.workspace.sidebarIndex = workspace.sidebarIndex
        return self == placed
    }
}

/// One Workspaces row and what it carries: the tap, the press fill, the
/// stale dimming, the menu (built when shown) and the accessibility actions.
/// Equal models skip the body; `host` only runs actions and is not compared.
struct WorkspaceListRow: View, Equatable {
    let model: WorkspaceRowModel
    let host: WorkspacesList

    nonisolated static func == (a: Self, b: Self) -> Bool { a.model == b.model }

    var body: some View {
        #if DEBUG
        let _ = ListApplyProbe.shared.count("ws.row.body")
        #endif
        let ws = model.workspace
        let host = host
        // The workspace as the list has it when an action runs. The row is not drawn again when
        // only the workspace's place in its Mac's order changed (`looksLike`), so the value it
        // was drawn from can be behind in that; Move Up and Down read the place.
        let current = { host.inbox.workspace(ws.id) ?? ws }
        Button {
            host.openWorkspace(current(), status: model.status)
        } label: {
            WorkspaceRow(workspace: ws, status: model.status, macName: model.macName, offlineMacName: model.offlineMacName,
                         compact: model.compact)
        }
        // Not the List's cell highlight: it stuck on as a gray pill while a
        // swipe was under way. A press fill that ends when the touch moves.
        .buttonStyle(RowPressStyle(isSelected: model.isSelected) { host.rowPressBegan(current(), status: model.status) })
        .accessibilityAddTraits(model.isSelected ? .isSelected : [])
        // Last-known rows (live mode), dimmed until the Mac answers on this link.
        .opacity(model.isStale ? 0.55 : 1)
        .animation(theme.motion.smooth.animation.unlessReduceMotion, value: model.isStale)
        .onAppear {
            #if DEBUG
            // The list rig's seeded rows, not the mock ones shown before it seeds (LaunchTTIUITests).
            let countsForLaunch = ListStressSettings.shared.countsListFrame(rowID: ws.id)
            #else
            let countsForLaunch = true
            #endif
            if countsForLaunch { LaunchMarks.shared.markNextFrame("workspaces_list_frame") }
            // verify/fast-connect.md: when a row is first on screen, cached or live.
            if model.tracksMacData {
                ConnectTimeline.shared.mark(model.isStale ? "workspace_row_cached" : "workspace_row_live")
            }
        }
        .accessibilityActions {
            if model.canManage {
                if model.canArrange {
                    Button(WorkspaceActionCopy.pinTitle(pinned: ws.isPinnedAnywhere)) { host.creator.setPinned(current(), !ws.isPinnedAnywhere) }
                    if model.canArchive {
                        Button(WorkspaceActionCopy.archiveTitle(archived: ws.isArchived)) { host.creator.setArchived(current(), !ws.isArchived) }
                    }
                    if model.canMoveUp {
                        Button("Move Workspace Up") {
                            let ws = current()
                            host.creator.move(ws, by: -1, among: host.inbox.macOrder(of: ws))
                        }
                    }
                    if model.canMoveDown {
                        Button("Move Workspace Down") {
                            let ws = current()
                            host.creator.move(ws, by: 1, among: host.inbox.macOrder(of: ws))
                        }
                    }
                }
                Button("Rename") { host.startRename(current()) }
                if model.canDuplicate { Button(WorkspaceCreator.duplicateTitle) { host.creator.duplicate(current()) } }
                Button("Close") { host.confirmClose(current()) }
            }
        }
        .accessibilityIdentifier("workspace.row.\(ws.id)")
    }
}

/// The Workspaces toolbar: the Mac filter and the list's view options, drawn from plain
/// values (`Model`). Equal models skip it, so the bar's items are rebuilt only
/// when what they show changes. `host` only runs actions and is not compared.
struct WorkspacesToolbar: View, Equatable {
    struct Model: Equatable {
        var showsFilter: Bool
        var entries: [MacFilterMemo.Entry]
        var scope: MacScope
        /// The chosen Mac and its presence and link line, for VoiceOver.
        var filterValue: String
        /// Group by None / Group by Folder.
        var grouping: WorkspaceListGrouping
    }

    let model: Model
    let host: WorkspacesList

    nonisolated static func == (a: Self, b: Self) -> Bool { a.model == b.model }

    var body: some View {
        let model = model
        let host = host
        Color.clear
            .accessibilityHidden(true)
            .toolbar {
                // Each item an Equatable view: SwiftUI re-hosts every bar item when
                // any preference of the screen changes (each list update), and an
                // equal item then skips its menu, its labels and their symbol lookups.
                ToolbarItemGroup(placement: .topBarTrailing) {
                    WorkspacesFilterMenu(model: model, host: host).equatable()
                }
            }
    }
}

/// The Mac filter: All Macs, then each Mac (online first) with its presence
/// (and the live link line) as the subtitle.
struct WorkspacesFilterMenu: View, Equatable {
    let model: WorkspacesToolbar.Model
    let host: WorkspacesList

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.model.entries == b.model.entries && a.model.scope == b.model.scope && a.model.filterValue == b.model.filterValue
            && a.model.showsFilter == b.model.showsFilter && a.model.grouping == b.model.grouping
    }

    var body: some View {
        Menu {
            // The Mac sidebar's Group ▸ Group by None / Group by Folder, for this list.
            Section(String(localized: "mobile.workspaces.group", defaultValue: "Group", bundle: .module)) {
                ForEach(WorkspaceListGrouping.allCases, id: \.self) { value in
                    Toggle(isOn: Binding(get: { model.grouping == value }, set: { if $0 { host.setGrouping(value) } })) {
                        Label(value.title, systemImage: value.systemImage)
                    }
                    .accessibilityIdentifier("workspaces.groupBy.\(value.rawValue)")
                }
            }
            if model.showsFilter { macToggles }
        } label: {
            if model.showsFilter {
                Label(String(localized: "mobile.workspaces.filter", defaultValue: "Filter", bundle: .module),
                      systemImage: model.scope == .all ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
            } else {
                Label(String(localized: "mobile.workspaces.options", defaultValue: "View Options", bundle: .module),
                      systemImage: model.grouping == .folder ? "folder.circle" : "line.3.horizontal.decrease")
            }
        }
        // `workspaces.filter` only when it filters Macs (the rigs read it as the Mac filter).
        .accessibilityIdentifier(model.showsFilter ? "workspaces.filter" : "workspaces.viewOptions")
        // The chosen Mac and its presence and link line ("Online · Connected
        // over WebRTC"), so VoiceOver (and the rig's link reader) hears the
        // link without opening the menu.
        .accessibilityValue(model.showsFilter ? model.filterValue : model.grouping.title)
    }

    @ViewBuilder private var macToggles: some View {
        Section {
            // Toggles, not an inline Picker: a Picker drops each Mac's
            // presence subtitle. The chosen row shows the checkmark.
            Toggle(isOn: host.chosen(.all)) {
                Label("All Macs", systemImage: "square.stack.3d.up")
            }
            .accessibilityIdentifier("workspaces.filter.all")
            ForEach(model.entries) { mac in
                // A title and a subtitle Text directly in the label: a menu
                // shows the second as the subtitle (not inside a Label).
                Toggle(isOn: host.chosen(.mac(mac.id))) {
                    Text(mac.title)
                    Text(mac.detail)
                    // The model has no Mac kind (laptop or desktop) yet.
                    Image(systemName: "desktopcomputer")
                }
                .accessibilityIdentifier("workspaces.filter.\(mac.id)")
            }
        }
    }
}

/// Where a Mac's fold line is, read when it unfolds: the line and the anchor
/// overlay carry a UIKit probe view, and the line's probe is converted into
/// the overlay's space at that moment. (SwiftUI geometry callbacks inside
/// list cells did not follow scrolling, so a stored frame went stale.) A
/// plain reference: registering never re-renders the list. A workspace row's
/// place comes from its cell instead (`WorkspacesListControl.rowFrame`).
final class RowFrames {
    var rows: [String: WeakProbe] = [:]
    weak var anchor: FrameProbe.Probe?

    /// The row's frame in the anchor overlay, now; nil when it is not on screen.
    func frame(of id: String) -> CGRect? {
        guard let probe = rows[id]?.view, probe.id == id, probe.window != nil, let anchor else { return nil }
        return probe.convert(probe.bounds, to: anchor)
    }
}

struct WeakProbe {
    weak var view: FrameProbe.Probe?
}

/// An invisible UIKit view the size of its SwiftUI parent, tagged with an id.
struct FrameProbe: UIViewRepresentable {
    let id: String
    let register: (Probe) -> Void

    final class Probe: UIView {
        var id = ""
    }

    func makeUIView(context: Context) -> Probe {
        let probe = Probe()
        probe.isUserInteractionEnabled = false
        probe.id = id
        register(probe)
        return probe
    }

    func updateUIView(_ probe: Probe, context: Context) {
        // A reused cell carries another row now.
        probe.id = id
        register(probe)
    }
}

/// A row's press feedback: the `fillSelected` color behind the whole row
/// while the finger is down, and only then. A scroll or a swipe cancels the
/// press, so it never stays on behind swipe actions.
///
/// On and off with the finger, never faded: SwiftUI animates a button
/// style's release, so the fill used to fade out over the opening page and
/// was still on the row as the list came back (Aziz, 2026-12-03: "the
/// highlighting after-effect from clicking a workspace, which I hate"). No
/// row is drawn as selected before or after a page opens
/// (`WorkspaceRowNoHighlightUITests`).
struct RowPressStyle: ButtonStyle {
    /// The row is the selection beside the list (a split view's): the fill stays.
    var isSelected = false
    /// The press began (the fill shows): the row's warm ahead (`rowPressBegan`).
    var pressBegan: () -> Void = {}

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                theme.colors.fillSelected.color
                    .opacity(configuration.isPressed || isSelected ? 1 : 0)
                    .padding(.vertical, -10)
                    .padding(.trailing, -20)
                    // The release's (and any enclosing) animation never reaches the fill.
                    .transaction { $0.animation = nil }
            }
            .onChange(of: configuration.isPressed) { _, pressed in
                if pressed { pressBegan() }
            }
    }
}

/// A section title as a row that scrolls with the list (not a pinned
/// header: pinned plain headers overlap rows under the glass bar). It starts
/// at the rows' titles, after their status gutter (SPEC 4.2.1: one text column).
struct SectionTitle: View {
    let title: String
    @Environment(\.dynamicTypeSize) private var typeSize

    /// The title's x from the screen edge: the rows' text column.
    static func leading(_ size: DynamicTypeSize) -> CGFloat { CmuxMobileListColumn.plain(size).text }

    var body: some View {
        Text(title)
            .font(theme.type.meta.weight(.semibold))
            .foregroundStyle(theme.colors.label2)
            .frame(maxWidth: .infinity, alignment: .leading)
            // At the rows' text column (the cell's margins put it at the screen edge).
            .padding(.leading, Self.leading(typeSize))
            .accessibilityAddTraits(.isHeader)
    }
}

/// A group header's label: a disclosure chevron, the group's color, its name,
/// and how many workspaces it holds while folded.
struct GroupHeaderLabel: View {
    let group: MacWorkspaceGroup
    let count: Int
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        // From the screen edge: the chevron centered in the rows' status
        // gutter, the name at their titles' x, its color dot after it.
        HStack(spacing: 0) {
            Image(systemName: "chevron.right")
                .font(theme.type.meta.weight(.semibold))
                .rotationEffect(.degrees(group.isCollapsed ? 0 : 90))
                // Turns with the rows sliding out or in (the list animates the fold), not at once.
                .animation(theme.motion.smooth.animation.unlessReduceMotion, value: group.isCollapsed)
                .foregroundStyle(theme.colors.label2)
                .frame(width: Self.titleLeading(typeSize))
            Text(group.displayName)
                .font(theme.type.meta.weight(.semibold))
                .foregroundStyle(theme.colors.label)
                .lineLimit(1)
            Circle()
                .fill(swatch)
                .frame(width: 8, height: 8)
                .padding(.leading, 8)
            Spacer(minLength: 8)
            if group.isCollapsed {
                Text(String(count))
                    .font(theme.type.meta)
                    .foregroundStyle(theme.colors.label2)
            }
        }
        // An archived group draws its header dimmed, as the Mac's (`GroupHeaderRowView`, archivedAlpha).
        .opacity(group.isArchived == true ? WorkspaceRow.archivedOpacity : 1)
        .animation(theme.motion.smooth.animation.unlessReduceMotion, value: group.isArchived)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(group.isArchived == true ? "\(group.displayName), archived" : group.displayName)
        .accessibilityValue(group.isCollapsed ? "Collapsed, \(count) workspaces" : "Expanded")
    }

    private var swatch: Color {
        WorkspaceSwatch.color(stored: group.color) ?? theme.colors.label3.color
    }

    /// The name's x from the screen edge: the rows' text column.
    static func titleLeading(_ size: DynamicTypeSize) -> CGFloat { CmuxMobileListColumn.plain(size).text }
}

/// Group by Folder's header: the folder's name over its rows, at the rows' text column.
struct FolderHeaderLabel: View {
    let folder: String
    let count: Int
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(spacing: 0) {
            Image(systemName: "folder")
                .font(theme.type.meta)
                .foregroundStyle(theme.colors.label2)
                .frame(width: GroupHeaderLabel.titleLeading(typeSize))
            Text(WorkspaceListGrouping.title(folder))
                .font(theme.type.meta.weight(.semibold))
                .foregroundStyle(theme.colors.label)
                .lineLimit(1)
            Spacer(minLength: 8)
            Text(String(count))
                .font(theme.type.meta)
                .foregroundStyle(theme.colors.label2)
        }
        .padding(.top, 6)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isHeader)
        .accessibilityLabel("Folder \(WorkspaceListGrouping.title(folder))")
        .accessibilityValue(count == 1 ? "1 workspace" : "\(count) workspaces")
        .accessibilityIdentifier("workspace.folder.\(folder.isEmpty ? "none" : folder)")
    }
}

/// A Mac workspace group the person is renaming or deleting.
struct GroupTarget: Identifiable {
    var group: MacWorkspaceGroup
    var macID: String
    var id: String { "\(macID)-\(group.id)" }
}

/// A bulk close waiting for the person's answer.
struct BulkClose: Identifiable {
    var kind: WorkspaceBulkClose
    var workspace: Workspace
    var targets: [Workspace]
    /// Close All in Group / Close Other Groups: the groups that close with their workspaces.
    var groups: [MacWorkspaceGroup] = []
    var id: String { "\(kind.rawValue)-\(workspace.id)-\(groups.map(\.id).joined(separator: ","))" }

    /// "a, b and c close on <Mac>, with their tabs."
    func message(macName: String) -> String {
        let names = targets.map(\.title)
        let list = names.count <= 4 ? ListFormatter.localizedString(byJoining: names)
            : ListFormatter.localizedString(byJoining: Array(names.prefix(3)) + ["\(names.count - 3) more"])
        return "\(list) close on \(macName), with their tabs."
    }
}

/// The Mac's workspace color swatch (its `GroupColor.swatch` hue, chroma and brightness).
enum WorkspaceSwatch {
    static func color(_ color: WorkspaceColor) -> Color {
        let (hue, chroma) = color.hueAndChroma
        return Color(UIColor { traits in
            let dark = traits.userInterfaceStyle == .dark
            return UIColor(hue: hue / 360, saturation: (dark ? 0.40 : 0.42) * chroma, brightness: dark ? 0.68 : 0.64, alpha: 1)
        })
    }

    /// A stored color: a palette name, or `#RRGGBB`.
    static func color(stored: String?) -> Color? {
        if let palette = WorkspaceColor(stored: stored) { return color(palette) }
        guard let stored, stored.hasPrefix("#"), stored.count >= 7, let value = UInt32(stored.dropFirst().prefix(6), radix: 16) else { return nil }
        return Color(red: Double((value >> 16) & 0xFF) / 255, green: Double((value >> 8) & 0xFF) / 255, blue: Double(value & 0xFF) / 255)
    }

    /// A menu icon: a filled circle in the color (menus draw images, not shapes).
    /// Drawn once per color: a menu lists nine of them.
    @MainActor static func image(_ color: WorkspaceColor) -> Image { Image(uiImage: uiImage(color)) }

    /// The same circle for a UIKit menu, drawn once per color.
    @MainActor static func uiImage(_ color: WorkspaceColor) -> UIImage {
        if let image = images[color] { return image }
        let (hue, chroma) = color.hueAndChroma
        let fill = UIColor(hue: hue / 360, saturation: 0.42 * chroma, brightness: 0.64, alpha: 1)
        let size = CGSize(width: 16, height: 16)
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            fill.setFill()
            UIBezierPath(ovalIn: CGRect(origin: .zero, size: size)).fill()
        }.withRenderingMode(.alwaysOriginal)
        images[color] = image
        return image
    }

    @MainActor private static var images: [WorkspaceColor: UIImage] = [:]

    /// Whether the phone draws `name` as an SF Symbol (a workspace icon is a
    /// symbol or an emoji), looked up once per name, not on every row pass.
    @MainActor static func isSymbol(_ name: String) -> Bool {
        if let known = symbols[name] { return known }
        let known = UIImage(systemName: name) != nil
        symbols[name] = known
        return known
    }

    @MainActor private static var symbols: [String: Bool] = [:]
}

/// SPEC 11.1 workspace row, Mail anatomy: a status gutter (32 pt at Large,
/// scaling with Dynamic Type), then the name and its time, then the status
/// sentence.
struct WorkspaceRow: View {
    let workspace: Workspace
    let status: WorkspaceStatus
    /// Named on idle rows when Recent mixes several Macs.
    var macName: String?
    /// The offline Mac, for the VoiceOver hint.
    var offlineMacName: String?
    /// The Mac's Compact Workspace List: one line (the status line goes; VoiceOver still reads it).
    var compact = false
    @Environment(\.dynamicTypeSize) private var typeSize
    /// The status gutter; the title, separators and section titles start after it.
    private var gutter: CGFloat { Self.textLeading(typeSize) }
    private var needsYouDisc: CGFloat { Self.scaled(10, typeSize) }
    private var doneDisc: CGFloat { Self.scaled(8, typeSize) }

    /// `value` at Large, scaled like `.body` for the environment's Dynamic
    /// Type size (the same curve as the row's text). Not `@ScaledMetric`: in
    /// list rows it scaled 32 pt to about 64 pt at Large (round 2 review).
    static func scaled(_ value: CGFloat, _ size: DynamicTypeSize) -> CGFloat {
        CmuxMobileListColumn.scaled(value, size)
    }

    /// The gutter at Large (`CmuxMobileListColumn.plainGutter`).
    static let gutter: CGFloat = CmuxMobileListColumn.plainGutter
    /// The title's x from the screen edge (rows have no leading inset).
    static func textLeading(_ size: DynamicTypeSize) -> CGFloat { CmuxMobileListColumn.plain(size).text }
    /// About one row: unfolding scrolls when the first new row would not fit.
    static let minHeight: CGFloat = 60

    /// Line 2 shows unless the list is compact or it would be blank (an idle
    /// row with no branch, folder or Mac to name): then the row is the name
    /// line alone, as short as a compact row, with no empty line under it.
    static func showsStatusLine(_ workspace: Workspace, status: WorkspaceStatus, macName: String?, compact: Bool) -> Bool {
        !compact && !StatusLine.isBlank(workspace, status: status, macName: macName)
    }

    private var showsStatusLine: Bool {
        Self.showsStatusLine(workspace, status: status, macName: macName, compact: compact)
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            mark
                .opacity(glyphOpacity)
                .frame(width: gutter)
                .alignmentGuide(.firstTextBaseline) { d in d[VerticalAlignment.center] + needsYouDisc / 2 }
                .animation(theme.motion.snap.animation.unlessReduceMotion, value: status)
            VStack(alignment: .leading, spacing: 3) {
                if typeSize.isAccessibilitySize {
                    accessibleNameLine
                } else {
                    // One line: a long name truncates, the time trailing.
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        name.lineLimit(1)
                        Spacer(minLength: 8)
                        time
                    }
                }
                if showsStatusLine {
                    StatusLine(workspace: workspace, status: status, macName: macName)
                        .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                        .opacity(status == .offline ? 0.6 : glyphOpacity)
                }
            }
        }
        .animation(theme.motion.smooth.animation.unlessReduceMotion, value: workspace.isArchived)
        .frame(minHeight: showsStatusLine ? 40 : 32, alignment: .center)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
        .accessibilityHint(offlineMacName.map { "\($0) is offline" } ?? "")
        .accessibilityAddTraits(.isButton)
    }

    /// Line 1 at accessibility sizes. The name wraps only between words (T40: on an iPhone 16e at
    /// AX5, "cmux" broke as "cmu / x" and "ghostty" as "ghost- / ty" in the room its icon and time
    /// left). Its icon is inline, held to the name's first word while the two fit on a line, so a
    /// longer name takes more lines and the row's whole width (the HIG's large-text layouts: stack,
    /// don't squeeze). The first of these where every piece fits on a line:
    /// 1. the time trailing beside the name, the name in up to 2 lines (SPEC 11.1: the time takes
    ///    no line of its own, so more rows fit on the first screen);
    /// 2. the name across the row in up to 3 lines, the time under it;
    /// 3. the same with the icon on a line of its own (its first word fits only without it);
    /// 4. a word wider than the row: the name on one line, shrunk to fit (to half at most), else
    ///    truncated, the time under it.
    private var accessibleNameLine: some View {
        let held = nameWords(holdingIcon: true)
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                WholeWordsText(nameText(holdingIcon: true), words: held, lines: 2)
                time
            }
            VStack(alignment: .leading, spacing: 3) {
                WholeWordsText(nameText(holdingIcon: true), words: held, lines: 3)
                time
            }
            VStack(alignment: .leading, spacing: 3) {
                WholeWordsText(nameText(holdingIcon: false), words: nameWords(holdingIcon: false), lines: 3)
                time
            }
            VStack(alignment: .leading, spacing: 3) {
                nameText(holdingIcon: true).lineLimit(1).minimumScaleFactor(0.5)
                time
            }
        }
    }

    /// The name as one text, its icon (an SF Symbol or an emoji) inline before it. `holdingIcon`: a
    /// no-break space joins the icon to the first word, so the line breaker never leaves the icon
    /// alone on a line; else an ordinary space, where it may wrap.
    private func nameText(holdingIcon: Bool) -> Text {
        let title = titleText(workspace.title)
        guard let icon = leadingText else { return title }
        return holdingIcon ? Text("\(icon)\u{00A0}\(title)") : Text("\(icon) \(title)")
    }

    /// The pieces `nameText(holdingIcon:)` may wrap between, each drawn as it is there
    /// (``WholeWordsText``): held, the icon and the first word are one piece.
    private func nameWords(holdingIcon: Bool) -> [Text] {
        var words = Self.wrapWords(workspace.title).map(titleText)
        guard let icon = leadingText else { return words }
        guard holdingIcon, let first = words.first else { return [icon] + words }
        words[0] = Text("\(icon)\u{00A0}\(first)")
        return words
    }

    private func titleText(_ string: String) -> Text {
        Text(verbatim: string)
            .font(theme.type.rowTitle.weight(.semibold))
            .foregroundStyle(titleInk)
    }

    /// The Mac's archived look (`SidebarStyle.archivedAlpha`, archiving-DESIGN.md rule 3): its
    /// glyphs at this opacity, its title in the secondary ink.
    static let archivedOpacity = 0.45
    /// The pin mark of a workspace pinned inside its group, as the Mac's row leads with it
    /// (`WorkspaceRowView+LeadingPin`).
    static let pinInGroupSymbol = "pin.fill"

    /// The gutter mark's, icon's, pin's and status line's opacity: dimmed when archived.
    private var glyphOpacity: Double { workspace.isArchived ? Self.archivedOpacity : 1 }

    /// The title's ink: tertiary on an offline Mac, secondary when archived (the Mac drops an
    /// archived title to its detail ink, with no opacity of its own).
    private var titleInk: CmuxMobileColorToken {
        status == .offline ? theme.colors.label3 : workspace.isArchived ? theme.colors.label2 : theme.colors.label
    }

    /// The Mac's workspace icon as text: an SF Symbol the phone draws, else an emoji.
    private var iconText: Text? {
        guard let icon = workspace.icon, !icon.isEmpty else { return nil }
        if WorkspaceSwatch.isSymbol(icon) {
            return Text(Image(systemName: icon)).font(theme.type.rowTitle).foregroundStyle(theme.colors.label2.color.opacity(glyphOpacity))
        }
        return WorkspaceIcon.emoji(icon) != nil ? Text(verbatim: icon).font(theme.type.rowTitle) : nil
    }

    /// What leads the name at accessibility sizes: the pin of a workspace pinned in its group,
    /// then the workspace's icon.
    private var leadingText: Text? {
        guard workspace.isPinnedInGroup else { return iconText }
        let pin = Text(Image(systemName: Self.pinInGroupSymbol)).font(theme.type.meta)
            .foregroundStyle(theme.colors.label2.color.opacity(glyphOpacity))
        guard let icon = iconText else { return pin }
        return Text("\(pin)\u{00A0}\(icon)")
    }

    /// Where a name may wrap (Unicode line breaking, UAX #14): at spaces, and after a hyphen that a
    /// letter follows ("cmux-next-ios": "cmux-", "next-", "ios"). Each piece must fit on a line whole.
    static func wrapWords(_ title: String) -> [String] {
        var words: [String] = []
        for word in title.split(whereSeparator: \.isWhitespace) {
            let characters = Array(word)
            var piece = ""
            for (index, character) in characters.enumerated() {
                piece.append(character)
                if character == "-", piece.count > 1, index + 1 < characters.count, characters[index + 1].isLetter {
                    words.append(piece)
                    piece = ""
                }
            }
            if !piece.isEmpty { words.append(piece) }
        }
        return words
    }

    private var name: some View {
        HStack(spacing: 5) {
            // Pinned inside its group on the Mac: the row leads with its pin, as the Mac's does.
            if workspace.isPinnedInGroup {
                Image(systemName: Self.pinInGroupSymbol).font(theme.type.meta).foregroundStyle(theme.colors.label2)
                    .opacity(glyphOpacity)
                    .accessibilityIdentifier("workspace.pinned-in-group")
                    .transition(.opacity.combined(with: .scale(scale: 0.6)))
            }
            // The Mac's workspace icon: an SF Symbol the phone draws, else an emoji.
            if let icon = workspace.icon, !icon.isEmpty {
                if WorkspaceSwatch.isSymbol(icon) {
                    Image(systemName: icon).font(theme.type.rowTitle).foregroundStyle(theme.colors.label2)
                        .opacity(glyphOpacity)
                        .accessibilityIdentifier("workspace.icon")
                } else if WorkspaceIcon.emoji(icon) != nil {
                    Text(icon).font(theme.type.rowTitle).opacity(glyphOpacity).accessibilityIdentifier("workspace.icon")
                }
            }
            Text(workspace.title)
                .font(theme.type.rowTitle.weight(.semibold))
                .foregroundStyle(titleInk)
                .accessibilityIdentifier(workspace.isArchived ? "workspace.archived" : "workspace.title")
        }
        .animation(theme.motion.smooth.animation.unlessReduceMotion, value: workspace.isPinnedInGroup)
    }

    /// Only a real activity time: none for a live workspace with no activity
    /// seen since the phone connected.
    @ViewBuilder private var time: some View {
        if workspace.hasActivityTime {
            Text(RelativeStamp(now: SurfaceMinuteClock.workspaces.now).string(for: workspace.lastActivityAt))
                .font(theme.type.meta)
                .monospacedDigit()
                .foregroundStyle(status == .needsYou ? theme.colors.label : theme.colors.label2)
                .opacity(glyphOpacity)
                .fixedSize()
        }
    }

    @ViewBuilder private var mark: some View {
        switch status {
        case .needsYou:
            Circle().fill(theme.colors.warning.color).frame(width: needsYouDisc, height: needsYouDisc)
                .accessibilityIdentifier("workspace.needs-you")
        case .working, .creating:
            CmuxSpinner(role: .thinking).controlSize(.mini)
                .accessibilityIdentifier(status == .working ? "workspace.working" : "workspace.creating")
        case .done:
            Circle().fill(theme.colors.label.color).frame(width: doneDisc, height: doneDisc)
                .accessibilityIdentifier("workspace.done")
        case .idle, .offline:
            // The Mac's workspace color, when it has one.
            if let color = WorkspaceSwatch.color(stored: workspace.colorHex) {
                RoundedRectangle(cornerRadius: 2).fill(color).frame(width: doneDisc / 2, height: doneDisc * 2)
                    .accessibilityIdentifier("workspace.color")
            } else {
                Color.clear.frame(width: doneDisc, height: doneDisc)
            }
        }
    }

    private var spoken: String {
        Self.spoken(workspace, status: status, macName: macName, now: SurfaceMinuteClock.workspaces.now)
    }
}

/// A text that wraps only between words, for a `ViewThatFits` choice: its ideal width is its widest
/// word's (a hidden copy of each word sets it), not its one-line width, so a layout holding it fits
/// only where every word fits on a line and the line breaker never has to split one (T40).
struct WholeWordsText: View {
    let text: Text
    let words: [Text]
    let lines: Int

    init(_ text: Text, words: [Text], lines: Int) {
        self.text = text
        self.words = words
        self.lines = lines
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            // visible-only: one row's name, a handful of words, all of which set its width.
            ForEach(words.indices, id: \.self) { index in
                words[index].lineLimit(1).fixedSize().hidden()
            }
            text.lineLimit(lines)
                .frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Line 2 of a row: "**Claude is asking permission** · Refactor transport layer"
/// (or "has a question"; "is waiting" for a terminal agent),
/// "Codex is working · Fix pricing page" (shimmering), "**Done** · Claude:
/// Audit runner labels", else the branch or directory.
struct StatusLine: View {
    private static let done = String(localized: "mobile.workspaces.done", defaultValue: "Done", bundle: .module)

    let workspace: Workspace
    let status: WorkspaceStatus
    var macName: String?

    var body: some View {
        Group {
            switch status {
            case .needsYou:
                if let task { Text("\(emphasis(waiting)) · \(task)") } else { emphasis(waiting) }
            case .working:
                // One text under the shimmer, so it truncates as one line.
                ShimmerText(text: [working, task].compactMap(\.self).joined(separator: " · "))
            case .done:
                if let task { Text("\(emphasis(Self.done)) · \(agentName ?? "Agent"): \(task)") } else { emphasis(Self.done) }
            case .creating:
                Text(workspace.directory.isEmpty ? "Creating…" : Self.directoryName(workspace.directory))
            case .idle, .offline:
                Text(Self.place(workspace, macName: macName))
            }
        }
        .font(theme.type.rowSubtitle)
        .foregroundStyle(theme.colors.label2)
        .contentTransition(.opacity)
    }

    private var tab: WorkspaceTab? { workspace.agentTab(for: status) }
    private var agentName: String? { tab?.agentName }
    private var task: String? { tab?.task }
    private var waiting: String { tab?.waitingPhrase ?? "Needs you" }
    private var working: String { agentName.map { "\($0) is working" } ?? "Working" }

    private func emphasis(_ word: String) -> Text {
        Text(word).foregroundStyle(theme.colors.label).fontWeight(.semibold)
    }

    /// "Home" for the home directory, as the New Workspace menu says.
    static func directoryName(_ directory: String) -> String {
        directory == "~" ? "Home" : directory
    }

    static func place(_ workspace: Workspace, macName: String?) -> String {
        let place = workspace.branch ?? (workspace.directory.isEmpty ? nil : directoryName(workspace.directory))
        return [place, macName].compactMap(\.self).joined(separator: " · ")
    }

    /// Whether the line has no words: only an idle or offline row can, when
    /// it has no branch, no folder and no Mac to name.
    static func isBlank(_ workspace: Workspace, status: WorkspaceStatus, macName: String?) -> Bool {
        switch status {
        case .idle, .offline: place(workspace, macName: macName).isEmpty
        case .needsYou, .working, .done, .creating: false
        }
    }

    /// The same line for VoiceOver.
    static func words(_ workspace: Workspace, status: WorkspaceStatus, macName: String?) -> [String] {
        let tab = workspace.agentTab(for: status)
        switch status {
        case .needsYou: return [tab?.waitingPhrase ?? "Needs you", tab?.task].compactMap(\.self)
        case .working: return [tab.map { "\($0.agentName) is working" } ?? "Working", tab?.task].compactMap(\.self)
        case .done: return [done, tab.map { "\($0.agentName)" }, tab?.task].compactMap(\.self)
        case .creating: return ["Creating"]
        case .idle:
            let idle = String(localized: "mobile.workspaces.idle", defaultValue: "idle", bundle: .module)
            return [idle, place(workspace, macName: macName)].filter { !$0.isEmpty }
        case .offline: return ["offline", place(workspace, macName: nil)].filter { !$0.isEmpty }
        }
    }
}

/// SPEC 4.5's shimmer for a row's "is working" line: `label2` at rest (never
/// fainter than the rest of line 2), a `label` highlight sweeping across.
/// Static `label2` with Reduce Motion. The sweep is a Core Animation
/// animation that runs on the render server: no per-frame body, layout or
/// main-thread work while rows shimmer (it was a `TimelineView(.animation)`
/// with a `GeometryReader` mask, a body per working row per frame).
struct ShimmerText: View {
    let text: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Text(text)
            .foregroundStyle(theme.colors.label2)
            .overlay {
                if !reduceMotion {
                    ShimmerHighlight(text: text)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}

/// The highlight over a `ShimmerText`: the same text in `label`, seen through
/// a gradient band that sweeps leading to trailing every 1.6 s, every row in
/// step (the phase comes from the clock, as the old timeline's did).
private struct ShimmerHighlight: UIViewRepresentable {
    let text: String

    func makeUIView(context: Context) -> ShimmerHighlightView { ShimmerHighlightView() }

    func updateUIView(_ view: ShimmerHighlightView, context: Context) {
        let environment = context.environment
        // The row's line 2 font (`theme.type.rowSubtitle`, `.subheadline`) at the row's Dynamic Type size.
        let traits = UITraitCollection { traits in
            traits.preferredContentSizeCategory = UIContentSizeCategory(environment.dynamicTypeSize)
            traits.legibilityWeight = environment.legibilityWeight == .bold ? .bold : .regular
        }
        view.configure(text: text, font: UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: traits),
                       lines: environment.lineLimit ?? 0)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ShimmerHighlightView, context: Context) -> CGSize? {
        // An overlay: exactly the text's frame.
        CGSize(width: proposal.width ?? 0, height: proposal.height ?? 0)
    }
}

final class ShimmerHighlightView: UIView {
    private let label = UILabel()
    private let band = CAGradientLayer()
    private var sweptSize: CGSize = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        label.textColor = theme.colors.label.uiColor
        label.lineBreakMode = .byTruncatingTail
        label.textAlignment = .natural
        addSubview(label)
        band.colors = [UIColor.clear.cgColor, UIColor.white.cgColor, UIColor.clear.cgColor]
        band.startPoint = CGPoint(x: 0, y: 0.5)
        band.endPoint = CGPoint(x: 1, y: 0.5)
        band.anchorPoint = .zero
        label.layer.mask = band
        // The system drops layer animations while the app is in the background.
        NotificationCenter.default.addObserver(self, selector: #selector(restartSweep),
                                               name: UIApplication.willEnterForegroundNotification, object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(text: String, font: UIFont, lines: Int) {
        if label.text != text { label.text = text }
        if label.font != font { label.font = font }
        if label.numberOfLines != lines { label.numberOfLines = lines }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = bounds
        if bounds.size != sweptSize { startSweep() }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { startSweep() }
    }

    @objc private func restartSweep() { startSweep() }

    private func startSweep() {
        let width = bounds.width
        guard width > 0, window != nil else { return }
        sweptSize = bounds.size
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        band.bounds = CGRect(x: 0, y: 0, width: max(width * 0.4, 30), height: bounds.height)
        band.position = CGPoint(x: -width * 0.4, y: 0)
        CATransaction.commit()
        // motion: allow the sweep is the shimmer itself; Reduce Motion never mounts it (ShimmerText).
        let sweep = CABasicAnimation(keyPath: "position.x")
        sweep.fromValue = -width * 0.4
        sweep.toValue = width
        sweep.duration = 1.6
        sweep.repeatCount = .infinity
        sweep.isRemovedOnCompletion = false
        // Every row's band at the same place: the phase from the clock.
        sweep.timeOffset = Date().timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.6)
        band.add(sweep, forKey: "sweep")
    }
}

/// No Mac in this team. Pairing is account based: a Mac signed in to the
/// same account, with iPhone connections allowed, appears by itself, and the
/// phone moves to its team when it comes online. Says which team the phone
/// shows, and offers the team where one of the account's Macs already is.
struct ConnectMacEmptyState: View {
    let email: String?
    /// The team shown, when the account has several.
    let teamName: String?
    /// Another team with one of the account's Macs.
    let elsewhere: (team: Team, mac: MacDevice)?
    let switchTeam: ((String) -> Void)?
    let noMacsForAccount: Bool
    let openAccount: (() -> Void)?

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                Image(systemName: "desktopcomputer")
                    .font(.system(size: 28))
                    .foregroundStyle(theme.colors.label)
                    .accessibilityHidden(true)
                Text("Connect your Mac")
                    .font(theme.type.emptyTitle)
                    .foregroundStyle(theme.colors.label)
                    .padding(.top, 16)
                    .padding(.bottom, 20)
                if let teamName {
                    Text("No Macs in \(teamName).")
                        .font(theme.type.rowSubtitle)
                        .foregroundStyle(theme.colors.label2)
                        .multilineTextAlignment(.center)
                        .padding(.top, -8)
                        .padding(.bottom, 20)
                        .accessibilityIdentifier("workspaces.connect-mac.team")
                }
                if let elsewhere, let switchTeam {
                    VStack(spacing: 12) {
                        Text("\(elsewhere.mac.name) is in \(elsewhere.team.name).")
                            .font(theme.type.body)
                            .foregroundStyle(theme.colors.label)
                            .multilineTextAlignment(.center)
                        PrimaryCapsule("Switch to \(elsewhere.team.name)") { switchTeam(elsewhere.team.id) }
                            .accessibilityIdentifier("workspaces.connect-mac.switch")
                    }
                    .padding(.bottom, 28)
                }
                ConnectMacSteps(email: email, onlineMac: nil, noMacsForAccount: noMacsForAccount, openAccount: openAccount)
            }
            .padding(.horizontal, theme.metrics.sideMargin)
            .frame(maxWidth: .infinity)
            .containerRelativeFrame(.vertical) { height, _ in height * 0.8 }
        }
        .accessibilityIdentifier("workspaces.connect-mac")
    }
}

/// One machine New Agent Chat on… can start on, and the places there (its workspace folders).
/// This Mac's acpmux only: the phone's link reaches its paired Mac's acpmux, not a peer's or a
/// Cloud machine's behind it (a route the link doesn't carry yet, not a rule).
struct NewAgentChatDestination: Equatable, Identifiable {
    var mac: MacDevice
    var folders: [String]
    var id: String { mac.id }

    /// Every Mac the phone can create on whose agents are set up, with at least one folder.
    @MainActor
    static func all(_ creator: WorkspaceCreator) -> [NewAgentChatDestination] {
        creator.availableMacs.compactMap { mac in
            guard creator.options(on: mac.id).agents.contains("") else { return nil }
            let folders = creator.recentDirectories(on: mac.id)
            return folders.isEmpty ? nil : NewAgentChatDestination(mac: mac, folders: folders)
        }
    }
}

#if DEBUG
/// DEBUG launch arguments that act once per launch.
@MainActor
final class DebugLaunch {
    static var openedCompose = false
}
#endif

#endif
