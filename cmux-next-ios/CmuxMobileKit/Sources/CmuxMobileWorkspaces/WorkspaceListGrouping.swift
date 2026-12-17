import CmuxMobileModel
import Foundation

/// The Mac sidebar's Group ▸ Group by None / Group by Folder (`sidebar.groupBy`), for the
/// phone's own Workspaces list: a Mac's loose rows under one header per folder. It is this
/// iPhone's view of the list, kept on the phone; the Mac's sidebar keeps its own setting.
public enum WorkspaceListGrouping: String, CaseIterable, Hashable, Sendable {
    case none, folder

    /// The Mac's menu titles.
    public var title: String {
        switch self {
        case .none: String(localized: "mobile.workspaces.group.none", defaultValue: "Group by None", bundle: .module)
        case .folder: String(localized: "mobile.workspaces.group.folder", defaultValue: "Group by Folder", bundle: .module)
        }
    }

    public var systemImage: String {
        switch self {
        case .none: "list.bullet"
        case .folder: "folder"
        }
    }

    /// Where the phone keeps the choice.
    public static let defaultsKey = "cmuxMobile.workspaces.groupBy"

    /// One folder's rows: its folder ("" when no tab reports one) and its workspaces in order.
    public struct Bucket: Hashable, Sendable {
        public var folder: String
        public var workspaces: [Workspace]
    }

    /// Group by Folder's buckets, as the Mac's `SidebarLayout.folderBuckets`: the folders in the
    /// order their first rows show, the rows without a folder last.
    public static func buckets(_ workspaces: [Workspace]) -> [Bucket] {
        var order: [String] = []
        var members: [String: [Workspace]] = [:]
        for ws in workspaces {
            let folder = ws.directory.trimmingCharacters(in: .whitespaces)
            if members[folder] == nil { order.append(folder) }
            members[folder, default: []].append(ws)
        }
        if let none = order.firstIndex(of: ""), none != order.count - 1 { order.append(order.remove(at: none)) }
        return order.map { Bucket(folder: $0, workspaces: members[$0] ?? []) }
    }

    /// One section of the list's Workspaces part: a group's run, a run of loose rows, or (Group
    /// by Folder) one folder's loose rows.
    public struct Section: Hashable, Sendable, Identifiable {
        public var id: String
        public var macID: String
        public var group: MacWorkspaceGroup?
        /// Group by Folder: the folder ("" for no folder) whose header comes first.
        public var folder: String?
        public var workspaces: [Workspace]
    }

    /// The Workspaces part's sections in order. Group by None: the Mac's runs as they are. Group by
    /// Folder, as the Mac's sidebar: each Mac's groups as they are, then a header per folder over
    /// all its loose rows. A list in the phone's own order (no Mac order, `macID` "") stays flat.
    public static func arrange(_ sections: [RecentSection], by grouping: WorkspaceListGrouping) -> [Section] {
        let plain = sections.map { Section(id: $0.id, macID: $0.macID, group: $0.group, folder: nil, workspaces: $0.workspaces) }
        guard grouping == .folder else { return plain }
        var result: [Section] = []
        var macs: [String] = []
        var loose: [String: [Workspace]] = [:]
        for section in plain {
            if !macs.contains(section.macID) { macs.append(section.macID) }
            if section.group == nil, !section.macID.isEmpty {
                loose[section.macID, default: []] += section.workspaces
            }
        }
        for mac in macs {
            result += plain.filter { $0.macID == mac && ($0.group != nil || mac.isEmpty) }
            for bucket in buckets(loose[mac] ?? []) {
                result.append(Section(id: "folder.\(mac).\(bucket.folder)", macID: mac, group: nil, folder: bucket.folder,
                                      workspaces: bucket.workspaces))
            }
        }
        return result
    }

    /// `sections` (Group by None, in the Mac's order) with the groups that show no row here put
    /// where the Mac's sidebar draws them: `waiting` holds each Mac's groups that have no row in
    /// the list (none yet, or every one needs you), each placed right before the first row of its
    /// Mac whose `sidebarIndex` is at or past its slot (`topIndex`), else after its Mac's last row.
    /// A run of loose rows a group falls inside is split around it. Each such group is a section
    /// of its own with no workspaces, id `empty.<group id>`.
    public static func place(_ waiting: [String: [MacWorkspaceGroup]], in sections: [Section]) -> [Section] {
        var queues = waiting.mapValues { groups in
            groups.enumerated().sorted { ($0.element.topIndex ?? .max, $0.offset) < ($1.element.topIndex ?? .max, $1.offset) }.map(\.element)
        }
        guard queues.values.contains(where: { !$0.isEmpty }) else { return sections }
        var out: [Section] = []
        // Puts out `macID`'s waiting groups whose slot is at or before `place` (nil: all of them).
        func flush(_ macID: String, before place: Int?) {
            guard var queue = queues[macID], !queue.isEmpty else { return }
            while let first = queue.first, place.map({ (first.topIndex ?? .max) <= $0 }) ?? true {
                out.append(Section(id: "empty.\(first.id)", macID: macID, group: first, folder: nil, workspaces: []))
                queue.removeFirst()
            }
            queues[macID] = queue
        }
        var lastMac: String?
        for section in sections {
            if let lastMac, lastMac != section.macID { flush(lastMac, before: nil) }
            lastMac = section.macID
            guard section.group == nil, section.folder == nil else {
                if let place = section.workspaces.first?.sidebarIndex { flush(section.macID, before: place) }
                out.append(section)
                continue
            }
            var run: [Workspace] = []
            var pieces = 0
            for ws in section.workspaces {
                if let place = ws.sidebarIndex, let next = queues[section.macID]?.first, (next.topIndex ?? .max) <= place {
                    if !run.isEmpty {
                        out.append(Section(id: pieces == 0 ? section.id : "\(section.id).\(pieces)", macID: section.macID,
                                           group: nil, folder: nil, workspaces: run))
                        pieces += 1
                        run = []
                    }
                    flush(section.macID, before: place)
                }
                run.append(ws)
            }
            if !run.isEmpty {
                out.append(Section(id: pieces == 0 ? section.id : "\(section.id).\(pieces)", macID: section.macID,
                                   group: nil, folder: nil, workspaces: run))
            }
        }
        if let lastMac { flush(lastMac, before: nil) }
        for macID in queues.keys.sorted() { flush(macID, before: nil) }
        return out
    }

    /// A folder header's title, as the Mac's `SidebarFolderTitle`: the folder's last component,
    /// `~` and `/` as they are, "No Folder" for none.
    public static func title(_ folder: String) -> String {
        if folder.isEmpty { return "No Folder" }
        if folder == "~" || folder == "/" { return folder }
        return folder.split(separator: "/").last.map(String.init) ?? folder
    }
}
