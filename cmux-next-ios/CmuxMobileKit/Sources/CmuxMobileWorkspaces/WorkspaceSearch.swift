import CmuxMobileModel
import Foundation

/// What the Search tab lists for a query: the Workspaces list's own search (``WorkspaceInbox``,
/// every Mac in the team, ``WorkspaceInbox/matches(_:macName:_:)``) laid out as result sections.
/// Pure: the Macs, the workspaces and the query in, sections out.
///
/// With no query it suggests: what needs you, then the most recently active workspaces
/// (``recentLimit``). With a query: Needs You, Pinned, Workspaces, then the offline Macs' rows.
public struct WorkspaceSearchResults: Equatable, Sendable {
    public enum Kind: String, Hashable, Sendable {
        case needsYou, recent, pinned, workspaces, offline
    }

    public struct Row: Identifiable, Equatable, Sendable {
        public var workspace: Workspace
        public var status: WorkspaceStatus
        /// Named when the team has several Macs.
        public var macName: String?
        /// The offline Mac's name, for the row's VoiceOver hint.
        public var offlineMacName: String?
        /// The agent chat whose title or task the query matched, when nothing on the row itself
        /// (name, branch, folder, Mac) did: the row says why it is a result.
        public var matchedChat: String?
        public var id: String { workspace.id }
    }

    public struct Section: Identifiable, Equatable, Sendable {
        public var kind: Kind
        public var rows: [Row]
        public var id: Kind { kind }

        public var title: String {
            switch kind {
            case .needsYou: "Needs You"
            case .recent: "Recent"
            case .pinned: "Pinned"
            case .workspaces: "Workspaces"
            case .offline: "Offline Macs"
            }
        }
    }

    /// The suggestions under an empty field.
    public static let recentLimit = 8

    public var query: String
    public var sections: [Section]

    public var isEmpty: Bool { sections.allSatisfy { $0.rows.isEmpty } }
    public var isSearching: Bool { !query.isEmpty }
    public var count: Int { sections.reduce(0) { $0 + $1.rows.count } }

    public init(macs: [MacDevice], workspaces: [Workspace], query: String,
                context: WorkspaceInbox.Context = WorkspaceInbox.Context()) {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        self.query = query
        let inbox = WorkspaceInbox(scope: .all, macs: macs, workspaces: workspaces, query: query, context: context)
        let names = Dictionary(macs.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let namesMacs = macs.count > 1
        func row(_ ws: Workspace) -> Row {
            let status = inbox.status(ws)
            let macName = names[ws.macID]
            return Row(workspace: ws, status: status, macName: namesMacs ? macName : nil,
                       offlineMacName: status == .offline ? macName : nil,
                       matchedChat: Self.matchedChat(ws, macName: macName, shown: Self.shownTask(ws, status), query))
        }
        var sections: [Section] = []
        func add(_ kind: Kind, _ list: [Workspace]) {
            if !list.isEmpty { sections.append(Section(kind: kind, rows: list.map(row))) }
        }
        add(.needsYou, inbox.needsYou)
        if query.isEmpty {
            let recent = (inbox.pinned + inbox.recent).sorted { $0.lastActivityAt > $1.lastActivityAt }
            add(.recent, Array(recent.prefix(Self.recentLimit)))
        } else {
            add(.pinned, inbox.pinned)
            add(.workspaces, inbox.recent)
            add(.offline, inbox.folds.filter { $0.reason == .offline }.flatMap(\.workspaces)
                .filter { WorkspaceInbox.matches($0, macName: names[$0.macID], query) })
        }
        self.sections = sections
    }

    /// The agent task the row's status line already shows (`StatusLine`: waiting, working, done).
    static func shownTask(_ ws: Workspace, _ status: WorkspaceStatus) -> String? {
        switch status {
        case .needsYou, .working, .done: ws.agentTab(for: status)?.task
        default: nil
        }
    }

    /// The agent chat title or task `query` matched, when neither the row's own fields nor the task
    /// its status line shows (`shown`) did.
    static func matchedChat(_ ws: Workspace, macName: String?, shown: String? = nil, _ query: String) -> String? {
        guard !query.isEmpty else { return nil }
        let own = [ws.title, ws.branch ?? "", ws.directory, macName ?? "", shown ?? ""]
        guard !own.contains(where: { $0.localizedStandardContains(query) }) else { return nil }
        for tab in ws.tabStubs where tab.isAgent {
            if let title = tab.agentTitle, title.localizedStandardContains(query) { return title }
            if let task = tab.agentTask, task.localizedStandardContains(query) { return task }
        }
        return nil
    }
}
