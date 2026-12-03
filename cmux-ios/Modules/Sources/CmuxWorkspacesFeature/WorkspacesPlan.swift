import CmuxDomain
import CmuxPagedList
import Foundation

/// What a section of the Workspaces list draws above its rows.
struct WorkspacesHead: Hashable {
    enum Kind: Hashable {
        /// Only the title: Needs You, Pinned, and the ungrouped rows under them.
        case title
        /// A group of the Mac's sidebar.
        case group(WorkspaceGroup, macID: Mac.ID, isOpen: Bool)
        /// The rows of one folder, under Group by Folder. Nil: the rows with no folder.
        case folder(String?, count: Int)
        /// A Mac that is not connected, folded into one line.
        case fold(WorkspacesFold)
    }

    /// The title over the head: "Needs You", "Pinned", "Recent" or "Workspaces".
    var title: String?
    var kind: Kind
    /// The section starts an area of the list (Needs You, Pinned, the rest as a whole, a Mac's
    /// line) under another: the gap between areas is above it (``WorkspacesPlan/areaSpacing``).
    var hasGapAbove = false
}

/// A Mac whose workspaces fold into one line at the end of the list.
struct WorkspacesFold: Hashable {
    enum Reason: Hashable {
        /// The Mac is offline; the line unfolds to its last known workspaces.
        case offline
        /// The Mac is online and this phone is not connected to it.
        case notConnected
        /// The Mac is online and the link fails.
        case failed
    }

    var macID: Mac.ID
    var macName: String
    var reason: Reason
    /// "Last seen 2h ago", "Not connected", "Can't connect".
    var detail: String
    var count: Int
    var isOpen: Bool
}

/// The Workspaces list as sections: Needs You, Pinned, the rest (by group, or by folder), then one
/// folded line per Mac that is not connected. A pure function of the rows the list holds and the
/// Macs, so it is the one place that decides what goes where.
struct WorkspacesPlan {
    struct Input {
        var items: [Workspace]
        var macs: [Mac]
        /// The one Mac the filter shows. Nil: All Macs.
        var scope: Mac.ID?
        var isSearching = false
        var grouping = WorkspaceQuery.Grouping.none
        /// The offline Macs the person unfolded.
        var unfolded: Set<Mac.ID> = []
        /// Every page is read: the lines that end the list can show.
        var isComplete = true
        /// The list holds its first rows (a long list keeps only a window of them in memory): the
        /// rest's first section is the real first, and takes the title.
        var isAtStart = true
        /// The Macs give their sidebar order: the rest is titled Workspaces, not Recent.
        var hasSidebarOrder = false
        /// The scoped Mac's groups, so an empty one still shows.
        var groups: [WorkspaceGroup] = []
        /// Each Mac's presence text ("Last seen 2h ago").
        var presence: [Mac.ID: String] = [:]
        /// Groups the person folded or unfolded on this phone, over what the Mac says.
        var groupOpen: [WorkspaceGroup.ID: Bool] = [:]
    }

    var sections: [PagedListSection<Workspace>] = []
    /// Every Mac under All Macs is offline: the list opens their folds and says so on top.
    var allAsleep = false
    /// The quiet rows are of several Macs: each names its own.
    var showsMac = false
    /// The offline Macs' ids, for a row to draw as last known.
    var offline: Set<Mac.ID> = []

    static let needsID = "needs"
    static let pinnedID = "pinned"
    /// The gap above each area of the list but the first: Needs You, Pinned, the rest (its groups
    /// and folders together are one area) and each Mac's line. The system's plain list kept it
    /// between its sections.
    static let areaSpacing: CGFloat = 4

    init(_ input: Input) {
        let scoped = input.macs.filter { input.scope == nil || $0.id == input.scope }
        offline = Set(scoped.filter { !$0.link.isOnline }.map(\.id))
        allAsleep = input.scope == nil && !scoped.isEmpty && offline.count == scoped.count
        let offlineIDs = offline
        let live = input.items.filter { !offlineIDs.contains($0.macID) }
        let last = input.items.filter { offlineIDs.contains($0.macID) }

        // The one Mac a filter shows is offline: its last known rows, with no line to unfold.
        if let scope = input.scope, offline.contains(scope) {
            if !last.isEmpty { sections = [PagedListSection("offline.\(scope)", items: last)] }
            return
        }

        let needs = live.filter(\.needsYou)
        let pinned = live.filter { $0.isPinned && !$0.needsYou }
        let rest = live.filter { !$0.isPinned && !$0.needsYou }
        showsMac = input.scope == nil && Set(rest.map(\.macID)).count > 1

        var folds: [PagedListSection<Workspace>] = []
        for mac in scoped {
            let detail = input.presence[mac.id] ?? "Offline"
            if !mac.link.isOnline {
                let rows = last.filter { $0.macID == mac.id }
                guard !rows.isEmpty else { continue }
                let isOpen = input.isSearching || allAsleep || input.unfolded.contains(mac.id)
                let fold = WorkspacesFold(macID: mac.id, macName: mac.name, reason: .offline, detail: detail, count: rows.count, isOpen: isOpen)
                folds.append(Self.section("fold.\(mac.id)", items: isOpen ? rows : [], head: WorkspacesHead(kind: .fold(fold))))
            } else if !input.isSearching, input.scope == nil, input.isComplete {
                // A fold for the one Mac a filter shows is its empty state, not a line.
                let reason: WorkspacesFold.Reason? = switch mac.link {
                case .waitingForApproval: .notConnected
                case .trouble: .failed
                case .offline, .connecting, .connected: nil
                }
                guard let reason else { continue }
                let fold = WorkspacesFold(macID: mac.id, macName: mac.name, reason: reason,
                                          detail: reason == .failed ? "Can't connect" : "Not connected", count: 0, isOpen: false)
                folds.append(Self.section("fold.\(mac.id)", items: [], head: WorkspacesHead(kind: .fold(fold))))
            }
        }

        if !needs.isEmpty {
            sections.append(Self.section(Self.needsID, items: needs, head: WorkspacesHead(title: "Needs You", kind: .title)))
        }
        if !pinned.isEmpty {
            sections.append(Self.section(Self.pinnedID, items: pinned, head: WorkspacesHead(title: "Pinned", kind: .title)))
        }

        // The rest gets a title only when something else on the page needs telling apart from it.
        let restTitle: String? = needs.isEmpty && pinned.isEmpty && folds.isEmpty ? nil : (input.hasSidebarOrder ? "Workspaces" : "Recent")
        var area = Self.rest(rest, input: input)
        if let restTitle, !area.isEmpty, input.isAtStart {
            if var head = area[0].info?.base as? WorkspacesHead {
                head.title = restTitle
                area[0].info = AnyHashable(head)
            } else {
                area[0].header = restTitle
                area[0].info = AnyHashable(WorkspacesHead(title: restTitle, kind: .title))
            }
        }
        sections.append(contentsOf: area)
        sections.append(contentsOf: folds)

        // The areas' gaps. The note that every Mac is asleep heads the list as an area of its own.
        let starts = Set([Self.needsID, Self.pinnedID] + [area.first?.id].compactMap(\.self) + folds.map(\.id))
        let hasAreaAbove = allAsleep && !input.isSearching && !input.items.isEmpty
        for index in sections.indices where (index > 0 || hasAreaAbove) && starts.contains(sections[index].id) {
            guard var head = sections[index].info?.base as? WorkspacesHead else { continue }
            head.hasGapAbove = true
            sections[index].info = AnyHashable(head)
        }
    }

    /// The rows that neither need the person nor are pinned, in the order the list gave them: one
    /// section per run of ungrouped rows, per group, or (Group by Folder) per folder.
    private static func rest(_ rest: [Workspace], input: Input) -> [PagedListSection<Workspace>] {
        var sections: [PagedListSection<Workspace>] = []
        var seen: [String: Int] = [:]
        var runKey: String?
        func key(_ workspace: Workspace) -> String {
            if input.grouping == .folder { return "folder.\(workspace.directory ?? "")" }
            return workspace.listGroup.map { "group.\(workspace.macID).\($0.id)" } ?? "recent"
        }
        for workspace in rest {
            let key = key(workspace)
            if key == runKey {
                sections[sections.count - 1].items.append(workspace)
                continue
            }
            runKey = key
            let n = seen[key, default: 0] + 1
            seen[key] = n
            sections.append(PagedListSection(n == 1 ? key : "\(key)#\(n)", items: [workspace]))
        }
        var shownGroups: Set<WorkspaceGroup.ID> = []
        for index in sections.indices {
            guard let first = sections[index].items.first else { continue }
            if input.grouping == .folder {
                let head = WorkspacesHead(kind: .folder(first.directory, count: sections[index].items.count))
                sections[index].header = WorkspaceLine.folderName(first.directory) ?? "No Folder"
                sections[index].info = AnyHashable(head)
            } else if let group = first.listGroup {
                var group = group
                group.count = max(group.count, sections[index].items.count)
                let isOpen = input.groupOpen[group.id] ?? !group.isCollapsed || input.isSearching
                shownGroups.insert(group.id)
                sections[index].header = group.name
                sections[index].info = AnyHashable(WorkspacesHead(kind: .group(group, macID: first.macID, isOpen: isOpen)))
                if !isOpen { sections[index].items = [] }
            }
        }
        // A group with no workspace has no row to bring it: the scoped Mac lists it.
        if input.grouping == .none, !input.isSearching, input.isComplete, let macID = input.scope {
            for group in input.groups where group.count == 0 && !shownGroups.contains(group.id) {
                sections.append(section("group.\(macID).\(group.id)", items: [],
                                        head: WorkspacesHead(kind: .group(group, macID: macID, isOpen: input.groupOpen[group.id] ?? !group.isCollapsed))))
            }
        }
        return sections
    }

    private static func section(_ id: String, items: [Workspace], head: WorkspacesHead) -> PagedListSection<Workspace> {
        PagedListSection(id, items: items, header: head.title ?? id, info: AnyHashable(head))
    }
}

extension Workspace {
    /// The workspace's group as the list draws it: the Mac's detail when it sends it, else a
    /// plain group of the name alone.
    var listGroup: WorkspaceGroup? {
        groupDetail ?? group.map { WorkspaceGroup(id: $0, name: $0) }
    }
}
