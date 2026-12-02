#if os(iOS)
import CmuxMobileAgentChat
import CmuxMobileDesign
import CmuxMobileLive
import CmuxMobileModel
import CmuxMobileNotifications
import CmuxSpinner
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Native navigation over the paired Mac's Cloud directory. Chat rendering and
/// interaction remain the existing AgentChatScreen and AcpmuxSessionSource.
struct CloudChatsScreen: View {
    let shell: ShellModel
    let attention: CloudChatAttention?
    @State private var selectedMac: String?

    var body: some View {
        let macs = shell.store.activeTeam?.macs ?? []
        let candidates = [selectedMac, shell.live?.focusedMacID].compactMap { $0 }
        let macID = candidates.first { id in macs.contains { $0.id == id } } ?? macs.first?.id
        let ids = attention == nil ? macID.map { [$0] } ?? [] : macs.map(\.id).filter {
            shell.live?.canLink(macID: $0) != false
        }
        let scope = CloudDirectoryScope(account: shell.auth.user?.id, team: shell.store.activeTeamID,
                                        macs: ids, attention: attention)
        CloudDirectoryList(shell: shell, scope: scope, macID: macID, select: { selectedMac = $0 })
            .id(scope)
    }
}

private struct CloudDirectoryScope: Hashable {
    let account: String?
    let team: String
    let macs: [String]
    let attention: CloudChatAttention?
}

/// A source change creates a new list before its first frame. A live refresh keeps the same list.
private struct CloudDirectoryList: View {
    let shell: ShellModel
    let scope: CloudDirectoryScope
    let macID: String?
    let select: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var directories: [String: [CloudChatMachine]]
    @State private var selectedLocation: CloudChatLocation?
    @State private var failed = false
    @State private var refresh = 0
    /// The account's Auto chats, listed first while Settings > Cloud > Auto is on (no Mac needed).
    @State private var auto = AutoChatsPresentation()

    /// The list shows the Auto section: the setting is on, and this is not one chat from a notification.
    private var showsAuto: Bool { scope.attention == nil && shell.settings.cloudAutoMode }

    init(shell: ShellModel, scope: CloudDirectoryScope, macID: String?, select: @escaping (String) -> Void) {
        self.shell = shell
        self.scope = scope
        self.macID = macID
        self.select = select
        let saved = scope.macs.compactMap { id -> (String, [CloudChatMachine])? in
            shell.auth.lastKnownList(screen: "cloud-chats", teamID: scope.team, context: [id])?
                .read([CloudChatMachine].self).map { (id, $0) }
        }
        _directories = State(initialValue: Dictionary(saved, uniquingKeysWith: { first, _ in first }))
    }

    var body: some View {
        let locations = scope.macs.flatMap { id in
            CloudChatDirectory.scopedMachines(directories[id] ?? [], attention: scope.attention)
                .map { CloudChatLocation(macID: id, machine: $0) }
        }
        NavigationStack {
            List {
                if showsAuto { AutoChatsSection(auto: auto) }
                if scope.attention == nil, let macs = shell.store.activeTeam?.macs, !macs.isEmpty {
                    Picker("Mac", selection: Binding(get: { macID ?? "" }, set: select)) {
                        ForEach(macs) { mac in Text(mac.name).tag(mac.id) }
                    }
                }
                if !locations.isEmpty {
                    ForEach(locations) { location in
                        Button { selectedLocation = location } label: {
                            Label(location.machine.name, systemImage: "cloud")
                        }
                    }
                } else if !directories.isEmpty {
                    ContentUnavailableView(
                        scope.attention == nil ? "No Cloud machines" : "Chat unavailable",
                        systemImage: "cloud",
                        description: Text(scope.attention == nil
                            ? "Open a Cloud machine on your Mac."
                            : "Choose the Mac connected to this chat’s Cloud machine.")
                    )
                } else if shell.live == nil || scope.macs.isEmpty {
                    CloudChatsConnectMac {
                        shell.cloudChats = nil
                        shell.tab = .settings
                        shell.settingsPath = [.devices]
                    }
                } else if !failed {
                    // A list that answers within the coming-up bound draws no spinner (Leo, 2026-11-14).
                    CloudChatsComingUp {
                        // placeholder-ok: none of this account and team's selected Mac directories has answered.
                        CmuxSpinner(label: Text("Loading Cloud chats…"))
                            .placeholderBound("cloud.chats.loading", .milliseconds(2000))
                    }
                }
                if failed {
                    Text("Couldn't load Cloud chats. Try again.").foregroundStyle(.secondary)
                    Button("Retry") { refresh += 1 }
                }
            }
            .navigationTitle("Cloud chats")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button("Refresh", systemImage: "arrow.clockwise") { refresh += 1 }
                }
            }
            .navigationDestination(item: $selectedLocation) { location in
                let name = shell.store.activeTeam?.macs.first { $0.id == location.macID }?.name ?? "your Mac"
                CloudMachineChatsScreen(live: shell.live, macID: location.macID, machine: location.machine,
                                        macName: name, preferredSession: scope.attention?.sessionID,
                                        cachedList: shell.auth.lastKnownList(screen: "cloud-chat-sessions", teamID: scope.team,
                                            context: [location.macID, location.machine.teamID, location.machine.machineID]))
            }
            .modifier(AutoChatsHost(auto: auto, enabled: showsAuto, refresh: refresh) { openCloudMachines() })
            .task(id: Refresh(live: shell.live.map(ObjectIdentifier.init), revision: refresh)) {
                shell.cloudMacID = scope.attention == nil ? macID : nil
                failed = false
                guard let live = shell.live else { return }
                if let attention = scope.attention {
                    let found = await CloudChatAttentionResolver.find(macIDs: scope.macs, attention: attention) { id in
                        try await readDirectory(on: id, live: live)
                    }
                    if !Task.isCancelled, let found { selectedLocation = found }
                } else if let macID {
                    _ = try? await readDirectory(on: macID, live: live)
                }
            }
        }
    }

    private struct Refresh: Hashable {
        let live: ObjectIdentifier?
        let revision: Int
    }

    /// The existing place to make a Cloud machine: Settings → Cloud Machines.
    private func openCloudMachines() {
        shell.cloudChats = nil
        shell.tab = .settings
        shell.settingsPath = [.cloudMachines]
    }

    /// Capture the account's handle before awaiting the Mac. Only a complete, authenticated reply
    /// replaces this particular Mac's directory, even when a push searched several Macs.
    private func readDirectory(on id: String, live: LiveCoordinator) async throws -> [CloudChatMachine] {
        guard shell.auth.user?.id == scope.account, shell.store.activeTeamID == scope.team else { throw CancellationError() }
        let cache = shell.auth.lastKnownList(screen: "cloud-chats", teamID: scope.team, context: [id])
        do {
            let machines = try await live.cloudMachines(on: id)
            try Task.checkCancellation()
            guard shell.auth.user?.id == scope.account, shell.store.activeTeamID == scope.team else { throw CancellationError() }
            directories[id] = machines
            cache?.save(machines)
            return machines
        } catch {
            if !Task.isCancelled, !(error is CancellationError) { failed = true }
            throw error
        }
    }
}

/// No Mac to reach Cloud chats through. Cloud chats reach the phone only
/// through a paired online Mac, so the one action opens Settings → Devices,
/// where a Mac is paired (SPEC 7.2, "Workspaces, no Macs").
struct CloudChatsConnectMac: View {
    let connect: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("Connect your Mac", systemImage: "desktopcomputer")
        } description: {
            Text("Cloud chats open through a Mac signed in to this account.")
        } actions: {
            PrimaryCapsule("Connect a Mac", size: .inline, action: connect)
                .accessibilityIdentifier("cloudChats.connectMac")
        }
    }
}

/// A Cloud list's or machine's wait, drawn only once it has lasted ``QuietStatusGate/threshold``
/// (the shared 10 s `connectionQuietMs` of schemas/notice-timing): a connect that answers inside it
/// goes straight from nothing to the list (Leo, 2026-11-14: "i also want all our connectivity stuff
/// to shut up and load faster/percievably load faster"). A failure, which has Retry, never waits:
/// it is its own view. One gate per wait, ended with the view. Only with Settings → Transport →
/// Quiet Cloud Connections on (off by default); off draws the wait at once, as before.
struct CloudChatsComingUp<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @State private var gate = QuietStatusGate()
    @AppStorage(CmuxMobilePreferences.Key.quietCloudConnect) private var quiet = CmuxMobilePreferences.defaultQuietCloudConnect

    var body: some View {
        Group {
            if !quiet || gate.isShown { content() } else { Color.clear.frame(height: 1).accessibilityHidden(true) }
        }
        .onAppear { gate.update(down: true) }
        .onDisappear { gate.update(down: false) }
    }
}

/// How long the phone waits for a Cloud machine's chats before it says why it
/// stopped: the paired link's 20 s (`cloudLink`) plus the chat channel's first
/// request (`AcpmuxHub.bind`, 20 s).
let cloudConnectBudget: Duration = .seconds(40)

/// The wait for a Cloud machine's chats: what it waits on (the machine, through
/// which Mac) and how long it can take, counted up once past 5 s (SPEC 6, "Working · 12s").
struct CloudChatsConnecting: View {
    let machine: String
    let mac: String
    let since: Date

    var body: some View {
        VStack(spacing: 6) {
            CmuxSpinner(label: Text("Connecting to \(machine) through \(mac)…"))
                .placeholderBound("cloud.chat.connecting", .milliseconds(0))
            // The text is "Up to 40 s" for the first 5 s: no redraw until it counts.
            TimelineView(ElapsedTextSchedule(since: since, quietSeconds: 5)) { context in
                let elapsed = Int(context.date.timeIntervalSince(since))
                Text(elapsed < 5 ? "Up to \(cloudConnectBudget.components.seconds) s"
                                 : "\(elapsed) s · up to \(cloudConnectBudget.components.seconds) s")
                    .font(CmuxMobileTheme.standard.type.meta)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 20)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("cloudChats.connecting")
    }
}

/// The connect failed or ran past `cloudConnectBudget`: the cause, then Retry.
struct CloudChatsConnectFailed: View {
    let cause: String
    let retry: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("Couldn't connect", systemImage: "cloud")
        } description: {
            Text(cause)
        } actions: { RetryButton { retry() } }
        .accessibilityIdentifier("cloudChats.connectFailed")
    }
}

/// What the Cloud chat list's read depends on.
private struct ListRead: Equatable {
    let ready: Bool
    let revision: Int
    let shown: Int
    let retry: Int
}

private struct CloudMachineChatsScreen: View {
    let live: LiveCoordinator?
    let macID: String
    let machine: CloudChatMachine
    let macName: String
    let preferredSession: String?
    private let cachedList: LastKnownList?
    @Environment(\.scenePhase) private var scenePhase
    @State private var relay: CloudChatRelay?
    @State private var selectedSession: String?
    @State private var error: String?
    @State private var refresh = 0
    @State private var connectingSince = Date.now
    /// The relay was not ready within `cloudConnectBudget`.
    @State private var timedOut = false
    @State private var openedPreferred = false
    @State private var starting = false
    @State private var startFailed = false
    @State private var startError = ""
    /// How many of the machine's chats the list draws, newest first (a page more as the reader nears
    /// the end, on the shared ``PagedList``). Kept over a reconnect.
    @State private var shown = CloudChatList.pageSize
    /// The `shown` the drawn page was read for: below `shown`, a page more is on its way.
    @State private var pageShown = 0
    /// The last list read failed: keep the last page and offer Retry.
    @State private var listError: String?
    /// The last read of a page more failed: the list's end offers Try Again.
    @State private var moreError: String?
    /// Retry and pull to refresh read the list again.
    @State private var listRetry = 0
    @State private var listRequest = 0
    /// nil until this account, team, Mac and machine have returned a valid page.
    @State private var page: CloudChatList.CachedPage?
    @State private var listed: CloudChatList.Listed?
    @State private var loadedOlder = false

    init(live: LiveCoordinator?, macID: String, machine: CloudChatMachine, macName: String,
         preferredSession: String?, cachedList: LastKnownList?) {
        self.live = live
        self.macID = macID
        self.machine = machine
        self.macName = macName
        self.preferredSession = preferredSession
        self.cachedList = cachedList
        if let cached = cachedList?.read(CloudChatList.CachedPage.self) {
            let rows = Array(cached.rows.prefix(CloudChatList.pageSize))
            _page = State(initialValue: .init(rows: rows, hasOlder: false))
            _pageShown = State(initialValue: CloudChatList.pageSize)
        }
    }

    var body: some View {
        Group {
            if relay?.isRetired == true {
                ContentUnavailableView("Chat unavailable", systemImage: "bubble.left")
            } else if let relay, relay.hub.isReady,
                      CloudChatList.preferredUnavailable(preferredSession, sessions: relay.hub.sessions,
                                                         listWhole: relay.hub.listWhole, opened: openedPreferred) {
                ContentUnavailableView("Chat unavailable", systemImage: "bubble.left",
                                       description: Text("This chat is no longer listed on this Cloud machine."))
            } else if page == nil, relay?.hub.isReady != true, let cause = failure {
                CloudChatsConnectFailed(cause: cause) { refresh += 1 }
            } else if page == nil, relay?.hub.isReady != true {
                CloudChatsConnecting(machine: machine.name, mac: macName, since: connectingSince)
            } else if let page {
                // The chats on the shared infinite-scroll list: a page more is read as the reader
                // nears the end (no Show Older Chats button), and a page that lands never moves
                // the row being read.
                let ready = relay?.hub.isReady == true
                let state = CloudChatsListState(
                    rows: page.rows.map { CloudChatsListItem($0, current: relay?.hub.sessions[$0.id], ready: ready) },
                    hasOlder: page.hasOlder, pageShown: pageShown, shown: shown, failure: moreError)
                CloudMachineChatsList(state: state, shown: $shown, select: { selectedSession = $0 },
                                      retry: { moreError = nil; listRetry += 1 }, refresh: { await refreshList() },
                                      waitsForScroll: true)
                    .safeAreaInset(edge: .top, spacing: 0) { notices(listErrorOnTop: !state.readsOlder) }
            } else {
                // Nothing read yet for this machine: what to say, if anything, and no rows.
                List {
                    if let line = topLine(listErrorOnTop: true) { topLineViews(line) }
                }
                .refreshable { await refreshList() }
            }
        }
        .background(theme.colors.bg.color.ignoresSafeArea())
        .navigationTitle(machine.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Reconnect", systemImage: "arrow.clockwise") { refresh += 1 }
            }
            ToolbarItem(placement: .primaryAction) {
                Button("New Chat", systemImage: "square.and.pencil") { startChat() }
                    .disabled(starting || relay?.hub.isReady != true)
                    .accessibilityIdentifier("cloudChats.new")
            }
        }
        .alert("Couldn't start the chat", isPresented: $startFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(startError)
        }
        .navigationDestination(item: $selectedSession) { sessionID in
            if let store = relay?.store(sessionID: sessionID) {
                AgentChatScreen(store: store)
            } else {
                ContentUnavailableView("Chat unavailable", systemImage: "bubble.left")
            }
        }
        .task(id: refresh) {
            timedOut = false
            connectingSince = .now
            try? await Task.sleep(for: cloudConnectBudget)
            guard !Task.isCancelled, relay?.hub.isReady != true else { return }
            timedOut = true
        }
        .task(id: refresh) {
            error = nil
            do {
                guard let live else { error = "Connect your Mac."; return }
                relay = try await live.cloudChats(on: macID, machine: machine)
            } catch {
                guard !Task.isCancelled else { return }
                self.error = "Couldn't connect. Try again."
            }
        }
        // acpmux picks the page and the phone sorts it; a change of the hub's list reads it again (the last
        // page stays drawn meanwhile, and after a failed read until the next change).
        .task(id: ListRead(ready: relay?.hub.isReady == true, revision: relay?.hub.listRevision ?? 0,
                           shown: shown, retry: listRetry)) {
            guard let hub = relay?.hub, hub.isReady else { return }
            await readList(hub, settle: listed != nil)
        }
        // placeholder-ok: a New Chat the user tapped is starting; there is no chat to show yet.
        .overlay { if starting { CmuxSpinner(label: Text("Starting chat…")) } }
        // Wake on intent: the app became active (the phone unlocked) with this machine's chats in
        // front, so a paused machine starts waking before the first key (`CloudWakeOnIntent`).
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            Task { await CloudWakeOnIntent.shared.hint(machine, signal: "unlock") }
        }
        // The preferred chat opens once it is listed: with the first page, or with a later one.
        .onChange(of: relay?.hub.isReady == true && preferredSession.flatMap { relay?.hub.sessions[$0] } != nil, initial: true) { _, ready in
            guard ready, !openedPreferred, let preferredSession,
                  relay?.hub.sessions[preferredSession]?.peer == nil,
                  relay?.hub.sessions[preferredSession] != nil else { return }
            openedPreferred = true
            selectedSession = preferredSession
        }
    }

    /// A failed read keeps the last page visible and offers Retry.
    private func readList(_ hub: AcpmuxHub, settle: Bool, reset: Bool = false) async {
        listRequest += 1
        let request = listRequest
        let asked = shown
        let cursor = !reset && asked > pageShown ? listed?.nextCursor : nil
        if settle, cursor == nil { try? await Task.sleep(for: .milliseconds(250)) }
        guard !Task.isCancelled, request == listRequest, hub === relay?.hub else { return }
        do {
            let reply = try await CloudChatList.read(hub, after: cursor)
            guard !Task.isCancelled, request == listRequest, hub === relay?.hub else { return }
            var result = listed ?? reply
            if cursor != nil {
                result.append(reply)
                loadedOlder = true
            } else if loadedOlder {
                result.updateFront(reply)
            } else {
                result = reply
                loadedOlder = false
            }
            listed = result
            let snapshot = CloudChatList.CachedPage(rows: result.sessions(in: hub).map(CloudChatList.CachedRow.init),
                                                    hasOlder: result.hasOlder)
            self.page = snapshot
            pageShown = asked
            listError = nil
            moreError = nil
            if cursor == nil {
                cachedList?.save(CloudChatList.CachedPage(rows: reply.sessions(in: hub).map(CloudChatList.CachedRow.init),
                                                        hasOlder: reply.hasOlder))
            }
        } catch {
            guard !Task.isCancelled, request == listRequest, hub === relay?.hub else { return }
            // A page more that failed says so at the list's end (Try Again); a failed read of the
            // chats drawn says so over them.
            if cursor != nil {
                moreError = "Couldn't load older chats."
            } else {
                listError = "Couldn't load chats. Try again."
            }
        }
    }

    /// Pull to refresh: the list read again on a live link, else the machine connected again.
    private func refreshList() async {
        if let hub = relay?.hub, hub.isReady { await readList(hub, settle: false, reset: true) }
        else { refresh += 1 }
    }

    /// What shows over the chats, if anything: a failed read of the list (a failed page more is the
    /// end's instead) or why the connect stopped, each with Retry.
    @ViewBuilder private func notices(listErrorOnTop: Bool) -> some View {
        if let line = topLine(listErrorOnTop: listErrorOnTop) {
            VStack(spacing: 8) { topLineViews(line) }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(theme.colors.bg.color)
        }
    }

    /// The line over the chats: a failed list read on a live link, or why the connect stopped.
    private enum TopLine: Equatable {
        case listFailed(String)
        case connectFailed(String)
    }

    private func topLine(listErrorOnTop: Bool) -> TopLine? {
        if relay?.hub.isReady == true {
            return listErrorOnTop ? listError.map(TopLine.listFailed) : nil
        }
        return failure.map(TopLine.connectFailed)
    }

    @ViewBuilder private func topLineViews(_ line: TopLine) -> some View {
        switch line {
        case let .listFailed(cause):
            Text(cause).foregroundStyle(.secondary)
            // retry-prompt-ok: a list read that failed on a live link has no automatic redo; reading it is the person's call
            Button("Retry") { listRetry += 1 }
        case let .connectFailed(cause):
            Text(cause).foregroundStyle(.secondary)
            Button("Retry") { refresh += 1 }
        }
    }

    /// Why the connect stopped, naming the step that did not answer; nil while it may still finish.
    private var failure: String? {
        if error != nil { return "\(macName) didn't reach \(machine.name). Check that the Mac is awake and online." }
        if relay?.error != nil || relay?.hub.lastError != nil { return "\(machine.name) didn't open its chats through \(macName)." }
        if timedOut { return "No answer from \(machine.name) through \(macName) in \(cloudConnectBudget.components.seconds) s." }
        return nil
    }

    /// The new chat opens as soon as the machine started it; the Mac shows the same tab.
    private func startChat() {
        guard let relay, !starting else { return }
        starting = true
        Task {
            defer { starting = false }
            do {
                selectedSession = try await relay.startChat()
            } catch {
                startError = (error as? CloudChatStartError)?.message ?? "Try again."
                startFailed = true
            }
        }
    }
}

/// A Cloud machine's chats on the shared infinite-scroll list (``PagedList``, verify/paged-list.md),
/// in acpmux's order: a page more is read as the reader nears the end (no Show Older Chats button),
/// and rows that land or move never shift the row being read. While a page more is read the end
/// spins; if that read failed, the end offers Try Again. Apart from the screen, so its DEBUG gallery
/// (``CloudChatsGallery``) draws the same view on fixed chats.
struct CloudMachineChatsList: View {
    let rows: [CloudChatsListItem]
    let edge: PagedListEdge
    let hasOlder: Bool
    /// How many chats show; a page more when the reader nears the end.
    @Binding var shown: Int
    /// The `shown` this list was drawn with: the list asks on every scroll step near the end, and
    /// one drawn list adds one page.
    let drawnShown: Int
    let select: @MainActor (String) -> Void
    /// The end's Try Again: the page more is read again.
    let retry: @MainActor () -> Void
    /// Pull to refresh (nil: none).
    var refresh: (@MainActor () async -> Void)?
    var probe: PagedListProbe?
    var waitsForScroll: Bool

    init(state: CloudChatsListState, shown: Binding<Int>, select: @escaping @MainActor (String) -> Void,
         retry: @escaping @MainActor () -> Void, refresh: (@MainActor () async -> Void)? = nil,
         probe: PagedListProbe? = nil, waitsForScroll: Bool = false) {
        rows = state.rows
        edge = state.edge
        hasOlder = state.hasOlder
        _shown = shown
        drawnShown = shown.wrappedValue
        self.select = select
        self.retry = retry
        self.refresh = refresh
        self.probe = probe
        self.waitsForScroll = waitsForScroll
    }

    var body: some View {
        let list = PagedList(direction: .down, items: rows, phase: .loaded, edge: edge,
                             loadMore: { showMore() }, retry: { retry() }) { item in
            Button { select(item.id) } label: {
                CloudChatRow(item: item)
            }
            .buttonStyle(.cmuxPressFill)
            .disabled(!item.openable)
            .accessibilityIdentifier("cloudChats.row.\(item.id)")
        } empty: {
            ContentUnavailableView("No chats", systemImage: "bubble.left",
                                   description: Text("Tap New Chat to start one on this Cloud machine."))
        }
        .pagedIdentifier("cloudChats.list")
        .pagedProbe(probe)
        .pagedWaitForScrollBeforeReadingOlder(waitsForScroll)
        if let refresh { list.pagedRefresh(refresh) } else { list }
    }
}

/// The adapter between a Cloud machine's chats and their list: the chats drawn (the page acpmux
/// sent for `pageShown`), whether older ones follow, whether a page more is on its way, and the
/// list's edge. The screen makes it from its acpmux page, the gallery from fixed chats.
struct CloudChatsListState: Equatable {
    let rows: [CloudChatsListItem]
    let hasOlder: Bool
    /// A page more was asked for (`shown` past `pageShown`) and has not landed: its read runs, or failed.
    let readsOlder: Bool
    let edge: PagedListEdge

    init(rows: [CloudChatsListItem], hasOlder: Bool, pageShown: Int, shown: Int, failure: String?) {
        self.rows = rows
        self.hasOlder = hasOlder
        readsOlder = hasOlder && shown > pageShown
        edge = CloudChatList.edge(hasOlder: hasOlder, readingMore: readsOlder, failure: failure)
    }
}

extension CloudMachineChatsList {
    /// One page more of the chats, once per drawn list.
    func showMore() {
        let next = drawnShown + CloudChatList.pageSize
        if hasOlder, shown < next { shown = next }
    }
}

/// One Cloud chat as its row draws it (the row's height is cached per value).
struct CloudChatsListItem: Identifiable, Equatable {
    let id: String
    let title: String
    let prompt: String?
    /// A tap opens the chat: the link is live and the hub lists it as this machine's own.
    let openable: Bool

    init(id: String, title: String, prompt: String?, openable: Bool = true) {
        self.id = id
        self.title = title
        self.prompt = prompt
        self.openable = openable
    }

    /// A row of acpmux's page, as the hub knows the chat now (the watch keeps it current), else as
    /// the page sent it.
    init(_ row: CloudChatList.CachedRow, current: AcpmuxSession?, ready: Bool) {
        self.init(id: row.id, title: current?.displayName ?? row.displayName,
                  prompt: (current?.lastPrompt ?? row.lastPrompt).flatMap { $0.isEmpty ? nil : $0 },
                  openable: ready && current != nil && current?.peer == nil)
    }
}

struct CloudChatRow: View {
    let item: CloudChatsListItem

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(item.title)
                .font(theme.type.rowTitle)
                .foregroundStyle(theme.colors.label.color)
            if let prompt = item.prompt {
                Text(prompt)
                    .font(theme.type.rowSubtitle)
                    .foregroundStyle(theme.colors.label2.color)
                    .lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .contentShape(.rect)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color(uiColor: .separator)).frame(height: 1 / 3).padding(.leading, 16)
        }
        .accessibilityElement(children: .combine)
    }
}
#endif
