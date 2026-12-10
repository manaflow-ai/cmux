#if os(iOS)
import CmuxConversationCore
import CmuxMobileAgentChat
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI
import UIKit

private let theme = CmuxMobileTheme.standard

/// The Chief tab: the conversation with the person's main Chief, the tab's root (Aziz,
/// 2026-12-06: "home tab on iOS will turn into Chief and it will simply be a single conversation
/// of the main chief"). It replaced Home, the list of the Mac's conversations.
///
/// The main Chief is ``ChiefSources/primary``: the Chief of the Mac this phone is focused on (each
/// Mac runs its own, and the Mac's Home always opens its own Chief), or the account's Cloud Chief
/// once Cloud comes back to the iPhone (``CloudGate``). With more than one Mac, the header's "…"
/// menu picks whose Chief this is ("Chief on"); it also lists the Mac's other Chiefs and opens New
/// Message, which addresses every Chief and the agent chats. What stands between the person and
/// Chief (the link to the Mac, no Mac yet, Chief not started there) is the screen's top toast.
public struct ChiefHome: View {
    let store: AppStore
    let sources: ChiefSources
    let feed: MacHomeFeed
    /// The Mac filter, shared with Workspaces (remembered per team): here it picks whose Chief shows.
    let macFilter: MacFilter
    /// Live: choosing a Mac links it and moves Chief to it.
    let selectMac: ((String) -> Void)?
    let reconnect: ((String) async -> Void)?
    /// New Message's "Invite … to <team>": invites the email to the active team.
    let inviteToTeam: ((String) -> Void)?
    /// The focused Mac's link as the app's top toast says it (Workspaces' banner), nil when it is up.
    let linkNotice: @MainActor () -> PageNotice?
    /// The leading circle: the team drawer.
    let openTeams: () -> Void
    /// No Mac yet: where the steps to connect one are (Workspaces' Connect your Mac).
    let openSetUp: (() -> Void)?
    /// Opens a conversation over Chief (another Chief, an agent chat) or comes back to it.
    let open: (HomeConversationRoute) -> Void
    @State private var macText = MacFilterMemo()
    /// The New Chief name prompt is up (New Message's New Chief, where the account can make one).
    @State private var namingChief = false
    @State private var newChiefName = ""

    public init(store: AppStore, sources: ChiefSources = .shared, feed: MacHomeFeed = .shared, macFilter: MacFilter = MacFilter(),
                reconnect: ((String) async -> Void)? = nil, selectMac: ((String) -> Void)? = nil,
                inviteToTeam: ((String) -> Void)? = nil, linkNotice: @escaping @MainActor () -> PageNotice? = { nil },
                openTeams: @escaping () -> Void, openSetUp: (() -> Void)? = nil,
                open: @escaping (HomeConversationRoute) -> Void) {
        self.store = store
        self.sources = sources
        self.feed = feed
        self.macFilter = macFilter
        self.reconnect = reconnect
        self.selectMac = selectMac
        self.inviteToTeam = inviteToTeam
        self.linkNotice = linkNotice
        self.openTeams = openTeams
        self.openSetUp = openSetUp
        self.open = open
    }

    /// The main Chief.
    private var session: ChiefSession { sources.primary }

    /// The listed Macs (every cmux build as its own Mac: ``MacRoster``).
    private var macs: [MacDevice] { macText.roster(store.activeTeam).visible }

    private var labels: HomeMacLabels {
        HomeMacLabels(macs: macs, scope: macFilter.scope(in: store.activeTeam), accountMacs: MacRoster.accountMacs(store.teams))
    }

    /// The Mac whose Chief shows: the one the Mac's list came from, else the Mac Chief's.
    private var homeMacID: String? { feed.macID ?? sources.mac.macID }

    /// Where the Mac Chief runs, as its tag names it.
    private var macTag: String? {
        labels.chiefDetail(place: .mac, macID: homeMacID, macName: sources.mac.macName)
    }

    public var body: some View {
        #if DEBUG
        let _ = ChiefBarTrace.mark("home body")
        #endif
        let session = session
        ChiefConversationScreen(session: session, compose: composer(session),
                                root: ChiefRootChrome(openTeams: openTeams, menu: { menuItems() }, notice: { notice }))
            // The screen names the tab for VoiceOver and the back menu of what is pushed over it.
            .navigationTitle(String(localized: "Chief"))
            .navigationDestination(for: ChiefRoute.self) { route in
                // The other Chief (the Mac's while the Cloud Chief is the main one): the main one is the root.
                let chief = sources.session(for: route.place)
                ChiefConversationScreen(session: chief, compose: composer(chief), focusesComposer: route.focusesComposer)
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
            // The Mac's list as this phone last read it, until the Mac answers: its other Chiefs for
            // the "…" menu and New Message, and where a notification about one of them goes.
            .onChange(of: homeMacID, initial: true) { _, macID in
                if let macID { feed.showKeptRows(of: macID) }
            }
            // Back on Chief: read the Cloud Chiefs again (one may be archived or deleted elsewhere), and the Mac's list.
            .task {
                // The root appears as a back swipe to it begins, before the swipe is decided: its
                // reads wait for that push or pop to end, and a cancelled swipe (which cancels this
                // task) reads nothing. A read's answer that redraws the root mid swipe sets its bar
                // items under the finger, and UIKit then leaves them on the bar over the page that
                // stayed (the root's Teams and "…" over Chief's info page, 2026-12-10).
                await NavigationTransitions.shared.settled()
                #if DEBUG
                ChiefBarTrace.mark("home task reads cancelled=\(Task.isCancelled)")
                #endif
                guard !Task.isCancelled else { return }
                sources.recheck()
                feed.refresh()
                // After Chief's first frames, and after the motion that brought it in (sign-in, setup's
                // end): New Message's views, so its tap only presents.
                await Task.yield()
                HomeNewMessage.prewarmWhenStill()
            }
            // The system's own alert look (blue Create, white text).
            .background {
                Color.clear
                    .alert("New Chief", isPresented: $namingChief) {
                        TextField("Name", text: $newChiefName)
                            // Names and prompts are code-like: no autocorrect, no capitals (full verify D5).
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .accessibilityIdentifier("chief.newChief.name")
                        Button("Cancel", role: .cancel) {}
                        Button("Create") {
                            let name = newChiefName
                            Task { await sources.createChief(named: name) }
                        }
                        .accessibilityIdentifier("chief.newChief.create")
                        .keyboardShortcut(.defaultAction)
                    } message: {
                        Text("A new Cloud Chief with its own conversation and memory.")
                    }
                    .tint(nil)
            }
    }

    // MARK: The top toast

    /// What stands between the person and Chief, one at a time (``ChiefNotice``).
    private var notice: PageNotice? {
        let noMac = store.teamDataState == .loaded && store.activeTeam?.macs.isEmpty == true && !store.showsReviewDemo
        var unavailable: String?
        var retrying = false
        if case let .unavailable(reason, isRetrying)? = session.barItem {
            unavailable = reason
            retrying = isRetrying
        }
        switch ChiefNotice.make(link: linkNotice() != nil, noMac: noMac, unavailable: unavailable,
                                retrying: retrying, canRetry: session.canRetryConnecting) {
        case .link: return linkNotice()
        case .noMac:
            return PageNotice(.page(String(localized: "mobile.chief.tab.noMac", defaultValue: "Connect your Mac to talk to Chief.", bundle: .module), symbol: "desktopcomputer", id: "chief.noMac",
                                    action: openSetUp.map { _ in (title: String(localized: "mobile.chief.tab.setUp", defaultValue: "Set Up", bundle: .module), id: "chief.noMac.setUp") }),
                              action: openSetUp)
        case let .unavailable(reason, retrying, canRetry):
            let session = session
            // retry-prompt-ok: Chief opens again on its own with each new link; this one follows what the reason asks of the person on the Mac (open or update cmux there)
            return PageNotice(.page(reason, symbol: ToastSymbol.warning, spinner: retrying, id: "chief.unavailable",
                                    action: canRetry ? (title: String(localized: "Try Again"), id: "chief.unavailable.retry") : nil),
                              action: { session.retryConnecting() })
        case nil: return nil
        }
    }

    // MARK: The "…" menu

    /// The Chief tab's own items at the top of the header's "…" menu: New Message, the Mac's other
    /// Chiefs (subchiefs), and with more than one Mac, whose Chief this is.
    private func menuItems() -> [UIMenuElement] {
        var items: [UIMenuElement] = [
            UIAction(title: String(localized: "New Message"), image: UIImage(systemName: "square.and.pencil")) { _ in
                newMessage().present()
            },
        ]
        // Each with its last message under the name, as in Conversations: two Chiefs may share a name.
        let chiefs = otherChiefs.map { other in
            UIAction(title: other.title, subtitle: other.preview.isEmpty ? nil : other.preview,
                     image: UIImage(systemName: "bubble.left")) { _ in open(other.route) }
        }
        if !chiefs.isEmpty {
            items.append(UIMenu(title: String(localized: "mobile.chief.tab.otherChiefs", defaultValue: "Other Chiefs", bundle: .module), options: .displayInline, children: chiefs))
        }
        if feed.rows?.contains(where: { $0.kind != .chief }) == true {
            // The Mac's other conversations (with agents, channels, groups), in the Mac's list order:
            // built when the submenu opens, so a long list costs nothing until it is wanted.
            let list = UIDeferredMenuElement.uncached { completion in completion(conversationItems()) }
            items.append(UIMenu(title: String(localized: "mobile.chief.tab.conversations", defaultValue: "Conversations", bundle: .module), image: UIImage(systemName: "bubble.left.and.bubble.right"),
                                children: [list]))
        }
        if macs.count > 1 {
            let entries = macText.entries(MacFilterMemo.Input(macs: macs, connection: store.macConnection, linkStatus: store.macLinkStatus,
                                                              live: store.tracksMacData, now: MinuteClock.shared.now))
            let choices = entries.map { mac in
                UIAction(title: mac.title, subtitle: mac.detail, image: UIImage(systemName: "desktopcomputer"),
                         state: homeMacID == mac.id ? .on : .off) { _ in selectHome(mac.id) }
            }
            items.append(UIMenu(title: String(localized: "mobile.chief.tab.chiefOn", defaultValue: "Chief on", bundle: .module), options: .displayInline, children: choices))
        }
        return [UIMenu(options: .displayInline, children: items)]
    }

    /// The Mac's conversations other than its Chiefs, as the Mac's list orders them (pinned first,
    /// then newest first), each opening that conversation over Chief.
    private func conversationItems() -> [UIMenuElement] {
        let list = MacHomeList(feed.rows ?? [])
        return (list.pinned + list.rows).filter { $0.kind != .chief }.map { row in
            let route = MacConversationRoute(conversationID: row.id, chief: row.chief, title: row.title)
            return UIAction(title: row.title, subtitle: row.preview.isEmpty ? nil : row.preview,
                            image: UIImage(systemName: row.unreadCount > 0 ? "circlebadge.fill" : "bubble.left")) { _ in open(.mac(route)) }
        }
    }

    /// The Chiefs of the Mac's list other than the main one (its subchiefs), and the Mac Chief while
    /// the main Chief is the Cloud's, each with its last message and where a tap goes.
    private var otherChiefs: [(title: String, preview: String, route: HomeConversationRoute)] {
        var others: [(title: String, preview: String, route: HomeConversationRoute)] = []
        for row in feed.rows ?? [] where row.kind == .chief {
            if isMacChief(row) {
                if sources.mac !== session { others.append((row.title, row.preview, .chief(.mac))) }
            } else {
                others.append((row.title, row.preview, .mac(MacConversationRoute(conversationID: row.id, chief: row.chief, title: row.title))))
            }
        }
        return others
    }

    /// The Mac Chief's own conversation: the one its session holds, else the one the Mac's list names.
    private func isMacChief(_ row: MacHomeRow) -> Bool {
        row.id == sources.mac.conversationID || (sources.mac.conversationID == nil && row.id == feed.macChiefID)
    }

    /// Chief on another Mac: that Mac is linked and focused, and its Chief shows.
    private func selectHome(_ id: String) {
        guard let team = store.activeTeam, id != homeMacID else { return }
        theme.haptics.selection()
        withAnimation(theme.motion.smooth.animation.unlessReduceMotion) { macFilter.select(.mac(id), in: team.id) }
        if macs.contains(where: { $0.id == id && $0.isOnline }) { selectMac?(id) }
    }

    // MARK: New Message

    /// The Chief conversation's composer: Forward opens New Message.
    private func composer(_ chief: ChiefSession) -> ChiefComposer {
        let composer = ChiefComposer(store: store, session: chief, open: open)
        composer.newMessage = { newMessage() }
        return composer
    }

    private func newMessage() -> HomeNewMessage {
        HomeNewMessage(context: HomeNewMessage.Context(
            store: store, sources: sources, feed: feed, open: open,
            snapshot: { newMessageSnapshot() }, newChief: newChiefAction, inviteToTeam: inviteToTeam
        ))
    }

    /// Every Chief the Mac's list and the Cloud name, through the Mac's own rule (``HomeChiefs``).
    private var chiefs: HomeChiefs {
        let names = sources.serverNames
        return HomeChiefs(macRows: feed.rows, macChief: sources.mac.conversationID ?? feed.macChiefID,
                          cloud: sources.isCloudReady ? sources.cloudChiefs : [], open: sources.cloudChief,
                          serverName: { names[$0] })
    }

    /// Who New Message lists, as the Mac's list draws them: the Chiefs, main first (``HomeChiefs``:
    /// the Mac's rule), each tagged ("Chief · Main · Cloud", "Chief · <Mac>"); the agent chats of
    /// the active workspaces for typed text. The team is read by New Message.
    private func newMessageSnapshot() -> HomeRecipientSnapshot {
        let chiefWord = String(localized: "Chief")
        func line(_ tag: String?) -> String { [chiefWord, tag].compactMap { $0 }.joined(separator: " \u{00B7} ") }
        func entry(_ id: String, _ name: String, _ avatar: String, _ detail: String,
                   _ kind: HomeRecipientEntry.Kind, _ activity: Date?) -> HomeRecipientEntry {
            HomeRecipientEntry(contact: ConversationContact(id: id, name: name, initials: avatar, colorHex: "#636366",
                                                            handles: [HomeNewMessageDirectory.cmuxHandle], detail: detail),
                               kind: kind, activity: activity)
        }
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
        for row in feed.rows ?? [] where row.kind == .chief {
            let tag = line(list.tag(for: row.id, macName: macTag))
            if isMacChief(row) {
                listsMacChief = true
                chiefs.append((row.id, entry("chief:mac", row.title, sources.mac.avatar, tag, .chief(.mac), row.activityAt)))
            } else {
                chiefs.append((row.id, entry("chief:mac:\(row.id)", row.title, homeInitials(row.title), tag,
                                             .macChief(MacConversationRoute(conversationID: row.id, chief: row.chief, title: row.title)),
                                             row.activityAt)))
            }
        }
        if !listsMacChief, feed.rows == nil, sources.mac.macName != nil || !sources.isCloudReady {
            // The Mac's list is not in yet: its Chief stays reachable.
            let id = sources.mac.conversationID ?? feed.macChiefID
            chiefs.append((id, entry("chief:mac", chiefWord, sources.mac.avatar, line(list.tag(for: id, macName: macTag) ?? macTag),
                                     .chief(.mac), sources.mac.lastMessage?.sentAt)))
        }
        var tabs: [HomeRecipientEntry] = []
        // Only a workspace with an agent tab has its tabs read (the rest may wait on disk).
        for workspace in store.activeWorkspaces where workspace.tabStubs.contains(where: { $0.kind == .agent }) {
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
            // People (a teammate, an address, an invite) are messaged through the Cloud: none on the
            // iPhone for now (CloudGate), so New Message addresses the Mac's Chiefs and agent chats only.
            teamName: inviteToTeam == nil || !CloudGate.enabled ? nil : team.flatMap { $0.id.hasPrefix("personal-") ? nil : $0.name },
            canCreateChief: newChiefAction != nil, canInvite: CloudGate.enabled,
            openCloudChiefAgent: sources.cloudChief?.id
        )
    }

    /// The Cloud Chief's own name once it is the main one.
    private var primaryName: String {
        if let chief = sources.cloudChief, !chief.displayName.isEmpty { return chief.displayName }
        return String(localized: "Chief")
    }

    /// New Chief only where this service answered a Chief brain route.
    private var newChiefAction: (() -> Void)? {
        guard sources.brainsAvailable else { return nil }
        return {
            newChiefName = String(localized: "Chief")
            namingChief = true
        }
    }
}

/// Where the Chief tab goes for a conversation it is asked to open: the main Chief is the tab's
/// root, so opening it (from New Message, a row of the "…" menu, a link) comes back to the root
/// instead of pushing a second copy of it; every other conversation is pushed over it.
public enum ChiefTabStep: Equatable {
    /// Back to the root conversation; with the composer focused for a route that composes.
    case root(focusesComposer: Bool)
    case chief(ChiefRoute)
    case agent(AgentChatDestination)
    case mac(MacConversationRoute)
    case cloud(CloudConversationRoute)
    /// Nothing to open (a Cloud conversation while Cloud is off on the iPhone).
    case none

    public static func make(_ route: HomeConversationRoute, primary: ChiefRoute.Place, cloudEnabled: Bool = CloudGate.enabled) -> ChiefTabStep {
        switch route {
        case let .chief(place): place == primary ? .root(focusesComposer: false) : .chief(ChiefRoute(place: place))
        case let .chiefComposing(place):
            place == primary ? .root(focusesComposer: true) : .chief(ChiefRoute(focusesComposer: true, place: place))
        case let .agent(destination): .agent(destination)
        case let .mac(conversation): .mac(conversation)
        case let .cloud(conversation): cloudEnabled ? .cloud(conversation) : .none
        }
    }
}

/// Which one thing the Chief tab's top toast says, most pressing first: the link to the focused Mac
/// (the app's own toast, as Workspaces shows it), then no Mac to run Chief on, then Chief not
/// reachable on a linked Mac (refused, not started; with Try Again when the channel can be opened
/// again). Nothing while Chief answers.
enum ChiefNotice: Equatable {
    case link
    case noMac
    case unavailable(reason: String, retrying: Bool, canRetry: Bool)

    static func make(link: Bool, noMac: Bool, unavailable: String?, retrying: Bool, canRetry: Bool) -> ChiefNotice? {
        if link { return .link }
        if noMac { return .noMac }
        if let unavailable { return .unavailable(reason: unavailable, retrying: retrying, canRetry: canRetry && !retrying) }
        return nil
    }
}
#endif
