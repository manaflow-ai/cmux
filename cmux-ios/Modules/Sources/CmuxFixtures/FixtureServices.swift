import CmuxDomain
import Foundation
import Observation

/// An in-memory session. Signing in with any method works after `latency`, and so do inviting,
/// creating a team and joining one.
@MainActor
@Observable
public final class FixtureSession: SessionService {
    public private(set) var state: SessionState
    public let methods: [SignInMethod]
    public private(set) var teams: [Team]
    public private(set) var activeTeamID: Team.ID?
    public private(set) var teamsPhase: LoadPhase
    public let teamCapabilities: TeamCapabilities = [.invite, .membership]
    /// Every invitation sent, for tests.
    public private(set) var invitations: [(email: String, team: Team.ID)] = []
    @ObservationIgnored public var latency: Duration
    @ObservationIgnored public var signInFailure: UserFacingError?
    @ObservationIgnored private var pendingEmail: String?

    nonisolated public static let account = Account(id: "fixture-user", displayName: "Ada Lovelace", email: "ada@example.com")
    /// The personal space with the sample Mac directory's five Macs (four online), a team with
    /// seven Macs (five dots and "+2") and a team with none ("No Macs").
    nonisolated public static let sampleTeams = [
        Team(id: "personal-fixture-user", name: "Personal", isPersonal: true, macsOnline: [true, true, true, true, false]),
        Team(
            id: "team-engine", name: "Analytical Engine", colorHex: "#5E5CE6",
            macsOnline: [true, true, true, false, false, false, false]
        ),
        Team(id: "team-looms", name: "Looms", colorHex: "#FF9F0A", glyph: "🧵", macsOnline: []),
    ]

    public init(
        state: SessionState = .signedIn(FixtureSession.account),
        methods: [SignInMethod] = SignInMethod.allCases,
        teams: [Team] = FixtureSession.sampleTeams,
        teamsPhase: LoadPhase = .loaded,
        latency: Duration = .zero
    ) {
        self.state = state
        self.methods = methods
        self.teams = teams
        self.teamsPhase = teamsPhase
        activeTeamID = teams.first?.id
        self.latency = latency
    }

    public func signIn(with method: SignInMethod) async throws(UserFacingError) -> Bool {
        await pause()
        if let signInFailure { throw signInFailure }
        state = .signedIn(Self.account)
        return true
    }

    public func sendCode(to email: String) async throws(UserFacingError) {
        await pause()
        if let signInFailure { throw signInFailure }
        pendingEmail = email
    }

    public func verifyCode(_ code: String) async throws(UserFacingError) {
        await pause()
        // An emailed code is six ASCII letters and digits (`FWT88N`); `000000` is the wrong one.
        let isCode = code.count == 6 && code.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
        guard isCode, code != "000000" else {
            throw UserFacingError(title: "That code didn't work", message: "Try again.")
        }
        state = .signedIn(Account(id: Self.account.id, displayName: Self.account.displayName, email: pendingEmail ?? Self.account.email))
    }

    public func selectTeam(_ id: Team.ID) async {
        guard teams.contains(where: { $0.id == id }) else { return }
        activeTeamID = id
    }

    public func signOut() async {
        await pause()
        state = .signedOut
    }

    /// Any address with an `@` is invited; anything else is refused, so the failure can be shown.
    public func invite(email: String, to team: Team.ID) async throws(UserFacingError) {
        await pause()
        guard email.contains("@"), teams.contains(where: { $0.id == team }) else {
            throw UserFacingError(title: "Couldn't send the invitation", message: "Check the email address and try again.")
        }
        invitations.append((email, team))
    }

    /// A new team with no Macs, added after the others.
    public func createTeam(named name: String) async throws(UserFacingError) -> Team {
        await pause()
        guard (1...120).contains(name.count) else {
            throw UserFacingError(title: "Team names are 1 to 120 characters", isRetryable: false)
        }
        let team = Team(id: "team-\(UUID().uuidString.prefix(8).lowercased())", name: name, macsOnline: [])
        teams.append(team)
        teamsPhase = .loaded
        return team
    }

    /// Any link with a scheme (`https://…`) joins a made-up team; anything else is refused.
    public func joinTeam(inviteLink: String) async throws(UserFacingError) {
        await pause()
        guard URL(string: inviteLink.trimmingCharacters(in: .whitespacesAndNewlines))?.scheme != nil else {
            throw UserFacingError(title: "That invite link didn't work", isRetryable: false)
        }
        let joined = teams.count(where: { $0.id.hasPrefix("team-joined-") })
        teams.append(Team(id: "team-joined-\(joined + 1)", name: "Difference Engine", colorHex: "#30D158", macsOnline: [true, false]))
        teamsPhase = .loaded
    }

    private func pause() async {
        if latency > .zero { try? await Task.sleep(for: latency) }
    }
}

@MainActor
@Observable
public final class FixtureMacDirectory: MacDirectory {
    public private(set) var macs: [Mac]
    public private(set) var phase: LoadPhase
    /// The Mac whose Chiefs show: the first connected Mac until the person picks another.
    public private(set) var focusedMacID: Mac.ID?
    public let offersFocus = true
    @ObservationIgnored public var latency: Duration

    nonisolated public static let sample = [
        Mac(id: "mac-studio", name: "Ada's Mac Studio", link: .connected, lastSeen: .now),
        Mac(id: "mac-book", name: "Ada's MacBook Pro", link: .connecting, lastSeen: .now),
        Mac(id: "mac-mini", name: "Build mini", link: .waitingForApproval, lastSeen: .now),
        Mac(id: "mac-lab", name: "Lab iMac", link: .trouble("This Mac is online, but the connection keeps dropping."), lastSeen: .now),
        Mac(id: "mac-old", name: "Old MacBook Air", link: .offline, lastSeen: Date(timeIntervalSinceNow: -5 * 86_400)),
    ]

    public init(macs: [Mac] = FixtureMacDirectory.sample, phase: LoadPhase = .loaded, latency: Duration = .zero) {
        self.macs = macs
        self.phase = phase
        self.latency = latency
        focusedMacID = Self.firstToFocus(macs)
    }

    public func refresh() async {
        if latency > .zero { try? await Task.sleep(for: latency) }
    }

    public func remove(_ id: Mac.ID) async throws(UserFacingError) {
        macs.removeAll { $0.id == id }
        if focusedMacID == id { focusedMacID = Self.firstToFocus(macs) }
    }

    /// An online Mac becomes the focused one at once. An offline Mac cannot be followed: the
    /// focus stays where it is.
    public func focus(_ id: Mac.ID) async {
        guard let mac = mac(id), mac.link.isOnline else { return }
        focusedMacID = id
    }

    private static func firstToFocus(_ macs: [Mac]) -> Mac.ID? {
        (macs.first(where: \.link.isConnected) ?? macs.first(where: \.link.isOnline))?.id
    }
}

@MainActor
public final class FixtureChiefRepository: FixtureList<Chief>, ChiefRepository {
    /// The Chiefs Delete Conversation from List took off the list.
    private var hidden: [Chief] = []
    private var hiddenListeners: [UUID: AsyncStream<Int>.Continuation] = [:]

    public func create() async throws(UserFacingError) -> Chief {
        let chief = Chief(id: "chief-\(UUID().uuidString.prefix(8))", name: "New Chief", home: .cloud, lastActivity: .now)
        insertNewest(chief)
        return chief
    }

    public func rename(_ id: Chief.ID, to name: String) async throws(UserFacingError) {
        update(id) { $0.name = name }
    }

    public func delete(_ id: Chief.ID) async throws(UserFacingError) {
        remove(id)
    }

    public func setMuted(_ muted: Bool, for id: Chief.ID) async throws(UserFacingError) {
        update(id) { $0.isMuted = muted }
    }

    public func markRead(_ id: Chief.ID) async {
        update(id) {
            $0.unreadCount = 0
            $0.needsYou = false
        }
    }

    /// As the current app's Home: a Chief on a Mac takes the Mac list's actions (read state, pin,
    /// delete from the list); a Cloud Chief takes Hide Alerts.
    public func offers(_ action: ChiefListAction, for chief: Chief) -> Bool {
        switch chief.home {
        case .cloud: action == .alerts
        case .mac: action != .alerts
        }
    }

    public func markUnread(_ id: Chief.ID) async throws(UserFacingError) {
        update(id) { $0.unreadCount = max($0.unreadCount, 1) }
    }

    public func setPinned(_ pinned: Bool, for id: Chief.ID) async throws(UserFacingError) {
        update(id) { $0.isPinned = pinned }
    }

    public func hide(_ id: Chief.ID) async throws(UserFacingError) {
        guard let chief = rows.first(where: { $0.id == id }) else { return }
        hidden.append(chief)
        remove(id)
        publishHidden()
    }

    public func hiddenCount() -> AsyncStream<Int> {
        let id = UUID()
        let count = hidden.count
        return AsyncStream { continuation in
            hiddenListeners[id] = continuation
            continuation.yield(count)
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor in self?.hiddenListeners[id] = nil }
            }
        }
    }

    public func showHidden() async {
        let back = hidden
        hidden = []
        for chief in back.reversed() { insertNewest(chief) }
        publishHidden()
    }

    private func publishHidden() {
        for listener in hiddenListeners.values { listener.yield(hidden.count) }
    }
}

@MainActor
public final class FixtureWorkspaceList: FixtureList<Workspace> {
    /// The query the list was made for: an edit puts its rows back in that query's order.
    var query = WorkspaceQuery.all
}

/// The account's workspaces in memory. Every row of the Mac's workspace and group menus works on
/// a connected Mac's workspaces, so each state of the list can be reached by hand.
@MainActor
public final class FixtureWorkspaceRepository: WorkspaceRepository {
    public let all: FixtureWorkspaceList
    private let macs: [Mac]
    private var lists: [WeakList] = []
    private var groups: [Mac.ID: [WorkspaceGroup]] = [:]
    private var openTabs: [Workspace.ID: FixtureWorkspaceTabs] = [:]
    /// New Task on sample data (`FixtureNewTask.swift`). Nil: no New Task button.
    public var newTaskSource: FixtureNewTask?

    private struct WeakList {
        weak var list: FixtureWorkspaceList?
    }

    public init(workspaces: [Workspace], macs: [Mac], latency: Duration = .zero, failure: UserFacingError? = nil) {
        all = FixtureWorkspaceList(rows: workspaces, latency: latency, failure: failure)
        self.macs = macs
        for workspace in workspaces {
            guard let group = workspace.groupDetail, groups[workspace.macID]?.contains(where: { $0.id == group.id }) != true else { continue }
            groups[workspace.macID, default: []].append(group)
        }
    }

    // MARK: Reading

    public func list(_ query: WorkspaceQuery) -> any WorkspaceList {
        if query == .all { return all }
        let list = FixtureWorkspaceList(rows: rows(for: query), latency: all.latency, failure: all.failure)
        list.query = query
        lists.removeAll { $0.list == nil }
        lists.append(WeakList(list: list))
        return list
    }

    public func capabilities(on macID: Mac.ID) -> WorkspaceCapabilities {
        guard macs.first(where: { $0.id == macID })?.link.isConnected == true else { return WorkspaceCapabilities(kinds: []) }
        return WorkspaceCapabilities(
            kinds: [.agentChat, .terminal, .agent("Claude"), .agent("Codex"), .browser],
            recentFolders: ["~/code/cmux", "~/code/docs-site", "~/code/billing"], canOpenFolder: true, canGroup: true,
            groups: groups[macID] ?? [], hasSidebarOrder: true
        )
    }

    public func tabs(of workspace: Workspace) -> (any WorkspaceTabs)? {
        if let open = openTabs[workspace.id] { return open }
        let tabs = FixtureWorkspaceTabs.sample(for: workspace)
        openTabs[workspace.id] = tabs
        return tabs
    }

    public func needsYouCount() -> AsyncStream<Int> {
        let count = all.rows.count(where: \.needsYou)
        return AsyncStream { continuation in
            continuation.yield(count)
            continuation.finish()
        }
    }

    private var offline: Set<Mac.ID> { Set(macs.filter { !$0.link.isOnline }.map(\.id)) }

    /// The rows `query` matches, in the order a list shows them.
    private func rows(for query: WorkspaceQuery) -> [Workspace] {
        let search = query.search
        let matching = all.rows.filter { workspace in
            guard query.macID == nil || workspace.macID == query.macID else { return false }
            guard !search.isEmpty else { return true }
            let texts = [workspace.name, workspace.branch, workspace.directory, workspace.macName]
                + workspace.tabs.filter { $0.kind == .agentChat }.map(\.title)
            return texts.contains { $0?.localizedCaseInsensitiveContains(search) == true }
        }
        return ordered(matching, grouping: query.grouping)
    }

    /// The ones that need the person, the pinned ones, the rest (a group's rows together, where
    /// its first one is; or by folder), then each offline Mac's last known rows.
    private func ordered(_ rows: [Workspace], grouping: WorkspaceQuery.Grouping) -> [Workspace] {
        let offline = offline
        let live = rows.filter { !offline.contains($0.macID) }
        var rest = live.filter { !$0.isPinned && !$0.needsYou }
        switch grouping {
        case .folder:
            rest = rest.enumerated().sorted { first, second in
                let (a, b) = (first.element.directory, second.element.directory)
                if a == b { return first.offset < second.offset }
                guard let a else { return false }
                guard let b else { return true }
                return a < b
            }.map(\.element)
        case .none:
            var grouped: [Workspace] = []
            var placed: Set<String> = []
            for row in rest {
                guard let group = row.groupDetail else {
                    grouped.append(row)
                    continue
                }
                guard placed.insert("\(row.macID)/\(group.id)").inserted else { continue }
                grouped.append(contentsOf: rest.filter { $0.macID == row.macID && $0.groupDetail?.id == group.id })
            }
            rest = grouped
        }
        let lastKnown = macs.filter { offline.contains($0.id) }.flatMap { mac in rows.filter { $0.macID == mac.id } }
        return live.filter(\.needsYou) + live.filter { $0.isPinned && !$0.needsYou } + rest + lastKnown
    }

    // MARK: Writing (each change reaches every list)

    private var listening: [FixtureWorkspaceList] { [all] + lists.compactMap(\.list) }

    private func change(_ id: Workspace.ID, _ body: (inout Workspace) -> Void) {
        for list in listening { list.update(id, body) }
    }

    private func drop(_ ids: [Workspace.ID]) {
        for list in listening { for id in ids { list.remove(id) } }
    }

    private func add(_ workspace: Workspace) {
        for list in listening where list === all || list.query.macID == nil || list.query.macID == workspace.macID {
            list.insertNewest(workspace)
        }
    }

    /// Puts every list back in its query's order, after an edit that changes a row's place.
    /// `order`: the new order of all rows, when the edit moved rows by hand.
    private func settle(_ order: [Workspace.ID]? = nil) {
        if let order { all.arrange(order) }
        syncGroups()
        all.arrange(ordered(all.rows, grouping: .none).map(\.id))
        for list in lists.compactMap(\.list) {
            let held = Set(list.rows.map(\.id))
            list.arrange(rows(for: list.query).map(\.id).filter(held.contains))
        }
    }

    /// Every grouped row carries its group as the Mac has it now (name, color, collapsed, count).
    private func syncGroups() {
        for row in all.rows {
            guard let id = row.groupDetail?.id else { continue }
            var group = groups[row.macID]?.first { $0.id == id }
            group?.count = all.rows.count { $0.macID == row.macID && $0.groupDetail?.id == id }
            if group != row.groupDetail {
                change(row.id) {
                    $0.groupDetail = group
                    $0.group = group?.name
                }
            }
        }
        for (macID, list) in groups {
            groups[macID] = list.map { group in
                var group = group
                group.count = all.rows.count { $0.macID == macID && $0.groupDetail?.id == group.id }
                return group
            }
        }
    }

    public func create(on macID: Mac.ID) async throws(UserFacingError) -> Workspace {
        try await create(WorkspaceRequest(macID: macID))
    }

    public func create(_ request: WorkspaceRequest) async throws(UserFacingError) -> Workspace {
        guard let mac = macs.first(where: { $0.id == request.macID }), mac.link.isConnected else {
            throw UserFacingError(title: "Couldn't create a workspace", message: "That Mac isn't connected.")
        }
        let tab: WorkspaceTab = switch request.kind {
        case .terminal: WorkspaceTab(id: UUID().uuidString, kind: .terminal, title: "zsh", subtitle: request.folder)
        case .browser: WorkspaceTab(id: UUID().uuidString, kind: .browser, title: "New Tab")
        case .agent(let name): WorkspaceTab(id: UUID().uuidString, kind: .terminal, title: name, subtitle: request.folder)
        case .agentChat: WorkspaceTab(id: UUID().uuidString, kind: .agentChat, title: "New chat", subtitle: "Agent chat")
        }
        var workspace = Workspace(
            id: "ws-\(UUID().uuidString.prefix(8))", macID: mac.id, macName: mac.name, name: "New workspace",
            lastActivity: .now, tabs: [tab], directory: request.folder, actions: .all
        )
        if case .inGroup(let id) = request.place, let group = groups[mac.id]?.first(where: { $0.id == id }) {
            workspace.groupDetail = group
            workspace.group = group.name
        }
        add(workspace)
        var order = all.rows.map(\.id).filter { $0 != workspace.id }
        let siblings = all.rows.filter { $0.id != workspace.id && $0.macID == mac.id && !$0.needsYou && !$0.isPinned }.map(\.id)
        let index: Int? = switch request.place {
        case .automatic, .top, .inGroup: siblings.first.flatMap { order.firstIndex(of: $0) }
        case .bottom: siblings.last.flatMap { order.firstIndex(of: $0) }.map { $0 + 1 }
        case .above(let other): order.firstIndex(of: other)
        case .below(let other): order.firstIndex(of: other).map { $0 + 1 }
        }
        order.insert(workspace.id, at: index ?? 0)
        settle(order)
        return workspace
    }

    public func rename(_ id: Workspace.ID, to name: String) async throws(UserFacingError) {
        change(id) { $0.name = name }
    }

    public func close(_ id: Workspace.ID) async throws(UserFacingError) {
        drop([id])
        settle()
    }

    public func apply(_ edit: WorkspaceEdit, to id: Workspace.ID) async throws(UserFacingError) {
        guard let workspace = all.rows.first(where: { $0.id == id }) else { return }
        let onMac = all.rows.filter { $0.macID == workspace.macID }
        // The rows a move or a close counts as next to this one: its group's, or the ungrouped ones.
        let siblings = onMac.filter { $0.groupDetail?.id == workspace.groupDetail?.id && $0.needsYou == workspace.needsYou && $0.isPinned == workspace.isPinned }
        var order = all.rows.map(\.id)
        switch edit {
        case .setPinned(let pinned): change(id) { $0.isPinned = pinned }
        case .setColor(let name):
            change(id) {
                $0.colorName = name
                $0.colorHex = nil
            }
        case .setIcon(let icon): change(id) { $0.icon = icon }
        case .clearAllColors:
            for row in onMac where row.colorName != nil || row.colorHex != nil {
                change(row.id) {
                    $0.colorName = nil
                    $0.colorHex = nil
                }
            }
        case .setUnread(let unread): change(id) { $0.isUnread = unread }
        case .clearName:
            change(id) { $0.name = $0.directory?.split(separator: "/").last.map(String.init) ?? "workspace" }
        case .moveToGroup(let groupID):
            let group = groupID.flatMap { groupID in groups[workspace.macID]?.first { $0.id == groupID } }
            change(id) {
                $0.groupDetail = group
                $0.group = group?.name
            }
        case .moveToNewGroup(let name):
            let group = WorkspaceGroup(id: "group-\(UUID().uuidString.prefix(8))", name: name, count: 1)
            groups[workspace.macID, default: []].append(group)
            change(id) {
                $0.groupDetail = group
                $0.group = group.name
            }
        case .move(let move):
            order.removeAll { $0 == id }
            let others = siblings.map(\.id).filter { $0 != id }
            let place = siblings.firstIndex { $0.id == id } ?? 0
            let index: Int? = switch move {
            case .up: place > 0 ? order.firstIndex(of: others[place - 1]) : others.first.flatMap { order.firstIndex(of: $0) }
            case .down: place < others.count ? order.firstIndex(of: others[place]).map { $0 + 1 } : others.last.flatMap { order.firstIndex(of: $0) }.map { $0 + 1 }
            case .top: others.first.flatMap { order.firstIndex(of: $0) }
            case .bottom: others.last.flatMap { order.firstIndex(of: $0) }.map { $0 + 1 }
            case .above(let other): order.firstIndex(of: other)
            case .below(let other): order.firstIndex(of: other).map { $0 + 1 }
            }
            order.insert(id, at: index ?? min(place, order.count))
        case .sort(let sort):
            let sorted = onMac.sorted { first, second in
                switch sort {
                case .name: first.name.localizedStandardCompare(second.name) == .orderedAscending
                case .lastUsed: (first.lastActivity ?? .distantPast) > (second.lastActivity ?? .distantPast)
                case .directory: (first.directory ?? "") < (second.directory ?? "")
                }
            }.map(\.id)
            // The Mac's rows keep the places they hold among every Mac's, in the new order.
            var next = sorted.makeIterator()
            let ids = Set(sorted)
            order = order.map { ids.contains($0) ? (next.next() ?? $0) : $0 }
        case .merge(let other):
            change(other) { $0.tabs += workspace.tabs }
            drop([id])
        case .duplicate(let withBrowserTabs):
            var copy = workspace
            copy.id = "ws-\(UUID().uuidString.prefix(8))"
            copy.publicID = nil
            copy.status = .idle
            copy.tabs = workspace.tabs.filter { withBrowserTabs || $0.kind != .browser }.map { tab in
                var tab = tab
                tab.id = UUID().uuidString
                return tab
            }
            add(copy)
            order.insert(copy.id, at: (order.firstIndex(of: id) ?? -1) + 1)
        case .close(let which):
            let place = siblings.firstIndex { $0.id == id } ?? 0
            let closing: [Workspace] = switch which {
            case .others: onMac.filter { $0.id != id }
            case .othersInGroup: siblings.filter { $0.id != id }
            case .below: Array(siblings.dropFirst(place + 1))
            case .above: Array(siblings.prefix(place))
            case .all: onMac
            }
            drop(closing.map(\.id))
        }
        settle(order)
    }

    public func apply(_ edit: WorkspaceGroupEdit, on macID: Mac.ID) async throws(UserFacingError) {
        func update(_ id: WorkspaceGroup.ID?, _ body: (inout WorkspaceGroup) -> Void) {
            groups[macID] = (groups[macID] ?? []).map { group in
                guard id == nil || group.id == id else { return group }
                var group = group
                body(&group)
                return group
            }
        }
        func members(_ id: WorkspaceGroup.ID) -> [Workspace] {
            all.rows.filter { $0.macID == macID && $0.groupDetail?.id == id }
        }
        func ungroup(_ id: WorkspaceGroup.ID) {
            for row in members(id) {
                change(row.id) {
                    $0.groupDetail = nil
                    $0.group = nil
                }
            }
            groups[macID]?.removeAll { $0.id == id }
        }
        switch edit {
        case .create(let name):
            groups[macID, default: []].append(WorkspaceGroup(id: "group-\(UUID().uuidString.prefix(8))", name: name))
        case .rename(let id, let name): update(id) { $0.name = name }
        case .setColor(let id, let color): update(id) { $0.color = color }
        case .setCollapsed(let id, let collapsed): update(id) { $0.isCollapsed = collapsed }
        case .collapseOthers(let id): update(nil) { $0.isCollapsed = $0.id != id }
        case .collapseAll: update(nil) { $0.isCollapsed = true }
        case .expandAll: update(nil) { $0.isCollapsed = false }
        case .clearAllColors:
            update(nil) { $0.color = nil }
        case .duplicate(let id):
            guard var copy = groups[macID]?.first(where: { $0.id == id }) else { break }
            copy.id = "group-\(UUID().uuidString.prefix(8))"
            copy.name += " copy"
            groups[macID, default: []].append(copy)
            for row in members(id) {
                var twin = row
                twin.id = "ws-\(UUID().uuidString.prefix(8))"
                twin.publicID = nil
                twin.groupDetail = copy
                twin.group = copy.name
                add(twin)
            }
        case .ungroup(let id), .delete(let id): ungroup(id)
        case .closeAll(let id): drop(members(id).map(\.id))
        case .closeOthers(let id):
            for other in groups[macID] ?? [] where other.id != id {
                drop(members(other.id).map(\.id))
            }
            groups[macID]?.removeAll { $0.id != id }
        }
        settle()
    }
}
