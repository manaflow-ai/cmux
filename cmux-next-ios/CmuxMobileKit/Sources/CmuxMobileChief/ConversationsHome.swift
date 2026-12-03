#if os(iOS)
import CmuxChiefList
import CmuxConversationCore
import CmuxMobileAgentChat
import CmuxMobileDesign
import CmuxMobileModel
import CmuxSpinner
import SwiftUI
import UIKit

private let theme = CmuxMobileTheme.standard

/// Home (user direction 2026-10-21: "Home should be exact information parity
/// with macOS"): the Mac's Home list, the rows its conversation owner derives
/// (`home-inbox`, ``MacHomeFeed``) drawn as the Mac's Home sidebar draws them
/// (`HomeSidebarModel`): the pinned grid in the owner's pin order, then every
/// other conversation newest first, each with its avatar, name, where a Chief
/// runs, preview, time, unread dot and typing. The Cloud Chief (the account's
/// Chief, which the Mac lists as its Main Chief tagged "Main · Cloud") is a row
/// placed by its newest message; its pin is the Cloud inbox's, which the phone
/// does not read, so it never takes a tile.
/// The header has search (the pull-down drawer) and compose; the Mac's Unread
/// toggle is left out (user direction 2026-11-13: redundant with the unread dots). Agent chats live in their workspaces, as on the Mac.
/// The list shows one Mac's Home, the focused Mac's; the Mac menu picks it.
public struct ConversationsHome<Leading: ToolbarContent>: View {
    let store: AppStore
    /// The Cloud Chief (the default once it answers) and the Mac Chief.
    let sources: ChiefSources
    let feed: MacHomeFeed
    let leading: Leading
    let open: (HomeConversationRoute) -> Void
    /// The Mac filter, shared with Workspaces (remembered per team): here it picks whose Home shows.
    let macFilter: MacFilter
    /// Live: choosing a Mac links it and moves the Mac Chief and Home to it.
    let selectMac: ((String) -> Void)?
    let reconnect: ((String) async -> Void)?
    /// New Message's "Invite … to <team>": invites the email to the active team.
    let inviteToTeam: ((String) -> Void)?
    @State private var macText = MacFilterMemo()
    /// The filtered list, built once per change of the rows or the search.
    @State private var listMemo = MacHomeList.Memo()
    /// The rows' values, built once per change (only the rows that changed are built again).
    @State private var rowItems = HomeListItems()
    /// The rows on the shared ``PagedList``: a windowed model (MEM-CAP) over a source of the rows.
    @State private var rowsList = HomeRowsList()
    @State private var query = ""
    /// The connection toast's height: the rows reach under the bars, so the header leaves this room
    /// at the top for it, as the old List's inset did.
    @State private var bannerHeight: CGFloat = 0
    @State private var homeRetries = 0
    /// The New Chief name prompt is up.
    @State private var namingChief = false
    @State private var newChiefName = ""
    /// Delete Conversation from List and Show Hidden Conversations (this account, this phone).
    @State private var hiddenRows = HomeHiddenConversations.shared
    /// Delete Conversation…'s question is up for this row.
    @State private var deleting: MacHomeRow?

    /// `open` pushes a conversation New Message opened onto Home's stack.
    public init(store: AppStore, sources: ChiefSources = .shared, feed: MacHomeFeed = .shared, macFilter: MacFilter = MacFilter(),
                reconnect: ((String) async -> Void)? = nil,
                selectMac: ((String) -> Void)? = nil,
                inviteToTeam: ((String) -> Void)? = nil,
                open: @escaping (HomeConversationRoute) -> Void,
                @ToolbarContentBuilder leading: () -> Leading) {
        self.store = store
        self.sources = sources
        self.feed = feed
        self.macFilter = macFilter
        self.selectMac = selectMac
        self.reconnect = reconnect
        self.inviteToTeam = inviteToTeam
        self.open = open
        self.leading = leading()
    }

    /// The listed Macs (every cmux build as its own Mac: ``MacRoster``).
    private var macs: [MacDevice] { macText.roster(store.activeTeam).visible }

    private var labels: HomeMacLabels {
        HomeMacLabels(macs: macs, scope: macFilter.scope(in: store.activeTeam),
                             accountMacs: MacRoster.accountMacs(store.teams))
    }

    /// The default Chief: compose, New Message and the first pin.
    private var session: ChiefSession { sources.primary }

    /// The Mac whose Home shows: the one its rows came from, else the Mac Chief's.
    private var homeMacID: String? { feed.macID ?? sources.mac.macID }

    /// Home's list is not live (``connectionStatus``): the read failed or the Mac is offline,
    /// and for as long as a retry runs.
    private var showsHomeProblem: Bool { connectionStatus != nil }

    private var homeIsOffline: Bool {
        guard store.tracksMacData, let homeMacID else { return false }
        return store.macConnection[homeMacID] != .connected && store.macConnection[homeMacID] != .connecting
    }

    /// What Home says while its list is not live (``HomeConnectionStatus``): Workspaces' subtitle
    /// over the kept rows, or its empty state when none are kept.
    private var connectionStatus: HomeConnectionStatus? {
        let mac = homeMacID.flatMap { id in store.activeTeam?.macs.first { $0.id == id } }
        return HomeConnectionStatus.make(linkDown: homeIsOffline, macOnline: mac?.isOnline, failed: feed.problem != nil,
                                         retrying: homeRetries > 0, macName: macTag)
    }

    /// Rows show in the list (the kept ones a Delete Conversation from List did not hide).
    private var keptRowsShow: Bool { !hiddenRows.visible(feed.rows ?? []).isEmpty }

    /// The connection toast over kept rows, the states Workspaces' toast uses (``ConnectionBannerState``).
    private var homeBanner: ConnectionBannerState? {
        guard let status = connectionStatus, keptRowsShow else { return nil }
        let mac = macTag ?? String(localized: "your Mac")
        if status.isRetrying { return .reconnecting(to: mac, identity: homeMacID) }
        switch status.kind {
        case .macOffline: return .macOffline(mac, identity: homeMacID)
        case .unreachable: return ConnectionBannerState.connectionFailed.identified(homeMacID)
        case .failed: return .refreshFailed(identity: homeMacID)
        case .connecting: return .connecting(to: mac, identity: homeMacID)
        }
    }

    /// Workspaces' empty state stands in for the list (nothing kept to show, no search or filter).
    private func showsProblemEmptyState(searching: Bool) -> Bool {
        connectionStatus != nil && !keptRowsShow && !searching
    }

    /// The status the arrival retry last ran for: returning to Home in the same state (from a
    /// kept conversation, say) does not dial again; the Mac's link reconnects on its own.
    @State private var autoRetriedFor: String?

    /// A pull to refresh runs: its wheel shows the read, so the bottom "Updating…" note waits.
    @State private var pulling = false

    /// Retry (the empty state's, or arriving at Home while it is not live). The status stays
    /// "Updating…" until the retry answers: reconnecting clears the offline state first.
    private func retryHome() async {
        guard homeRetries == 0 else { return }
        homeRetries += 1
        defer { homeRetries -= 1 }
        await HomeRetryAction(feed: feed, reconnect: reconnect).retry(macID: homeMacID, reconnectNeeded: homeIsOffline)
    }

    /// Pull to refresh (Workspaces' own, ``cmuxMobileListPullToRefresh``; the user, 2026-11-23:
    /// "the Chiefs list should have swipe to refresh just like the Workspaces list does"): dials
    /// the Mac again when its link is down, then reads the list again; the wheel turns until the
    /// read answers.
    private func pullToRefresh() async {
        pulling = true
        defer { pulling = false }
        #if DEBUG
        // The list rig's mock refresh (`CMUX_MOBILE_LIST_REFRESH_SECONDS`), as Workspaces' rig has.
        if let seconds = ListStressSettings.shared.refreshSeconds {
            try? await Task.sleep(for: .seconds(seconds))
            return
        }
        #endif
        await retryHome()
    }

    /// Under a Chief's name: where it runs ("Cloud", or the Mac's name), as the Mac's list tags each Chief.
    private var macTag: String? {
        labels.chiefDetail(place: .mac, macID: homeMacID, macName: sources.mac.macName)
    }

    /// The Mac's list as its sidebar lays it out, under the search.
    /// Keyed on the rows' revisions, so a pass compares no rows and one row's change patches one
    /// row (the change's indices are the feed's rows: only while no row is hidden).
    private var list: MacHomeList {
        listMemo.list(hiddenRows.visible(feed.rows ?? []), query: query, unreadOnly: false,
                      version: .init(rows: feed.rowsRevision, hidden: hiddenRows.revision),
                      change: hiddenRows.hidden.isEmpty ? feed.lastChange : nil)
    }

    /// The rows Delete Conversation from List hid that no newer message brought back.
    private var hiddenCount: Int { hiddenRows.hiddenCount(in: feed.rows ?? []) }

    /// Delete Conversation from List, for a row's menu: asks first, as the Mac does.
    private func askToDelete(_ id: String) {
        deleting = feed.rows?.first { $0.id == id }
    }

    /// The Cloud Chief (the Mac lists it as its Main Chief, "Main · Cloud", among the rows by its
    /// newest message), while it answers and passes the filters.
    private var showsCloudChief: Bool {
        guard sources.isCloudReady else { return false }
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return needle.isEmpty || primaryName.localizedStandardContains(needle) || sources.cloud.preview.localizedStandardContains(needle)
    }

    /// Before the Mac's list arrives (no Mac yet, or it is connecting), its Chief stays reachable.
    private var fallbackMacChief: ChiefSession? {
        guard feed.rows == nil, query.isEmpty else { return nil }
        let mac = sources.mac
        let holds = mac.unreadCount > 0 || mac.openQuestion != nil
        guard mac.macName != nil || holds || !sources.isCloudReady else { return nil }
        return mac
    }

    /// The Mac Chief's own conversation: the one its session holds, else the one the Mac's
    /// list names (before the session has found it).
    private func isMacChief(_ row: MacHomeRow) -> Bool {
        row.id == sources.mac.conversationID || (sources.mac.conversationID == nil && row.id == feed.macChiefID)
    }

    /// Where a row of the Mac's list goes: the Mac Chief's own conversation is the Mac Chief.
    private func route(_ row: MacHomeRow) -> HomeConversationRoute {
        if isMacChief(row) { return .chief(.mac) }
        return .mac(MacConversationRoute(conversationID: row.id, chief: row.chief, title: row.title))
    }

    /// A row's avatar text: the Mac Chief's own avatar for its conversation, else the name's initials.
    private func avatarText(_ row: MacHomeRow) -> String {
        if isMacChief(row) { return sources.mac.avatar }
        return homeInitials(row.title)
    }

    /// Every Chief this Home lists, through the Mac's own rule (``HomeChiefs``, CmuxChiefList): the
    /// Mac's Chief rows and every Cloud Chief, which one is Main and where each runs.
    private var chiefs: HomeChiefs {
        // Every row, as the Mac's roster reads its store's rows: hiding a row here never moves Main.
        let names = sources.serverNames
        return HomeChiefs(macRows: feed.rows, macChief: sources.mac.conversationID ?? feed.macChiefID,
                          cloud: sources.isCloudReady ? sources.cloudChiefs : [], open: sources.cloudChief,
                          serverName: { names[$0] })
    }

    /// The tag after a row's name, as the Mac's list draws it (`HomeChiefRoster.tag`, the same
    /// ``ChiefList`` rule): "Main" for the main Chief, then where a Chief runs.
    private func tag(_ row: MacHomeRow, chiefs: HomeChiefs) -> String? {
        guard row.kind == .chief else { return nil }
        return chiefs.tag(for: row.id, macName: macTag)
    }

    /// The account's other Cloud Chiefs, each a row as the Mac lists every cloud Chief (before, the
    /// phone listed only the open one): those with a conversation that match the search.
    private var otherCloudChiefs: [CloudChief] {
        guard sources.isCloudReady else { return [] }
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let macRows = Set((feed.rows ?? []).map(\.id))
        return sources.cloudChiefs.filter { chief in
            chief.id != sources.cloudChief?.id && chief.mainConversation.map { !macRows.contains($0) } == true
                && (needle.isEmpty || ChiefPickerItems.name(chief).localizedStandardContains(needle))
        }
    }

    /// The pinned grid holds at most this many tiles (MEM-CAP: the grid is not paged); pins past it
    /// list as rows at the top of the paged rows.
    static var pinnedTileCap: Int { 60 }

    /// Home's rows in the Mac's order, with the Cloud Chief (and, before the list arrives, the Mac
    /// Chief) placed among the unpinned rows by its newest message, as the Mac merges its owners.
    private func items(_ list: MacHomeList, chiefs: HomeChiefs, stamp: MessagesStamp) -> [HomeListItem] {
        let context = HomeListItems.RowContext(chiefs: chiefs, macTag: macTag, macChiefConversation: sources.mac.conversationID,
                                               macChiefListID: feed.macChiefID, macAvatar: sources.mac.avatar,
                                               day: Calendar.current.startOfDay(for: MinuteClock.shared.now))
        var extras = HomeListItems.Extras()
        if let mac = fallbackMacChief {
            extras.macChief = sessionItem(mac, kind: .macChief, name: String(localized: "Chief"),
                                          tag: chiefs.tag(for: mac.conversationID ?? feed.macChiefID, macName: macTag) ?? macTag,
                                          stamp: stamp)
            extras.macChiefAt = mac.lastMessage?.sentAt ?? .distantPast
        }
        if showsCloudChief {
            extras.cloud = sessionItem(sources.cloud, kind: .cloud, name: primaryName,
                                       tag: chiefs.tag(for: sources.cloudChief?.mainConversation, macName: macTag) ?? String(localized: "Cloud"),
                                       stamp: stamp)
            extras.cloudAt = sources.cloud.lastMessage?.sentAt ?? .distantPast
        }
        extras.otherClouds = otherCloudChiefs.map { chief in
            let name = ChiefPickerItems.name(chief)
            return HomeListItem(id: "cloud-chief.\(chief.id)", kind: .otherCloud, title: name,
                                subtitle: chiefs.tag(for: chief.mainConversation, macName: macTag),
                                avatar: homeInitials(name), chief: chief.id, conversation: chief.mainConversation)
        }
        return rowItems.items(rowsBelowGrid(list), listRevision: listMemo.revision, context: context, extras: extras)
    }

    /// The rows under the grid: pins past the grid's cap first, then the rest.
    private func rowsBelowGrid(_ list: MacHomeList) -> MacHomeList {
        guard list.pinned.count > Self.pinnedTileCap else { return list }
        var rows = list
        rows.overflowPins(beyond: Self.pinnedTileCap)
        return rows
    }

    /// A Chief the phone holds itself (the Cloud Chief, or the Mac Chief before the list arrives) as a row.
    private func sessionItem(_ chief: ChiefSession, kind: HomeListItem.Kind, name: String, tag: String?,
                             stamp: MessagesStamp) -> HomeListItem {
        HomeListItem(id: kind == .cloud ? "cloud-chief" : "mac-chief", kind: kind, title: name, subtitle: tag,
                     preview: plainPreview(chief.preview), stamp: chief.lastMessage.map { stamp.string(for: $0.sentAt) } ?? "",
                     isUnread: chief.unreadCount > 0, isMuted: chief.isMuted, needsYou: chief.needsYou,
                     isTyping: chief.isWorking, avatar: chief.avatar, hasConversation: chief.conversationID != nil)
    }

    public var body: some View {
        let stamp = MessagesStamp()
        let list = list
        let chiefs = chiefs
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let searching = !trimmedQuery.isEmpty
        let tiles = pinnedTiles(list, chiefs: chiefs)
        let rows = items(list, chiefs: chiefs, stamp: stamp)
        let model = rowsList.model(for: HomeRowsList.Key(macID: homeMacID, query: searching ? trimmedQuery : "", macListIn: feed.rows != nil), items: rows)
        let footer = footerContent(searching: searching, hasTiles: !tiles.isEmpty, hasRows: !rows.isEmpty)
        homeList(model, tiles: tiles, searching: searching, footer: footer)
        // Each change of the rows is told to the list (in place, a slide in at the top, or the pill).
        .onChange(of: rowItems.revision) { rowsList.publish(rows) }
        .background(theme.colors.bg.color.ignoresSafeArea())
        // Kept rows show while the Mac's list loads: say they are being updated, over the
        // list (no row moves when it goes).
        .overlay(alignment: .bottom) {
            // The wheel at the top says it while a pull refreshes: no second note at the bottom.
            if listNote(searching: searching) == .updating, !pulling {
                HStack(spacing: 6) {
                    CmuxSpinner().controlSize(.small)
                    Text("Updating…")
                        .font(.footnote)
                        .foregroundStyle(theme.colors.label2.color)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.regularMaterial, in: .capsule)
                .padding(.bottom, 8)
                .allowsHitTesting(false)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("home.note.updating")
            }
        }
        // Arriving at Home while its list is not live dials the Mac again (Workspaces dials a
        // failed Mac again on a choice); the Mac's link also reconnects on its own.
        .task(id: homeMacID) {
            guard let status = connectionStatus, status.empty?.canRetry != false, homeRetries == 0 else { return }
            let key = "\(homeMacID ?? "")|\(status.kind)"
            guard autoRetriedFor != key else { return }
            autoRetriedFor = key
            await retryHome()
        }
        .onChange(of: connectionStatus == nil) { _, live in
            if live { autoRetriedFor = nil }
        }
        // Kept rows while the Mac is not live: Workspaces' connection toast over them (the user,
        // 2026-11-13: "reuse the toast strategy"). It takes its own room and covers no row; a
        // swipe hides it. With nothing kept, the empty state says it instead.
        .cmuxMobileBanner(homeBanner, retry: { Task { await retryHome() } }, height: $bannerHeight)
        .onChange(of: connectionStatus?.kind, initial: true) { old, kind in
            // VoiceOver hears that Home is not live when it stops being live (also on arriving
            // with the Mac already away), not on each retry.
            // (The toast over kept rows announces itself.)
            guard old == nil || old == kind, let status = connectionStatus, !status.isRetrying, !keptRowsShow,
                  let title = status.empty?.title else { return }
            AccessibilityNotification.Announcement(title).post()
        }
        // The Mac's search field, as the native drawer revealed by a pull-down.
        .cmuxMobilePullDownSearch(text: $query)
        // No visible title (user feedback): the grid sits right under the
        // toolbar. The title still names the screen for VoiceOver and the back menu.
        .navigationTitle("Home")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(removing: .title)
        .toolbar {
            leading
            ToolbarItemGroup(placement: .topBarTrailing) {
                if macs.count > 1 { macMenu }
                // Compose is the Mac's New Message (user direction 2026-11-11), as
                // Messages' New Message sheet: To: with the Chiefs and the team.
                Button("New Message", systemImage: "square.and.pencil") {
                    newMessage().present()
                }
                .accessibilityIdentifier("home.compose")
            }
        }
        .navigationDestination(for: ChiefRoute.self) { route in
            let chief = sources.session(for: route.place)
            ChiefConversationScreen(session: chief, compose: chiefComposer(chief), focusesComposer: route.focusesComposer)
        }
        .navigationDestination(for: CloudConversationRoute.self) { route in
            if let session = sources.cloudConversation(route) {
                ChiefConversationScreen(session: session, options: route.chief == nil ? .people(route.title) : .chief)
            } else {
                ContentUnavailableView(String(localized: "Sign in to see this conversation."), systemImage: "cloud")
            }
        }
        .navigationDestination(for: MacConversationRoute.self) { route in
            MacConversationScreen(route: route, feed: feed, macID: homeMacID, reconnect: reconnect)
        }
        // The Home Mac's list as this phone last read it, until the Mac answers (a launch, or
        // the Mac Chief's Mac known before Home's channel opens).
        .onChange(of: homeMacID, initial: true) { _, macID in
            if let macID { feed.showKeptRows(of: macID) }
        }
        // This account's hidden conversations (a sign-in as someone else reads theirs).
        .onChange(of: sources.activeUserID, initial: true) { _, account in hiddenRows.use(account: account) }
        .confirmationDialog(String(localized: "Are you sure you want to delete this conversation?"),
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { row in
            Button(String(localized: "Delete"), role: .destructive) {
                theme.haptics.selection()
                withAnimation(theme.motion.smooth.animation.unlessReduceMotion) { hiddenRows.hide(row) }
            }
            .accessibilityIdentifier("home.delete.confirm")
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: { _ in
            Text("It leaves your Home list on this iPhone. A new message brings it back, and Show Hidden Conversations lists it again.")
        }
        // Back on Home: read the Cloud Chiefs again (one may be archived or deleted elsewhere), and the Mac's list.
        .task {
            sources.recheck()
            feed.refresh()
            // After Home's first frames: New Message's views, so the compose tap only presents.
            await Task.yield()
            HomeNewMessage.prewarm()
        }
        // The system's own alert look (blue Create, white text): Home's neutral tint made the
        // prominent button's text dark.
        .background {
            Color.clear
                .alert("New Chief", isPresented: $namingChief) {
                    TextField("Name", text: $newChiefName)
                        // Names and prompts are code-like: no autocorrect, no capitals (full verify D5).
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .accessibilityIdentifier("home.chief.newName")
                    Button("Cancel", role: .cancel) {}
                    Button("Create") {
                        let name = newChiefName
                        Task { await sources.createChief(named: name) }
                    }
                    .accessibilityIdentifier("home.chief.newCreate")
                    .keyboardShortcut(.defaultAction)
                } message: {
                    Text("A new Cloud Chief with its own conversation and memory.")
                }
                .tint(nil)
        }
        // A retry's outcome (the rows in, or the note back) settles in place instead of jumping.
        .animation(theme.motion.smooth.animation.unlessReduceMotion, value: showsHomeProblem)
    }

    /// Home's list on the shared ``PagedList`` (verify/paged-list.md): the pinned grid and the Cloud
    /// Chief's status above the rows (the list's header, so a Chief that posts slides in under them),
    /// the rows a page at a time with at most ``HomeRowsList/window`` in memory, and the notes, Show
    /// Hidden and the empty state below them (the list's footer). A row whose value changed is redrawn
    /// in place; nothing animates the whole list (HOME-8, HOME-10).
    private func homeList(_ model: PagedListModel<HomeListItem>, tiles: [HomeTile], searching: Bool,
                          footer: [HomeFooterPart]) -> some View {
        var list = PagedList(model) { item in
            homeRow(item)
        } empty: {
            EmptyView()
        }
        // Trailing only, as Workspaces' rows: a rightward swipe belongs to the team drawer, and
        // while these are open it closes them instead; a full swipe runs none, as on base.
        .pagedSwipeActions(allowsFullSwipe: false) { item in swipeActions(item) }
        // Swipe down to refresh, as the Workspaces list (the user, 2026-11-23).
        .pagedRefresh { await pullToRefresh() }
        .pagedIdentifier("home.list")
        .pagedProbe(listProbe)
        if hasHeader(tiles: tiles, searching: searching) {
            // Its id is everything the header draws, so a window move or a page landing neither draws
            // nor measures it again (I9-4); any change of what it shows makes a new id.
            list = list.pagedHeader(id: headerInput(tiles: tiles, searching: searching)) { header(tiles: tiles, searching: searching) }
        }
        if !footer.isEmpty {
            list = list.pagedFooter(id: footer) { footerView(footer) }
        }
        // A Chief that posts while the reader is away from the top is counted here, never moved
        // into view (SH-11); at the top it slides in under the grid. Always set, also with no rows
        // (the pill shows only while the reader is away and something arrived): with an indicator
        // the list is the host's one collection view, so rows coming or going never swap it for
        // another, which lost the search drawer's content scroll view and the scroll position.
        list = list.pagedNewestIndicator { newest in
            NewRowsPill(newest, identifier: "home.newPill") {
                $0 == 1 ? String(localized: "1 new conversation") : String(localized: "\($0) new conversations")
            }
        }
        return list
            // Under the navigation bar, as the SwiftUI List was: the search drawer then collapses
            // over the rows by the list's top inset. Below the bar, the drawer's collapse moved the
            // whole list up as well as the scroll did, so the first 60 pt from the top moved the
            // rows twice as far as the finger (HomeStress: 120 pt for a 60 pt step).
            .ignoresSafeArea(.container, edges: .top)
    }

    /// The list rig's measurement probe (DEBUG, `CMUX_MOBILE_LIST_HUD=1`: ``HomeListProbeHook``).
    private var listProbe: PagedListProbe? {
        #if DEBUG
        HomeListProbeHook.shared.probe
        #else
        nil
        #endif
    }

    /// One row: a conversation of the Mac's list, the open Cloud Chief, another Cloud Chief, or the
    /// Mac Chief before the list arrives. Its menu is built when it opens.
    @ViewBuilder private func homeRow(_ item: HomeListItem) -> some View {
        Button {
            if let route = item.route { open(route) }
        } label: {
            MessagesRow(title: item.title, subtitle: item.subtitle, preview: item.preview, stamp: item.stamp,
                        isUnread: item.isUnread, isMuted: item.isMuted, needsYou: item.needsYou, isTyping: item.isTyping,
                        separator: true) { size in
                ChiefAvatar(text: item.avatar, size: size)
            }
            .padding(.trailing, 16)
        }
        .buttonStyle(.cmuxPressFill)
        .modifier(HomeRowContextMenu(enabled: item.kind != .otherCloud) {
            switch item.kind {
            case .row:
                HomeRowMenu(id: item.id, isMacChief: item.isMacChief, macChief: sources.mac, isPinned: item.isPinned,
                            isUnread: item.isUnread, feed: feed, delete: askToDelete)
            case .cloud: cloudTileMenu
            case .macChief: CallChiefItem(chief: sources.mac)
            case .otherCloud: EmptyView()
            }
        })
        .accessibilityIdentifier(item.identifier)
    }

    /// A row's trailing swipe actions (``HomeListItem/swipes``), outermost first.
    private func swipeActions(_ item: HomeListItem) -> [PagedListAction] {
        item.swipes.map { swipe in
            switch swipe {
            case .markRead:
                PagedListAction(String(localized: "Read"), systemImage: "message", tint: .blue) { feed.markRead(item.id) }
            case .markUnread:
                PagedListAction(String(localized: "Unread"), systemImage: "message.badge", tint: .blue) { feed.setMarkedUnread(true, item.id) }
            case .pin, .unpin:
                PagedListAction(swipe == .pin ? String(localized: "Pin") : String(localized: "Unpin"), systemImage: swipe == .pin ? "pin" : "pin.slash", tint: .orange) {
                    theme.haptics.selection()
                    feed.setPinned(swipe == .pin, item.id)
                }
            case let .alerts(hidden):
                PagedListAction(hidden ? String(localized: "Show Alerts") : String(localized: "Hide Alerts"), systemImage: hidden ? "bell" : "bell.slash", tint: .indigo) {
                    theme.haptics.selection()
                    let chief = item.kind == .cloud ? sources.cloud : sources.mac
                    chief.setMuted(!chief.isMuted)
                }
            }
        }
    }

    /// The header shows: the pinned grid, or the Cloud Chief's status card.
    private func hasHeader(tiles: [HomeTile], searching: Bool) -> Bool {
        bannerHeight > 0.5 || !tiles.isEmpty || (!searching && (sources.creatingChief != nil || sources.offCard != nil
            || sources.cloudStatus != nil || sources.changeError != nil))
    }

    /// What ``header(tiles:searching:)`` reads, as the header's id.
    private func headerInput(tiles: [HomeTile], searching: Bool) -> HomeHeaderInput {
        HomeHeaderInput(tiles: tiles.map(HomeHeaderInput.Tile.init), searching: searching,
                        creatingChief: sources.creatingChief, offCard: sources.offCard,
                        cloudStatus: sources.cloudStatus, cloudAction: HomeHeaderInput.action(sources.cloudAction),
                        changeError: sources.changeError, otherChiefs: sources.cloudChiefs.count > 1,
                        isChanging: sources.isChanging, primaryName: primaryName, bannerHeight: bannerHeight)
    }

    /// The pinned grid, then the one status card under it (creating, off, the Cloud status or a
    /// refused change).
    @ViewBuilder private func header(tiles: [HomeTile], searching: Bool) -> some View {
        VStack(spacing: 0) {
            // The connection toast's room: it floats under the bar, over a list that reaches under
            // the bars, so at rest it covers no tile or row.
            if bannerHeight > 0.5 { Color.clear.frame(height: bannerHeight) }
            if !tiles.isEmpty {
                // Messages' three across every phone (359 pt on a 375 pt iPhone to 424 pt on a 440 pt
                // one: a 112 pt minimum fits three, never four); a wider screen (an unfolded
                // foldable) adds columns instead of stretching three tiles. At most
                // ``pinnedTileCap`` tiles (MEM-CAP); the rest list as rows.
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 112, maximum: 160), spacing: 0, alignment: .bottom)], spacing: 4) {
                    ForEach(tiles) { $0 }
                }
                .padding(.horizontal, 8)
            }
            if !searching { statusCard }
        }
        .frame(maxWidth: .infinity)
        .background(theme.colors.bg.color)
    }

    /// The Cloud Chief's one status card under the grid.
    @ViewBuilder private var statusCard: some View {
        if let creating = sources.creatingChief {
            // New Chief's Create was tapped: the new Chief shows at once, as a row with a spinner,
            // until the read after its create and turn-on lands (``ChiefSources/creatingChief``).
            HStack(spacing: 0) {
                MessagesRow(title: creating, subtitle: HomeListItems.chiefTag(main: false, place: String(localized: "Cloud")),
                            preview: String(localized: "Creating…"), stamp: "", isUnread: false, isMuted: false,
                            needsYou: false, isTyping: false, separator: true) { size in
                    ChiefAvatar(text: homeInitials(creating), size: size)
                }
                CmuxSpinner().controlSize(.small)
            }
            .padding(.trailing, 16)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("home.chief.creating")
            .transition(.opacity)
        } else if let card = sources.offCard {
            // The Cloud Chief's brain is off: say so and offer Turn On (a Chief that
            // never answers would otherwise sit silent on a phone with no Mac).
            VStack(spacing: 8) {
                ChiefOffCardView(card, name: primaryName) {
                    guard case let .turnOn(chief)? = sources.cloudAction else { return }
                    Task { await sources.turnOn(chief) }
                }
                if sources.cloudChiefs.count > 1 {
                    ChiefPickerMenu(sources: sources, newChief: newChiefAction) {
                        Text("Other Chiefs")
                    }
                    .font(.footnote.weight(.semibold))
                    .buttonStyle(.cmuxPressFillTinted)
                    .disabled(sources.isChanging)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
            .animation(theme.motion.smooth.animation.unlessReduceMotion, value: card)
        } else if let status = sources.cloudStatus {
            // The Cloud Chief could not take the pin: say why.
            VStack(spacing: 6) {
                Text(status)
                    .font(.footnote)
                    .foregroundStyle(theme.colors.label2.color)
                    .multilineTextAlignment(.center)
                    .accessibilityIdentifier("home.chief.cloudStatus")
                cloudActions
            }
            .frame(maxWidth: .infinity)
            .padding(.bottom, 8)
        } else if let error = sources.changeError {
            // A refused switch or create while the Cloud Chief is open.
            Text(error)
                .font(.footnote)
                .foregroundStyle(Color(uiColor: .systemRed))
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.bottom, 8)
                .accessibilityIdentifier("home.chief.changeError")
        }
    }

    /// What the footer shows under the rows, in order.
    enum HomeFooterPart: Hashable {
        /// Nothing kept while the list is not live: Workspaces' empty state for the same Mac.
        case problem(HomeConnectionStatus.Empty, isRetrying: Bool)
        /// The list is on its way: a spinner and a line.
        case note(text: String, identifier: String)
        /// Show Hidden Conversations, with the hidden count.
        case showHidden(Int)
        /// No Conversations, or No Results for a search.
        case empty(searching: Bool)
    }

    private func footerContent(searching: Bool, hasTiles: Bool, hasRows: Bool) -> [HomeFooterPart] {
        var parts: [HomeFooterPart] = []
        if let status = connectionStatus, showsProblemEmptyState(searching: searching) {
            // Nothing kept: Workspaces' empty state for the same Mac.
            if let empty = status.empty {
                parts.append(.problem(empty, isRetrying: status.isRetrying))
            } else {
                parts.append(.note(text: HomeConnectionStatus.connectingTitle(macName: macTag), identifier: "home.note.connecting"))
            }
        } else if !showsHomeProblem {
            // Rows that exist but are still loading never show as an empty list.
            switch listNote(searching: searching) {
            case .connecting:
                parts.append(.note(text: String(localized: "Connecting to \(macTag ?? String(localized: "your Mac"))…"),
                                   identifier: "home.note.connecting"))
            case .loading:
                // placeholder-ok: this account has no cached Home rows yet.
                parts.append(.note(text: String(localized: "Loading conversations…"), identifier: "home.note.loading"))
            case .updating, .none:
                break
            }
        }
        if !searching, hiddenCount > 0 { parts.append(.showHidden(hiddenCount)) }
        // A search over the top of the list waits for the rest before it says "none".
        if !hasTiles, !hasRows, !showsProblemEmptyState(searching: searching), feed.rows != nil || searching,
           feed.isComplete || feed.rows == nil || !searching {
            parts.append(.empty(searching: searching))
        }
        return parts
    }

    @ViewBuilder private func footerView(_ parts: [HomeFooterPart]) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                switch part {
                case let .problem(empty, isRetrying):
                    // Interpolated, so a Mac's name is shown as written (never read as Markdown).
                    EmptyState(symbol: empty.symbol, title: "\(empty.title)", message: "\(empty.message)",
                               primaryTitle: empty.canRetry ? "Retry" : nil,
                               isPrimaryLoading: isRetrying,
                               primary: empty.canRetry ? { Task { await retryHome() } } : nil)
                        .padding(.top, 80)
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("home.note.problem")
                case let .note(text, identifier):
                    loadingNote(text, identifier: identifier)
                case let .showHidden(count):
                    // The Mac's Show Hidden Conversations: what Delete Conversation from List hid lists again.
                    Button {
                        theme.haptics.selection()
                        hiddenRows.showAll()
                    } label: {
                        Text(count == 1 ? String(localized: "Show 1 Hidden Conversation")
                            : String(localized: "Show \(count) Hidden Conversations"))
                            .font(.footnote.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.cmuxPressFillTinted)
                    .padding(.vertical, 8)
                    .accessibilityIdentifier("home.showHidden")
                case let .empty(searching):
                    Text(searching ? "No Results" : "No Conversations")
                        .font(.callout)
                        .foregroundStyle(theme.colors.label2.color)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 120)
                        .accessibilityIdentifier("home.empty")
                }
            }
        }
        .frame(maxWidth: .infinity)
        .background(theme.colors.bg.color)
    }

    /// The grid's tiles: the Mac's pinned conversations in the owner's order, at most
    /// ``pinnedTileCap`` (MEM-CAP). Each tile is its own button, so a tap opens that tile only.
    private func pinnedTiles(_ list: MacHomeList, chiefs: HomeChiefs) -> [HomeTile] {
        var tiles: [HomeTile] = []
        for row in list.pinned.prefix(Self.pinnedTileCap) {
            let macChief = isMacChief(row)
            tiles.append(HomeTile(id: row.id, avatar: avatarText(row), name: row.title, detail: tag(row, chiefs: chiefs),
                                  unread: row.unreadCount > 0, working: row.isWorking,
                                  bubble: row.unreadCount > 0 && !row.preview.isEmpty ? row.preview : nil,
                                  muted: row.isMuted, identifier: macChief ? "home.chief.mac" : "home.pin.\(row.id)",
                                  open: { open(route(row)) }, menu: AnyView(rowMenu(row))))
        }
        return tiles
    }

    /// The Mac's row menu, the actions that are the person's list state:
    /// Pin or Unpin, Mark as Read or Mark as Unread; Chief's row also calls Chief.
    private func rowMenu(_ row: MacHomeRow) -> some View {
        HomeRowMenu(id: row.id, isMacChief: isMacChief(row), macChief: sources.mac, isPinned: row.isPinned, isUnread: row.unreadCount > 0, feed: feed,
                    delete: askToDelete)
    }

    @ViewBuilder private var cloudTileMenu: some View {
        let cloud = sources.cloud
        CallChiefItem(chief: cloud)
        if cloud.conversationID != nil {
            Button(cloud.isMuted ? "Show Alerts" : "Hide Alerts", systemImage: cloud.isMuted ? "bell" : "bell.slash") {
                cloud.setMuted(!cloud.isMuted)
            }
        }
        // The Mac's Make Primary Chief: texts to the cmux line reach this Chief (an account write).
        if let chief = sources.cloudChief, !chief.isDefault {
            Button(String(localized: "Make Primary Chief"), systemImage: "star") {
                Task { await sources.makePrimary(chief) }
            }
            .accessibilityIdentifier("home.chief.makePrimary")
        }
        ChiefPickerItems(sources: sources, newChief: newChiefAction)
    }

    /// What Home says while the Mac's list is not in (``HomeListNote``).
    private func listNote(searching: Bool) -> HomeListNote {
        HomeListNote.make(rows: feed.rows, showingKept: feed.isShowingKeptRows, homeMacID: homeMacID,
                          macsMayExist: store.activeTeam == nil || !macs.isEmpty,
                          searching: searching, failing: feed.problem != nil || homeIsOffline)
    }

    /// A note with progress: the list is loading.
    private func loadingNote(_ text: String, identifier: String) -> some View {
        HStack(spacing: 8) {
            CmuxSpinner().controlSize(.small)
            Text(text)
                .font(.footnote)
                .foregroundStyle(theme.colors.label2.color)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(identifier)
    }

    /// Whose Home shows: each Mac (online first) with its presence and link
    /// line; choosing one links it, as on Workspaces.
    private var macMenu: some View {
        let entries = macText.entries(MacFilterMemo.Input(macs: macs, connection: store.macConnection,
                                                          linkStatus: store.macLinkStatus, live: store.tracksMacData,
                                                          now: MinuteClock.shared.now))
        return Menu {
            Section("Show Home of") {
                ForEach(entries) { mac in
                    Toggle(isOn: chosen(mac.id)) {
                        Text(mac.title)
                        Text(mac.detail)
                        Image(systemName: "desktopcomputer")
                    }
                    .accessibilityIdentifier("home.mac.\(mac.id)")
                }
            }
        } label: {
            Label("Mac", systemImage: "desktopcomputer")
        }
        .accessibilityIdentifier("home.mac")
        .accessibilityValue(homeMacID.flatMap { labels.macName($0) } ?? "")
    }

    private func chosen(_ id: String) -> Binding<Bool> {
        Binding(get: { homeMacID == id }, set: { if $0 { selectHome(id) } })
    }

    private func selectHome(_ id: String) {
        guard let team = store.activeTeam, id != homeMacID else { return }
        theme.haptics.selection()
        withAnimation(theme.motion.smooth.animation.unlessReduceMotion) { macFilter.select(.mac(id), in: team.id) }
        // The chosen Mac is linked and focused: its Chief and its Home show.
        if macs.contains(where: { $0.id == id && $0.isOnline }) { selectMac?(id) }
    }

    /// The Chief conversation's composer: Forward opens Home's New Message.
    private func chiefComposer(_ chief: ChiefSession) -> ChiefComposer {
        let composer = ChiefComposer(store: store, session: chief, open: open)
        composer.newMessage = { newMessage() }
        return composer
    }

    /// Home's New Message over Home's people now (``newMessageSnapshot()``).
    private func newMessage() -> HomeNewMessage {
        HomeNewMessage(context: HomeNewMessage.Context(
            store: store, sources: sources, feed: feed, open: open,
            snapshot: { newMessageSnapshot() }, newChief: newChiefAction, inviteToTeam: inviteToTeam
        ))
    }

    /// Who New Message lists, as the Mac's list draws them: the Chiefs, main
    /// first (``HomeChiefs``: the Mac's rule), each tagged as Home tags it
    /// ("Chief · Main · Cloud", "Chief · <Mac>"); the agent chats of the
    /// active workspaces for typed text. The team is read by New Message.
    private func newMessageSnapshot() -> HomeRecipientSnapshot {
        let chiefWord = String(localized: "Chief")
        func line(_ tag: String?) -> String { [chiefWord, tag].compactMap { $0 }.joined(separator: " \u{00B7} ") }
        func entry(_ id: String, _ name: String, _ avatar: String, _ detail: String,
                   _ kind: HomeRecipientEntry.Kind, _ activity: Date?) -> HomeRecipientEntry {
            HomeRecipientEntry(contact: ConversationContact(id: id, name: name, initials: avatar, colorHex: "#636366",
                                                            handles: [HomeNewMessageDirectory.cmuxHandle], detail: detail),
                               kind: kind, activity: activity)
        }
        // The same list as Home's (``HomeChiefs``, the Mac's rule): every Chief, the main one first, each tagged alike.
        let list = self.chiefs
        var chiefs: [(conversation: String?, entry: HomeRecipientEntry)] = []
        if sources.isCloudReady {
            let open = sources.cloudChief?.mainConversation
            chiefs.append((open, entry("chief:cloud", primaryName, sources.cloud.avatar,
                                       line(list.tag(for: open, macName: macTag) ?? String(localized: "Cloud")),
                                       .chief(.cloud), sources.cloud.lastMessage?.sentAt)))
            for other in sources.cloudChiefs where other.id != sources.cloudChief?.id {
                guard let conversation = other.mainConversation else { continue }
                let name = other.displayName.isEmpty ? chiefWord : other.displayName
                chiefs.append((conversation, entry("chief:cloud:\(other.id)", name, homeInitials(name),
                                                   line(list.tag(for: conversation, macName: macTag)),
                                                   .cloudChief(agentID: other.id, conversation: conversation), nil)))
            }
        }
        var listsMacChief = false
        for row in hiddenRows.visible(feed.rows ?? []) where row.kind == .chief {
            if isMacChief(row) {
                listsMacChief = true
                chiefs.append((row.id, entry("chief:mac", row.title, sources.mac.avatar, line(tag(row, chiefs: list)), .chief(.mac), row.activityAt)))
            } else {
                chiefs.append((row.id, entry("chief:mac:\(row.id)", row.title, homeInitials(row.title), line(tag(row, chiefs: list)),
                                             .macChief(MacConversationRoute(conversationID: row.id, chief: row.chief, title: row.title)), row.activityAt)))
            }
        }
        if !listsMacChief, feed.rows == nil, sources.mac.macName != nil || !sources.isCloudReady {
            // The Mac's list is not in yet: its Chief stays reachable, as on Home.
            let id = sources.mac.conversationID ?? feed.macChiefID
            chiefs.append((id, entry("chief:mac", chiefWord, sources.mac.avatar, line(list.tag(for: id, macName: macTag) ?? macTag),
                                     .chief(.mac), sources.mac.lastMessage?.sentAt)))
        }
        var tabs: [HomeRecipientEntry] = []
        for workspace in store.activeWorkspaces {
            for tab in workspace.tabs where tab.kind == .agent {
                // The line under it says where it runs; the name is the tab's own.
                let name = tab.title
                tabs.append(entry("tab:\(tab.id)", name, tab.harness == "codex" ? "CX" : String(tab.title.prefix(2)).uppercased(),
                                  [tab.harness?.capitalized ?? String(localized: "Agent"), workspace.title].joined(separator: " \u{00B7} "),
                                  .agentTab(AgentChatDestination(workspaceID: workspace.id, tabID: tab.id)), nil))
            }
        }
        let team = store.activeTeam
        return HomeRecipientSnapshot(
            chiefs: HomeNewMessageDirectory.withLines(list.mainFirst(chiefs) { $0.conversation }.map(\.entry)), team: [], agentTabs: tabs,
            teamName: inviteToTeam == nil ? nil : team.flatMap { $0.id.hasPrefix("personal-") ? nil : $0.name },
            canCreateChief: newChiefAction != nil, canInvite: true,
            openCloudChiefAgent: sources.cloudChief?.id
        )
    }

    /// The first pin's name: the Cloud Chief's own name once it is the default.
    private var primaryName: String {
        if let chief = sources.cloudChief, !chief.displayName.isEmpty { return chief.displayName }
        return String(localized: "Chief")
    }

    /// New Chief only where this service answered a Chief brain route.
    private var newChiefAction: (() -> Void)? {
        guard sources.brainsAvailable else { return nil }
        return { startNewChief() }
    }

    private func startNewChief() {
        newChiefName = String(localized: "Chief")
        namingChief = true
    }

    /// Under the Cloud status: make a chief, turn its brain on, or open another one.
    @ViewBuilder private var cloudActions: some View {
        HStack(spacing: 12) {
            switch sources.cloudAction {
            case .create:
                Button("Create Cloud Chief", action: startNewChief)
                    .accessibilityIdentifier("home.chief.create")
            case .retry:
                Button("Try Again") { sources.refresh() }
                    .accessibilityIdentifier("home.chief.retry")
            case .turnOn, nil:
                // Turn On is the off card's (``ChiefOffCardView``), above.
                EmptyView()
            }
            if sources.cloudChiefs.count > 1 {
                ChiefPickerMenu(sources: sources, newChief: newChiefAction) {
                    Text("Other Chiefs")
                }
            }
        }
        .font(.footnote.weight(.semibold))
        .buttonStyle(.cmuxPressFillTinted)
        .disabled(sources.isChanging)
        if sources.isChanging {
            CmuxSpinner().controlSize(.small)
        }
        if let error = sources.changeError {
            Text(error)
                .font(.footnote)
                .foregroundStyle(Color(uiColor: .systemRed))
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("home.chief.changeError")
        }
    }
}

#if DEBUG
/// The list rig's probe on Home's list (`HomeStressUITests`, HOME-9): the rig sets it before Home
/// shows, and Home's ``PagedList`` reports to it.
@MainActor
public final class HomeListProbeHook {
    public static let shared = HomeListProbeHook()
    public var probe: PagedListProbe?
    /// Home's model's row values in memory and rows known (the HUD's MEM-CAP readout).
    public var memory: (@MainActor () -> (inMemory: Int, total: Int))?
    /// Home's model has rows past the list's older or newer end it has not drawn yet (a page to
    /// read, or a windowed model's rows on disk): the list rig's pass carries on to the real end,
    /// as base's whole list was scrolled end to end.
    public var hasMore: (@MainActor (_ older: Bool) -> Bool)?

    public init() {}
}
#endif

/// A Home row's trailing swipe actions, the Mac's list-state actions of its
/// row menu (``HomeRowMenu``): Read or Unread outermost, then Pin or Unpin.
/// As on Workspaces' rows they are trailing only and a full swipe runs none
/// (`allowsFullSwipe: false`): the rightward swipe stays the team drawer's,
/// and closes the actions first while they are open.
struct HomeRowSwipe: Equatable {
    enum Action: Hashable {
        case markRead, markUnread, pin, unpin
    }

    /// Outermost (the row's trailing edge) first, as `.swipeActions` lays them out.
    let actions: [Action]

    init(isPinned: Bool, isUnread: Bool) {
        actions = [isUnread ? .markRead : .markUnread, isPinned ? .unpin : .pin]
    }
}

/// The Mac's row menu, the actions that are the person's list state:
/// Pin or Unpin, Mark as Read or Mark as Unread; Chief's row also calls Chief.
struct HomeRowMenu: View {
    let id: String
    let isMacChief: Bool
    /// The Mac Chief its Call Chief calls (the row is the Mac Chief's).
    var macChief: ChiefSession = ChiefSources.shared.mac
    let isPinned: Bool
    let isUnread: Bool
    let feed: MacHomeFeed
    /// Delete Conversation from List (the Mac's row menu); nil where the row has none.
    var delete: ((String) -> Void)?

    var body: some View {
        // Settings → Long-Press Menus: the items the person hid stay out.
        let hidden = CmuxMobileMenuCustomization.hidden()
        if isMacChief { CallChiefItem(chief: macChief) }
        if !hidden.contains("homeRow.pin") {
            Button(isPinned ? "Unpin" : "Pin", systemImage: isPinned ? "pin.slash" : "pin") {
                theme.haptics.selection()
                feed.setPinned(!isPinned, id)
            }
        }
        if !hidden.contains("homeRow.read") {
            if isUnread {
                Button("Mark as Read", systemImage: "message") { feed.markRead(id) }
            } else {
                Button("Mark as Unread", systemImage: "message.badge") { feed.setMarkedUnread(true, id) }
            }
        }
        if let delete, !hidden.contains("homeRow.delete") {
            Divider()
            Button("Delete Conversation from List", systemImage: "trash", role: .destructive) { delete(id) }
                .accessibilityIdentifier("home.row.delete")
        }
    }
}

/// A live voice call with this row's Chief, and only it (``ChiefCallLauncher``).
struct CallChiefItem: View {
    let chief: ChiefSession

    var body: some View {
        Button("Call Chief", systemImage: "phone") { ChiefCallLauncher.shared.call(chief) }
            .accessibilityIdentifier("home.chief.call")
    }
}

/// A row's context menu, or none: an empty `.contextMenu` still lifts the row on a long press.
struct HomeRowContextMenu<Menu: View>: ViewModifier {
    let enabled: Bool
    @ViewBuilder let menu: () -> Menu

    func body(content: Content) -> some View {
        if enabled { content.contextMenu { menu() } } else { content }
    }
}

/// One tile of Messages' pinned grid, as the Mac's Home draws it: a large
/// avatar, the name (the unread dot before it, the muted bell after it),
/// where a Chief runs, and a typing or preview bubble above the avatar. A
/// button of its own: a tap opens this tile only.
/// Everything Home's list header draws (the pinned tiles and the Cloud Chief's status card), as its
/// ``PagedList`` header id: a header whose input is the same is not drawn or measured again, so a
/// value it shows that is left out here would show late.
struct HomeHeaderInput: Hashable {
    struct Tile: Hashable {
        var id: String
        var avatar: String
        var name: String
        var detail: String?
        var unread: Bool
        var working: Bool
        var bubble: String?
        var muted: Bool

        init(id: String, avatar: String, name: String, detail: String?, unread: Bool, working: Bool, bubble: String?, muted: Bool) {
            self.id = id; self.avatar = avatar; self.name = name; self.detail = detail
            self.unread = unread; self.working = working; self.bubble = bubble; self.muted = muted
        }

        init(_ tile: HomeTile) {
            self.init(id: tile.id, avatar: tile.avatar, name: tile.name, detail: tile.detail, unread: tile.unread,
                      working: tile.working, bubble: tile.bubble, muted: tile.muted)
        }
    }

    /// ``ChiefSources/CloudAction`` by what the card offers (its chief is not Hashable).
    enum Action: Hashable { case create, turnOn(String), retry }

    var tiles: [Tile]
    var searching: Bool
    var creatingChief: String?
    var offCard: ChiefOffCard?
    var cloudStatus: String?
    var cloudAction: Action?
    var changeError: String?
    var otherChiefs: Bool
    var isChanging: Bool
    var primaryName: String
    /// The connection toast's room at the header's top.
    var bannerHeight: CGFloat = 0

    static func action(_ action: ChiefSources.CloudAction?) -> Action? {
        switch action {
        case .create: .create
        case .turnOn(let chief): .turnOn(chief.id)
        case .retry: .retry
        case nil: nil
        }
    }
}

struct HomeTile: View, Identifiable {
    let id: String
    let avatar: String
    let name: String
    let detail: String?
    let unread: Bool
    let working: Bool
    /// The unread preview, shown in a bubble over the avatar.
    let bubble: String?
    let muted: Bool
    let identifier: String
    let open: () -> Void
    let menu: AnyView?

    @ScaledMetric(relativeTo: .body) private var scaledClearance: CGFloat = 10
    private var bubbleClearance: CGFloat { min(max(scaledClearance, 10), 18) }
    private var showsBubble: Bool { working || bubble != nil }

    var body: some View {
        Button(action: open) {
            tile
                .frame(maxWidth: .infinity)
                .padding(.top, showsBubble ? 14 + bubbleClearance : 14)
                .padding(.bottom, 10)
                .contentShape(.rect)
        }
        .buttonStyle(.cmuxPressFill)
        .contextMenu { if let menu { menu } }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityIdentifier(identifier)
        .animation(theme.motion.snappy.animation.unlessReduceMotion, value: working)
        .animation(theme.motion.snappy.animation.unlessReduceMotion, value: bubble)
    }

    private var accessibilityLabel: Text {
        let name = detail.map { "\(self.name), \($0)" } ?? self.name
        if working { return Text("\(name), typing") }
        if let bubble { return Text("\(name), \(bubble)") }
        return Text("\(name), pinned")
    }

    private var tile: some View {
        VStack(spacing: 6) {
            ZStack(alignment: .topLeading) {
                ChiefAvatar(text: avatar, size: 72)
                if working {
                    TypingBubble()
                        .offset(x: -14, y: -18)
                        .transition(.scale(scale: 0.6, anchor: .bottomTrailing).combined(with: .opacity))
                } else if let bubble {
                    Text(bubble)
                        .font(.caption2)
                        // A glance, not the message: it stays a small bubble at accessibility sizes too.
                        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                        .lineLimit(2)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .frame(maxWidth: 100, alignment: .leading)
                        .background(theme.colors.surfaceRaised.color, in: .rect(cornerRadius: 12, style: .continuous))
                        .offset(x: -24, y: -26)
                        .transition(.scale(scale: 0.6, anchor: .bottomTrailing).combined(with: .opacity))
                }
            }
            HStack(spacing: 4) {
                if unread {
                    Circle().fill(theme.colors.label.color).frame(width: 8, height: 8)
                }
                Text(name)
                    .font(.footnote)
                    .foregroundStyle(theme.colors.label.color)
                    .lineLimit(1)
                if muted {
                    Image(systemName: "bell.slash.fill")
                        .font(.caption2)
                        .foregroundStyle(theme.colors.label3.color)
                        .accessibilityLabel("Alerts hidden")
                }
            }
            if let detail {
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(theme.colors.label2.color)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }
}

/// A conversation of the Mac's Home list other than the Mac Chief's, over
/// its own `chief` channel to that Mac (``MacHomeFeed/session(for:)``).
struct MacConversationScreen: View {
    struct SessionKey: Hashable {
        let route: MacConversationRoute
        let epoch: Int
        let retry: Int
        // First-open failures have no cached session, so reconnect need not bump the epoch.
        let hasRows: Bool
        let homeProblem: String?
    }

    let route: MacConversationRoute
    let feed: MacHomeFeed
    let macID: String?
    let reconnect: ((String) async -> Void)?
    @State private var loader = MacConversationLoader()
    /// The conversation as this phone last saw it, while its channel opens (``MacHomeFeed/keptSession(for:)``).
    @State private var kept: ChiefSession?

    /// The kept conversation, once it has a message to show: never an empty conversation for
    /// one that has messages (the user, 2026-11-09).
    private var shownKept: ChiefSession? {
        guard let kept, kept.lastMessage != nil else { return nil }
        return kept
    }

    var body: some View {
        Group {
            // One branch for the kept and the live session: the screen stays as it goes live.
            // A failed first open shows the conversation too (its title, what this phone kept and
            // the composer) under its bar's "Not connected" and Try Again, never a full-screen error.
            if let session = loader.session ?? shownKept {
                ChiefConversationScreen(session: session)
            } else {
                CmuxSpinner().accessibilityIdentifier("home.conversation.loading")
            }
        }
        // Owned by the screen: a retry button disappearing cannot cancel the load it requested.
        .task(id: SessionKey(route: route, epoch: feed.sessionEpoch, retry: loader.retryID,
                             hasRows: feed.rows != nil, homeProblem: feed.problem)) {
            if loader.session == nil { kept = feed.keptSession(for: route, orEmpty: true) }
            // A dropped link keeps the open conversation on screen with its bar's Try Again
            // (CMUX-30), never a full-screen error over the transcript and the composer.
            await loader.load({ try await feed.session(for: route) }, fallback: kept, tryAgain: { [loader, feed, macID, reconnect] in
                Task { @MainActor in
                    await loader.retry(macID: macID, reconnect: reconnect, refresh: { await feed.refresh() })
                }
            })
        }
        .onChange(of: loader.isStale) { _, stale in
            guard stale else { return }
            AccessibilityNotification.Announcement(MacConversationLoader.staleTitle).post()
        }
    }
}

/// A Messages conversation row: the unread (or needs-you) gutter, the
/// avatar, the title with the date and chevron, and a two-line preview. At
/// accessibility text sizes it stacks as Messages does (SPEC 1.7): the
/// title on its own lines, then the date and chevron, then the preview.
struct MessagesRow<Avatar: View>: View {
    let title: String
    /// The agent, for VoiceOver (F5): the avatar mark says it to the eye
    /// only. nil when the title already names it ("cmux · Codex").
    var agent: String?
    /// The agent and its Mac ("Codex · Aziz's MacBook Pro"), under the title.
    var subtitle: String?
    let preview: String
    let stamp: String
    let isUnread: Bool
    let isMuted: Bool
    let needsYou: Bool
    /// The Chief types or runs: the typing bubble stands in for the preview, as on the Mac.
    var isTyping = false
    /// Draws the row's separator under the text, as Messages (and `List`) does: a row outside
    /// `List` (Home's ``PagedList``) draws its own.
    var separator = false
    @ViewBuilder let avatar: (CGFloat) -> Avatar
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var scaledAvatar: CGFloat = 45

    /// 45 pt at Large, scaled with the text, at most 64 pt.
    private var avatarSize: CGFloat { min(max(scaledAvatar, 45), 64) }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            gutter
                .frame(width: 26, height: avatarSize)
            avatar(avatarSize)
                .padding(.trailing, 12)
            Group {
                if typeSize.isAccessibilitySize { stacked } else { standard }
            }
            // The separator starts under the text, as in Messages.
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
        }
        .padding(.vertical, 12)
        .overlay(alignment: .bottom) {
            if separator {
                Rectangle()
                    .fill(Color(uiColor: .separator))
                    .frame(height: 1 / 3)
                    // The gutter, the avatar and its gap: the line starts under the text.
                    .padding(.leading, 26 + avatarSize + 12)
                    .accessibilityHidden(true)
            }
        }
        .contentShape(.rect)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    /// "Needs you, cmux, Claude, 1:46 AM, Refactor transport layer".
    private var accessibilityText: String {
        var parts: [String] = []
        if isUnread { parts.append(String(localized: "Unread")) } else if needsYou { parts.append(String(localized: "Needs you")) }
        parts.append(title)
        if let subtitle { parts.append(subtitle) } else if let agent { parts.append(agent) }
        parts.append(stamp)
        if isTyping { parts.append(String(localized: "Typing")) }
        if !preview.isEmpty { parts.append(preview) }
        if isMuted { parts.append(String(localized: "Alerts hidden")) }
        return parts.joined(separator: ", ")
    }

    /// Messages keeps a gutter for the unread dot. Unread wins; then the
    /// needs-you dot; then the muted bell.
    @ViewBuilder private var gutter: some View {
        if isUnread {
            Circle().fill(theme.colors.label.color).frame(width: 10, height: 10)
                .accessibilityLabel("Unread")
        } else if needsYou {
            Circle().fill(theme.colors.needsYou.color).frame(width: 10, height: 10)
                .accessibilityLabel("Needs you")
        } else if isMuted {
            Image(systemName: "bell.slash.fill").font(.system(size: 10)).foregroundStyle(theme.colors.label2.color)
                .accessibilityLabel("Alerts hidden")
        } else {
            Color.clear
        }
    }

    private var titleText: some View {
        Text(title).font(.body.weight(.semibold))
    }

    @ViewBuilder private var subtitleText: some View {
        if let subtitle, !subtitle.isEmpty {
            Text(subtitle)
                .font(.subheadline)
                .foregroundStyle(theme.colors.label.color)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private var dateAndChevron: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(stamp)
                .font(.subheadline)
                .foregroundStyle(theme.colors.label2.color)
                .lineLimit(1)
                .fixedSize()
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(theme.colors.label3.color)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder private func previewText(lines: Int) -> some View {
        if isTyping {
            TypingBubble().scaleEffect(0.8, anchor: .leading)
        } else {
            Text(preview.isEmpty ? " " : preview)
                .font(.subheadline)
                .foregroundStyle(theme.colors.label2.color)
                .lineLimit(lines, reservesSpace: true)
        }
    }

    private var standard: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                titleText.lineLimit(1)
                Spacer(minLength: 4)
                dateAndChevron
            }
            subtitleText
            previewText(lines: 2)
        }
    }

    private var stacked: some View {
        VStack(alignment: .leading, spacing: 2) {
            titleText
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            dateAndChevron
            subtitleText
            Text(preview.isEmpty ? " " : preview)
                .font(.subheadline)
                .foregroundStyle(theme.colors.label2.color)
                .lineLimit(3)
        }
    }
}

/// Contacts' monogram gradient as Messages draws it (measured from the
/// iOS 26 / 27 simulator: a muted slate, lighter at the top).
let monogramGradient = LinearGradient(
    colors: [Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.33, green: 0.32, blue: 0.45, alpha: 1) : UIColor(red: 0.66, green: 0.68, blue: 0.75, alpha: 1) }),
             Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.19, green: 0.18, blue: 0.27, alpha: 1) : UIColor(red: 0.53, green: 0.55, blue: 0.62, alpha: 1) })],
    startPoint: .top, endPoint: .bottom
)

/// Messages' monogram: initials on the contact gradient circle.
struct Monogram: View {
    let text: String
    let size: CGFloat

    var body: some View {
        Circle()
            .fill(monogramGradient)
            .overlay {
                Text(text).font(.system(size: size * 0.4, weight: .semibold, design: .rounded)).foregroundStyle(.white)
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// Chief's avatar: its avatar text (the Mac's, else "C") white on the
/// monogram gradient, the one drawing of Chief everywhere (SPEC 2).
struct ChiefAvatar: View {
    let text: String
    let size: CGFloat

    var body: some View {
        Monogram(text: text, size: size)
    }
}

/// The three-dot typing bubble Messages shows on a pinned avatar. The dots
/// pulse with a Core Animation animation on the render server: no per-frame
/// body while a Chief types (it was a `TimelineView(.animation)` per bubble).
struct TypingBubble: View {
    var body: some View {
        TypingDots()
            .frame(width: TypingDotsView.width, height: TypingDotsView.dot)
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(theme.colors.surfaceRaised.color, in: .capsule)
            .accessibilityLabel("Typing")
    }
}

private struct TypingDots: UIViewRepresentable {
    func makeUIView(context: Context) -> TypingDotsView { TypingDotsView() }
    func updateUIView(_ view: TypingDotsView, context: Context) {}
}

/// Three 7 pt dots 4 pt apart in `label2`; dot i's opacity is
/// 0.35 + 0.65 * max(0, sin(4t - 0.8i)), every bubble in step (the phase from the clock).
final class TypingDotsView: UIView {
    static let dot: CGFloat = 7
    static let spacing: CGFloat = 4
    static let width = dot * 3 + spacing * 2
    /// One period of sin(4t).
    private static let period = Double.pi / 2
    private let dots = (0..<3).map { _ in CALayer() }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        for (index, dot) in dots.enumerated() {
            dot.frame = CGRect(x: CGFloat(index) * (Self.dot + Self.spacing), y: 0, width: Self.dot, height: Self.dot)
            dot.cornerRadius = Self.dot / 2
            layer.addSublayer(dot)
        }
        recolor()
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (view: TypingDotsView, _) in
            view.recolor()
        }
        // The system drops layer animations while the app is in the background.
        NotificationCenter.default.addObserver(self, selector: #selector(restartPulse),
                                               name: UIApplication.willEnterForegroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(restartPulse),
                                               name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: CGSize { CGSize(width: Self.width, height: Self.dot) }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { startPulse() }
    }

    private func recolor() {
        let color = theme.colors.label2.uiColor.resolvedColor(with: traitCollection).cgColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for dot in dots { dot.backgroundColor = color }
        CATransaction.commit()
    }

    @objc private func restartPulse() { startPulse() }

    private func startPulse() {
        let samples = 24
        let values = (0...samples).map { step -> Double in
            0.35 + 0.65 * max(0, sin(Double(step) / Double(samples) * 2 * .pi))
        }
        let keyTimes = (0...samples).map { NSNumber(value: Double($0) / Double(samples)) }
        // Reduce Motion: three still dots (the row's typing state stays readable without motion).
        if UIAccessibility.isReduceMotionEnabled {
            for dot in dots {
                dot.removeAnimation(forKey: "pulse")
                dot.opacity = 0.6
            }
            return
        }
        let phase = Date().timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: Self.period)
        for (index, dot) in dots.enumerated() {
            dot.opacity = 0.35
            // motion: allow the typing indicator itself, as the Mac draws it; Reduce Motion shows still dots (above).
            let pulse = CAKeyframeAnimation(keyPath: "opacity")
            pulse.values = values
            pulse.keyTimes = keyTimes
            pulse.duration = Self.period
            pulse.repeatCount = .infinity
            pulse.isRemovedOnCompletion = false
            // sin(4t - 0.8i) is sin(4(t - 0.2i)): dot i runs 0.2 s behind.
            var offset = (phase - 0.2 * Double(index)).truncatingRemainder(dividingBy: Self.period)
            if offset < 0 { offset += Self.period }
            pulse.timeOffset = offset
            dot.add(pulse, forKey: "pulse")
        }
    }
}

/// The account's Cloud Chiefs, the open one checked, and New Chief.
struct ChiefPickerItems: View {
    let sources: ChiefSources
    var newChief: (() -> Void)?

    var body: some View {
        Section("Cloud Chiefs") {
            ForEach(sources.cloudChiefs.filter { $0.mainConversation != nil }, id: \.id) { chief in
                Button {
                    sources.select(chief)
                } label: {
                    if chief.id == sources.cloudChief?.id {
                        Label(Self.name(chief), systemImage: "checkmark")
                    } else {
                        Text(Self.name(chief))
                    }
                }
            }
            if let newChief {
                Button("New Chief", systemImage: "plus", action: newChief)
            }
        }
    }

    static func name(_ chief: CloudChief) -> String {
        chief.displayName.isEmpty ? String(localized: "Chief") : chief.displayName
    }
}

/// ``ChiefPickerItems`` as a menu button.
struct ChiefPickerMenu<MenuLabel: View>: View {
    let sources: ChiefSources
    var newChief: (() -> Void)?
    @ViewBuilder let label: () -> MenuLabel

    var body: some View {
        Menu {
            ChiefPickerItems(sources: sources, newChief: newChief)
        } label: {
            label()
        }
        .accessibilityIdentifier("home.chief.picker")
    }
}
#endif
