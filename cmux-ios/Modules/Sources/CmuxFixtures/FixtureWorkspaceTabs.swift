import CmuxDomain
import Foundation
import Observation

/// One workspace's tabs in memory. Every change shows at once and, when `refusal` is set, is put
/// back after `latency` with the line a real Mac's refusal would show, so each state of the tabs
/// screen (opening, refused, a close that asks first) can be put on screen on demand.
@MainActor
@Observable
public final class FixtureWorkspaceTabs: WorkspaceTabs {
    public private(set) var tabs: [WorkspaceTab]
    public private(set) var selectedTabID: WorkspaceTab.ID?
    public var capabilities: WorkspaceTabCapabilities
    /// How long the made-up Mac takes to answer.
    @ObservationIgnored public var latency: Duration
    /// The made-up Mac's reason for refusing every change (nil: it agrees to all of them).
    @ObservationIgnored public var refusal: String?
    /// The foreground programs of terminal tabs, by tab: closing one of these asks first.
    @ObservationIgnored public var programs: [WorkspaceTab.ID: [String]]
    @ObservationIgnored private let macName: String
    @ObservationIgnored private var made = 0

    public init(
        tabs: [WorkspaceTab],
        selected: WorkspaceTab.ID? = nil,
        macName: String = "Ada's Mac Studio",
        capabilities: WorkspaceTabCapabilities = FixtureWorkspaceTabs.everything,
        programs: [WorkspaceTab.ID: [String]] = [:],
        latency: Duration = .milliseconds(300),
        refusal: String? = nil
    ) {
        self.tabs = tabs
        selectedTabID = selected ?? tabs.first?.id
        self.macName = macName
        self.capabilities = capabilities
        self.programs = programs
        self.latency = latency
        self.refusal = refusal
    }

    // MARK: Samples

    /// A connected Mac that opens every kind and lets tabs be edited.
    nonisolated public static let everything = WorkspaceTabCapabilities(
        creatable: [.agentChat, .terminal, .browser], canEdit: true
    )

    /// An older Mac: terminals only, and it says why the other kinds are missing.
    nonisolated public static let terminalsOnly = WorkspaceTabCapabilities(
        creatable: [.terminal],
        unavailable: [
            .init(kind: .agentChat, reason: "Agents on this Mac aren't connected. Try again in a moment."),
            .init(kind: .browser, reason: "Update cmux on your Mac to open browser tabs from your phone."),
        ],
        canEdit: true
    )

    nonisolated public static let reviewGroup = WorkspaceTabGroup(id: "group-review", name: "Review", color: "purple", icon: "star")
    nonisolated public static let serversGroup = WorkspaceTabGroup(id: "group-servers", color: "green", isCollapsed: true, isSaved: true)
    nonisolated public static let customGroup = WorkspaceTabGroup(id: "group-custom", name: "Launch 🚀", color: "#D4577A", icon: "🚀")

    /// Twelve tabs that between them show every card: each kind, a pinned tab, a new empty browser
    /// tab, a very long title, a terminal with a working agent, a terminal running a program, and
    /// three tab groups (named with a symbol, unnamed and collapsed, a custom color with an emoji).
    nonisolated public static func showcase(prefix: String = "show") -> [WorkspaceTab] {
        [
            WorkspaceTab(id: "\(prefix)-pinned", kind: .terminal, title: "logs", subtitle: "~/code/cmux", isPinned: true),
            WorkspaceTab(id: "\(prefix)-term", kind: .terminal, title: "zsh", subtitle: "~/code/cmux"),
            WorkspaceTab(id: "\(prefix)-chat", kind: .agentChat, title: "Fix the flaky list test", subtitle: "Claude"),
            WorkspaceTab(
                id: "\(prefix)-web", kind: .browser, title: "cmux: the terminal for agents", subtitle: "cmux.dev",
                url: URL(string: "https://www.cmux.dev/docs")
            ),
            WorkspaceTab(id: "\(prefix)-blank", kind: .browser, title: "New Tab"),
            WorkspaceTab(id: "\(prefix)-agent-term", kind: .terminal, title: "codex", subtitle: "~/code/cmux/web", busyAgent: "Codex"),
            WorkspaceTab(id: "\(prefix)-busy", kind: .terminal, title: "npm run dev", subtitle: "~/code/cmux/web"),
            WorkspaceTab(
                id: "\(prefix)-long", kind: .agentChat,
                title: "Rewrite the paged list controller so a page that lands never moves the row being read",
                subtitle: "Gemini"
            ),
            WorkspaceTab(
                id: "\(prefix)-review-1", kind: .browser, title: "Pull request #482", subtitle: "github.com",
                url: URL(string: "https://github.com/example/app/pull/482"), group: reviewGroup
            ),
            WorkspaceTab(id: "\(prefix)-review-2", kind: .agentChat, title: "Review PR #482", subtitle: "Claude", group: reviewGroup),
            WorkspaceTab(id: "\(prefix)-server", kind: .terminal, title: "api", subtitle: "~/code/api", group: serversGroup),
            WorkspaceTab(
                id: "\(prefix)-local", kind: .browser, title: "localhost:3000", subtitle: "localhost",
                url: URL(string: "http://localhost:3000"), group: customGroup
            ),
        ]
    }

    /// The programs that go with ``showcase(prefix:)``: its "npm run dev" terminal runs node.
    nonisolated public static func showcasePrograms(prefix: String = "show") -> [WorkspaceTab.ID: [String]] {
        ["\(prefix)-busy": ["node"]]
    }

    /// `count` tabs of mixed kinds, for a grid many screens long.
    nonisolated public static func many(_ count: Int = 48, prefix: String = "many") -> [WorkspaceTab] {
        (0..<count).map { index in
            switch index % 3 {
            case 0:
                WorkspaceTab(id: "\(prefix)-\(index)", kind: .terminal, title: "zsh \(index + 1)", subtitle: "~/code/project-\(index / 3 + 1)")
            case 1:
                WorkspaceTab(id: "\(prefix)-\(index)", kind: .agentChat, title: "Task \(index + 1)", subtitle: index % 2 == 0 ? "Claude" : "Codex")
            default:
                WorkspaceTab(
                    id: "\(prefix)-\(index)", kind: .browser, title: "localhost:\(3000 + index)", subtitle: "localhost",
                    url: URL(string: "http://localhost:\(3000 + index)")
                )
            }
        }
    }

    /// The tabs a sample workspace opens with: the first sample workspace shows every card, the
    /// second has 48 tabs, the rest have the tabs their row lists.
    public static func sample(for workspace: Workspace) -> FixtureWorkspaceTabs {
        switch workspace.id {
        case "ws-0":
            FixtureWorkspaceTabs(
                tabs: showcase(prefix: workspace.id), macName: workspace.macName,
                programs: showcasePrograms(prefix: workspace.id)
            )
        case "ws-1":
            FixtureWorkspaceTabs(tabs: many(prefix: workspace.id), macName: workspace.macName)
        default:
            FixtureWorkspaceTabs(tabs: workspace.tabs, macName: workspace.macName)
        }
    }

    // MARK: WorkspaceTabs

    public func select(_ id: WorkspaceTab.ID) {
        guard tabs.contains(where: { $0.id == id }) else { return }
        selectedTabID = id
    }

    public func create(_ kind: WorkspaceTab.Kind, inGroup group: WorkspaceTabGroup.ID?) async throws(UserFacingError) -> WorkspaceTab {
        await pause()
        if let refusal { throw notice(.open(kind), refusal) }
        made += 1
        var tab: WorkspaceTab = switch kind {
        case .terminal: WorkspaceTab(id: "new-\(made)", kind: .terminal, title: "zsh", subtitle: "~")
        case .browser: WorkspaceTab(id: "new-\(made)", kind: .browser, title: "New Tab")
        case .agentChat: WorkspaceTab(id: "new-\(made)", kind: .agentChat, title: "New chat", subtitle: "Claude")
        }
        // A tab that joins a group opens after the group's last tab, as on the Mac.
        if let group, let last = tabs.lastIndex(where: { $0.group?.id == group }) {
            tab.group = tabs[last].group
            tabs.insert(tab, at: last + 1)
        } else {
            tabs.append(tab)
        }
        selectedTabID = tab.id
        return tab
    }

    public func close(_ ids: [WorkspaceTab.ID]) async throws(UserFacingError) {
        let closing = tabs.filter { ids.contains($0.id) }
        guard let first = closing.first else { return }
        try await change(.close(title: closing.count == 1 ? first.title : "\(closing.count) tabs")) {
            let index = tabs.firstIndex { $0.id == selectedTabID }
            tabs.removeAll { ids.contains($0.id) }
            for id in ids { programs[id] = nil }
            // The neighbor of the tab that went, as Safari picks it.
            if let selectedTabID, ids.contains(selectedTabID) {
                self.selectedTabID = tabs.isEmpty ? nil : tabs[min(index ?? 0, tabs.count - 1)].id
            }
        }
    }

    public func runningPrograms(in ids: [WorkspaceTab.ID]) async -> [String] {
        await pause()
        return Set(ids.flatMap { programs[$0] ?? [] }).sorted()
    }

    public func rename(_ id: WorkspaceTab.ID, to title: String) async throws(UserFacingError) {
        guard let tab = tab(id) else { return }
        try await change(.rename(title: tab.title)) { update(id) { $0.title = title } }
    }

    public func move(_ id: WorkspaceTab.ID, to index: Int) async throws(UserFacingError) {
        guard let from = tabs.firstIndex(where: { $0.id == id }), tabs.indices.contains(index), from != index else { return }
        try await change(.move(title: tabs[from].title)) {
            let tab = tabs.remove(at: from)
            tabs.insert(tab, at: index)
        }
    }

    public func setPinned(_ pinned: Bool, for id: WorkspaceTab.ID) async throws(UserFacingError) {
        guard let tab = tab(id), tab.isPinned != pinned else { return }
        try await change(.other(verb: pinned ? "pin" : "unpin", title: tab.title)) {
            update(id) {
                $0.isPinned = pinned
                if pinned { $0.group = nil }
            }
            // Pinned tabs are listed first, as on the Mac.
            tabs = tabs.filter(\.isPinned) + tabs.filter { !$0.isPinned }
        }
    }

    public func duplicate(_ id: WorkspaceTab.ID) async throws(UserFacingError) -> WorkspaceTab {
        await pause()
        guard let index = tabs.firstIndex(where: { $0.id == id }) else {
            throw UserFacingError(title: "This tab is no longer on \(macName).", isRetryable: false)
        }
        if let refusal { throw notice(.duplicate(tabs[index].kind), refusal) }
        made += 1
        var copy = tabs[index]
        copy.id = "copy-\(made)"
        copy.isPinned = false
        copy.busyAgent = nil
        tabs.insert(copy, at: index + 1)
        selectedTabID = copy.id
        return copy
    }

    public func editGroup(_ edit: WorkspaceTabGroupEdit) async throws(UserFacingError) {
        try await change(.group(edit.title)) { apply(edit) }
    }

    // MARK: Changes

    /// Applies `edit` at once; after `latency`, a refusing Mac gets the tabs put back as they were.
    private func change(_ action: WorkspaceTabNotice.Action, _ edit: () -> Void) async throws(UserFacingError) {
        let before = (tabs: tabs, selected: selectedTabID, programs: programs)
        edit()
        await pause()
        guard let refusal else { return }
        tabs = before.tabs
        selectedTabID = before.selected
        programs = before.programs
        throw notice(action, refusal)
    }

    private func apply(_ edit: WorkspaceTabGroupEdit) {
        switch edit {
        case let .create(tab):
            made += 1
            let color = WorkspaceTabGroup.nextColor(used: Set(tabs.compactMap { $0.group?.color }))
            update(tab) { $0.group = WorkspaceTabGroup(id: "group-\(self.made)", color: color) }
        case let .add(tab, groupID):
            guard let group = groups.first(where: { $0.id == groupID }) else { return }
            update(tab) { $0.group = group }
        case let .remove(tab):
            update(tab) { $0.group = nil }
        case let .rename(group, name):
            updateGroup(group) { $0.name = name }
        case let .setColor(group, color):
            updateGroup(group) { $0.color = color }
        case let .setIcon(group, icon):
            updateGroup(group) { $0.icon = icon }
        case let .setCollapsed(group, collapsed):
            updateGroup(group) { $0.isCollapsed = collapsed }
        case let .setSaved(group, saved):
            updateGroup(group) { $0.isSaved = saved }
        case let .ungroup(group):
            for index in tabs.indices where tabs[index].group?.id == group { tabs[index].group = nil }
        case let .close(group):
            let ids = members(of: group).map(\.id)
            let index = tabs.firstIndex { $0.id == selectedTabID }
            tabs.removeAll { ids.contains($0.id) }
            if let selectedTabID, ids.contains(selectedTabID) {
                self.selectedTabID = tabs.isEmpty ? nil : tabs[min(index ?? 0, tabs.count - 1)].id
            }
        }
    }

    private func update(_ id: WorkspaceTab.ID, _ change: (inout WorkspaceTab) -> Void) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        change(&tabs[index])
    }

    private func updateGroup(_ id: WorkspaceTabGroup.ID, _ change: (inout WorkspaceTabGroup) -> Void) {
        for index in tabs.indices where tabs[index].group?.id == id {
            if var group = tabs[index].group {
                change(&group)
                tabs[index].group = group
            }
        }
    }

    private func notice(_ action: WorkspaceTabNotice.Action, _ reason: String) -> UserFacingError {
        WorkspaceTabNotice(action: action, macName: macName, reason: reason).error
    }

    private func pause() async {
        if latency > .zero { try? await Task.sleep(for: latency) }
    }
}
