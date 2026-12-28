import CmuxNextDesign
import Foundation

/// One window's sidebar as it last looked, saved so the next launch draws
/// it in the first frame (snapshot-first launch): sections, groups, each row's title, icon and what sets
/// its height and Done fold (`SidebarWorkspaceSnapshot`), plus the space (profile) bar. Other live detail
/// (activity, unread counts, agent state) arrives with the daemon. Rows read back as `SidebarRowState.stale`.
package nonisolated struct SidebarSnapshot: Codable, Hashable, Sendable {
    package var sections: [Section]
    package var profiles: [Profile]
    package var activeProfileID: String?
    /// The window drew the sidebar document's blocks in its list (`SidebarModel.docDrag` set). Nil (false) in a
    /// snapshot saved before this field: the next launch keeps the apps after the list out of the band below
    /// until the document is back, so they appear once in the list instead of moving there (c-9197de7242).
    package var drawsDocument: Bool?

    package struct Section: Codable, Hashable, Sendable {
        /// Nil for the pinned section.
        package var machineID: String?
        package var machineName: String?
        /// `local`, `cloud` or `ssh`.
        package var machineKind: String?
        package var isCollapsed: Bool
        package var nodes: [Node]
    }

    /// A loose workspace, or a group with its workspaces.
    package struct Node: Codable, Hashable, Sendable {
        package var workspace: Workspace?
        package var group: Group?
    }

    package typealias Workspace = SidebarWorkspaceSnapshot

    package struct Group: Codable, Hashable, Sendable {
        package var id: String
        package var name: String
        package var color: String
        package var isCollapsed: Bool
        package var isPinned: Bool
        package var workspaces: [Workspace]
    }

    package struct Profile: Codable, Hashable, Sendable {
        package var id: String
        package var name: String
        package var color: String?
        package var icon: String?
    }

    package init(sections: [Section], profiles: [Profile], activeProfileID: String?, drawsDocument: Bool = false) {
        self.sections = sections
        self.profiles = profiles
        self.activeProfileID = activeProfileID
        self.drawsDocument = drawsDocument ? true : nil
    }

    /// Captures what the sidebar shows now. Placeholder rows are not saved.
    package init(sections: [SidebarSection], profiles: [SidebarProfile], activeProfileID: ProfileKey?, drawsDocument: Bool = false) {
        self.drawsDocument = drawsDocument ? true : nil
        // Classic machine names and workspaces require a fresh paid-account inventory on every launch.
        self.sections = sections.filter { !$0.isDocSection && $0.machine?.isClassicCloud != true }.map { section in
            Section(machineID: section.machine?.id.rawValue, machineName: section.machine?.name,
                    machineKind: section.machine.map { Self.kindName($0.kind) }, isCollapsed: section.isCollapsed,
                    nodes: section.nodes.compactMap(Self.node))
        }
        self.profiles = profiles.map { Profile(id: $0.id.rawValue, name: $0.name, color: $0.color?.rawValue, icon: $0.icon) }
        self.activeProfileID = activeProfileID?.rawValue
        let rows = self.sections.reduce(0) { $0 + $1.nodes.reduce(0) { $0 + ($1.group?.workspaces.count ?? 1) } }
        SidebarPerfCounters.add(.snapshotRows, rows)
        if Thread.isMainThread { SidebarPerfCounters.add(.snapshotRowsMain, rows) }
    }

    /// What a snapshot of one window is made from, as plain values: the model's sections as they are (the array, no
    /// row read or copied), its space bar and whether the document drew. Taken on the main actor in constant time
    /// and converted off it (`snapshot`, read by the store's actor): the conversion reads
    /// every listed row, and only the next launch reads its result.
    package struct Inputs: Sendable {
        package var sections: [SidebarSection]
        package var profiles: [SidebarProfile]
        package var activeProfileID: ProfileKey?
        package var drawsDocument: Bool

        @MainActor package init(_ model: SidebarModel) {
            (sections, profiles, activeProfileID, drawsDocument) = (model.sections, model.profiles, model.activeProfileID, model.docDrag != nil)
        }

        /// The snapshot `SidebarSnapshot.init(_:)` makes of the same model: every listed row converted here.
        package var snapshot: SidebarSnapshot {
            SidebarSnapshot(sections: sections, profiles: profiles, activeProfileID: activeProfileID, drawsDocument: drawsDocument)
        }
    }

    /// On unless the app's environment says `CMUX_NEXT_SIDEBAR_SNAPSHOT_OFF_MAIN=0` (read once, at launch): the
    /// store's actor converts the rows, not the main actor.
    package static let defersConversion = ProcessInfo.processInfo.environment["CMUX_NEXT_SIDEBAR_SNAPSHOT_OFF_MAIN"] != "0"

    /// One window's snapshot on its way to the store that saves it: the list handed over as it is, for the store's
    /// actor to convert (`deferred`, the default), or converted already on the main actor (with the switch at 0).
    package enum Source: Sendable {
        case converted(SidebarSnapshot)
        case handedOver(Inputs)

        @MainActor package init(_ model: SidebarModel, deferred: Bool = SidebarSnapshot.defersConversion) {
            self = deferred ? .handedOver(Inputs(model)) : .converted(SidebarSnapshot(model))
        }

        /// The snapshot: the converted one, or every listed row converted now, on the caller's thread.
        package var snapshot: SidebarSnapshot {
            switch self {
            case let .converted(snapshot): snapshot
            case let .handedOver(inputs): inputs.snapshot
            }
        }
    }

    /// What `model` shows, as the next launch reads it: its rows, space bar and whether the document drew.
    @MainActor package init(_ model: SidebarModel) {
        self.init(sections: model.sections, profiles: model.profiles, activeProfileID: model.activeProfileID, drawsDocument: model.docDrag != nil)
    }

    /// What a save of `model` depends on: a pass that changed none of it builds no snapshot of every row.
    package struct SaveKey: Equatable {
        let revision: UInt64, profiles: [SidebarProfile], active: ProfileKey?, drawsDocument: Bool
        @MainActor package init(_ model: SidebarModel) {
            (revision, profiles, active, drawsDocument) = (model.contentRevision, model.profiles, model.activeProfileID, model.docDrag != nil)
        }
    }

    /// The saved sections as sidebar sections: every row `.stale`, every
    /// machine header connecting.
    package var sidebarSections: [SidebarSection] {
        sections.map { section in
            let nodes = section.nodes.compactMap(Self.sidebarNode)
            guard let id = section.machineID else { return SidebarSection(kind: .pinned, isCollapsed: section.isCollapsed, nodes: nodes) }
            let machine = SidebarMachine(id: MachineID(id), name: section.machineName ?? "", kind: Self.kind(section.machineKind),
                                         status: .connecting)
            return SidebarSection(kind: .machine(machine), isCollapsed: section.isCollapsed, nodes: nodes)
        }
    }

    package var sidebarProfiles: [SidebarProfile] {
        profiles.map { SidebarProfile(id: ProfileKey($0.id), name: $0.name, color: $0.color.flatMap(GroupColor.init(rawValue:)), icon: $0.icon) }
    }

    package var sidebarActiveProfileID: ProfileKey? { activeProfileID.map(ProfileKey.init) }

    /// Every saved workspace id, in order.
    package var workspaceIDs: [String] {
        sections.flatMap(\.nodes).flatMap { node in node.workspace.map { [$0] } ?? node.group?.workspaces ?? [] }.map(\.id)
    }

    /// How many workspace rows are saved.
    package var rowCount: Int {
        sections.reduce(0) { total, section in
            section.nodes.reduce(total) { $0 + ($1.workspace != nil ? 1 : $1.group?.workspaces.count ?? 0) }
        }
    }

    /// Every row reduced to what places it (`SidebarWorkspaceSnapshot.compacted`).
    package func compactingRows() -> SidebarSnapshot {
        var copy = self
        for s in copy.sections.indices {
            copy.sections[s].nodes = copy.sections[s].nodes.map { node in
                Node(workspace: node.workspace?.compacted, group: node.group.map { group in
                    var group = group
                    group.workspaces = group.workspaces.map(\.compacted)
                    return group
                })
            }
        }
        return copy
    }

    /// The first `limit` rows in sidebar order (top first, what the first frame shows); a group past
    /// the limit goes with its rows.
    package func keepingFirstRows(_ limit: Int) -> SidebarSnapshot {
        var copy = self
        var left = max(0, limit)
        for s in copy.sections.indices {
            var kept: [Node] = []
            for node in copy.sections[s].nodes where left > 0 {
                if node.workspace != nil {
                    left -= 1
                    kept.append(node)
                } else if var group = node.group {
                    group.workspaces = Array(group.workspaces.prefix(left))
                    left -= group.workspaces.count
                    kept.append(Node(workspace: nil, group: group))
                }
            }
            copy.sections[s].nodes = kept
        }
        return copy
    }

    private static func node(_ node: SidebarNode) -> Node? {
        switch node {
        case let .workspace(ws):
            guard !ws.rowState.isPending else { return nil }
            return Node(workspace: Workspace(row: ws), group: nil)
        case let .group(group):
            let rows = group.workspaces.filter { !$0.rowState.isPending }.map(Workspace.init(row:))
            return Node(workspace: nil, group: Group(id: group.id.rawValue, name: group.name, color: group.color.rawValue,
                                                     isCollapsed: group.isCollapsed, isPinned: group.isPinned, workspaces: rows))
        case .item:
            return nil // a document item: the document keeps it
        }
    }

    private static func sidebarNode(_ node: Node) -> SidebarNode? {
        if let ws = node.workspace { return .workspace(ws.restoredRow) }
        guard let group = node.group else { return nil }
        return .group(SidebarGroup(id: GroupID(group.id), name: group.name, color: GroupColor(rawValue: group.color) ?? .grey,
                                   isCollapsed: group.isCollapsed, isPinned: group.isPinned,
                                   workspaces: group.workspaces.map(\.restoredRow)))
    }

    private static func kindName(_ kind: SidebarMachine.Kind) -> String {
        switch kind {
        case .local: "local"
        case .cloud: "cloud"
        case .ssh: "ssh"
        case .server: "server"
        }
    }

    private static func kind(_ name: String?) -> SidebarMachine.Kind {
        switch name {
        case "cloud": .cloud
        case "ssh": .ssh
        case "server": .server
        default: .local
        }
    }
}
