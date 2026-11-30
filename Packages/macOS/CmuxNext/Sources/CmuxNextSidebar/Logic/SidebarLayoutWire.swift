import CmuxNextDesign
import CoreGraphics
import Foundation

/// The wire of the layout ops (`cmux_layout_reducer::sidebar_layout_engine` and `sidebar_layout_fold`): the sections,
/// metrics, options and layout as Rust reads them (camelCase fields, snake_case tags, serde's externally tagged enums).
/// A workspace carries its row's height (`metrics.height(for: options.rowContent(ws, machine:))`): the row content
/// rules stay with `WorkspaceRowContent`, so Rust only places rows. A reply's rows come back with what Rust decides of
/// their content (tree depth, chevron, roll-up), and `SidebarLayoutWire.layout` puts the row content back on them.
nonisolated enum SidebarLayoutWire {
    // MARK: - Encoding

    static func sectionID(_ id: SectionID) -> JSONValue {
        switch id {
        case .pinned: .string("pinned")
        case let .machine(machine): .object(["machine": .string(machine.rawValue)])
        case let .custom(custom): .object(["custom": .string(custom)])
        }
    }

    static func section(_ s: SidebarSection, metrics m: SidebarLayoutMetrics, options o: SidebarLayoutOptions) -> JSONValue {
        let kind: JSONValue = switch s.kind {
        case .pinned: .string("pinned")
        case let .machine(machine): .object(["machine": .object(["id": .string(machine.id.rawValue), "kind": .string(machine.kind.rawValue)])])
        case let .custom(custom): .object(["custom": .string(custom.id)])
        }
        let label = SidebarLayout.machineLabel(s, options: o)
        return .object([
            "kind": kind, "isCollapsed": .bool(s.isCollapsed), "isHostGroup": .bool(s.isHostGroup),
            "drawsAsGroup": .bool(s.drawsAsGroup),
            "nodes": .array(s.nodes.map { node(_: $0, machine: label, metrics: m, options: o) }),
        ])
    }

    static func node(_ n: SidebarNode, machine: String?, metrics m: SidebarLayoutMetrics, options o: SidebarLayoutOptions) -> JSONValue {
        switch n {
        case let .workspace(ws): .object(["workspace": workspace(ws, machine: machine, metrics: m, options: o)])
        case let .group(g): .object(["group": group(g, machine: machine, metrics: m, options: o)])
        case let .item(item): .object(["item": self.item(item)])
        }
    }

    static func item(_ item: SidebarListItem) -> JSONValue {
        .object(["id": .string(item.id), "archived": .bool(item.isArchived)])
    }

    static func group(_ g: SidebarGroup, machine: String?, metrics m: SidebarLayoutMetrics, options o: SidebarLayoutOptions) -> JSONValue {
        var fields: [String: JSONValue] = [
            "id": .string(g.id.rawValue), "name": .string(g.name), "color": .string(g.color.rawValue),
            "isCollapsed": .bool(g.isCollapsed),
            "workspaces": .array(g.workspaces.map { workspace($0, machine: machine, metrics: m, options: o) }),
            "items": .array(g.items.map { entry in
                var item: [String: JSONValue] = ["item": self.item(entry.item)]
                if let after = entry.after { item["after"] = .string(after.rawValue) }
                return .object(item)
            }),
            "depth": .number(Double(g.depth)), "isArchived": .bool(g.isArchived),
        ]
        if let parent = g.parent { fields["parent"] = .string(parent.rawValue) }
        return .object(fields)
    }

    /// `ws` with its row's height under `o` (`m` already resolved for `o`).
    static func workspace(_ ws: SidebarWorkspace, machine: String?, metrics m: SidebarLayoutMetrics, options o: SidebarLayoutOptions) -> JSONValue {
        let content = o.rowContent(ws, machine: machine)
        let lane = o.sessionTree?.states[ws.id]
        var fields: [String: JSONValue] = [
            "id": .string(ws.id.rawValue), "title": .string(ws.title), "done": .bool(ws.taskStatus == .done),
            "archived": .bool(ws.isArchived), "needsYou": .bool(ws.agentChip == .needsYou),
            "statusSection": .string(statusSection(o.grouping.section(ws))),
            "agentState": .string(agentState(SidebarAgentState.of(ws, lane: lane))),
            "height": .number(Double(m.height(for: content))),
            "machineId": .string(ws.machineID.rawValue),
        ]
        if let activity = ws.rowAge { fields["lastActivity"] = .number(activity.timeIntervalSince1970) }
        if let folder = ws.folder { fields["folder"] = .string(folder) }
        if let fold = content.treeFold { fields["treeFold"] = .string(treeFold(fold)) }
        return .object(fields)
    }

    static func metrics(_ m: SidebarLayoutMetrics) -> JSONValue {
        .object([
            "topPadding": .number(Double(m.topPadding)), "bottomPadding": .number(Double(m.bottomPadding)),
            "sectionHeaderHeight": .number(Double(m.sectionHeaderHeight)), "sectionSpacing": .number(Double(m.sectionSpacing)),
            "rowHeight": .number(Double(m.rowHeight)), "rowHeightWithSubtitle": .number(Double(m.rowHeightWithSubtitle)),
            "rowSpacing": .number(Double(m.rowSpacing)), "emptySectionHeight": .number(Double(m.emptySectionHeight)),
            "twoLineRows": .bool(m.twoLineRows),
        ])
    }

    static func options(_ o: SidebarLayoutOptions) -> JSONValue {
        func ids(_ set: Set<WorkspaceID>) -> JSONValue { .array(set.map { .string($0.rawValue) }) }
        func strings(_ set: Set<String>) -> JSONValue { .array(set.map { .string($0) }) }
        var fields: [String: JSONValue] = [
            "excludedWorkspaces": ids(o.excludedWorkspaces),
            "blockHeights": .object(o.blockHeights.mapValues { .number(Double($0)) }),
            "collapsedDocSections": strings(o.collapsedDocSections), "emptyDocSections": strings(o.emptyDocSections),
            "showEmptyPinned": .bool(o.showEmptyPinned), "gapHeight": .number(Double(o.gapHeight)),
            "showsSoleMachineHeader": .bool(o.showsSoleMachineHeader), "flattensMachines": .bool(o.flattensMachines),
            "revealedWorkspaces": .object(Dictionary(uniqueKeysWithValues: o.revealedWorkspaces.map { ($0.key.rawValue, ids($0.value)) })),
            "expanded": .bool(o.expanded), "workspacesAsTabs": .bool(o.workspacesAsTabs), "hidesWorkspaces": .bool(o.hidesWorkspaces),
            "grouping": .object([
                "by": .string(o.grouping.by.rawValue), "byStatus": .bool(o.grouping.byStatus),
                "collapsed": .array(o.grouping.collapsed.map { .string(statusSection($0)) }),
            ]),
            "foldsDone": .bool(o.foldsDone), "settled": ids(o.settled), "foldsArchived": .bool(o.foldsArchived),
            "archiveSection": .bool(o.archiveSection), "openDoneFolds": .array(o.openDoneFolds.map(foldID)),
            "rowLimit": .number(Double(o.rowLimit)), "openShowMore": .array(o.openShowMore.map(foldID)),
        ]
        if let group = o.excludedGroup { fields["excludedGroup"] = .string(group.rawValue) }
        if let item = o.excludedItem { fields["excludedItem"] = .string(item) }
        if let matches = o.filterMatches { fields["filterMatches"] = ids(matches) }
        if let gap = o.gap { fields["gap"] = self.gap(gap) }
        if let active = o.activeWorkspaceID { fields["activeWorkspaceId"] = .string(active.rawValue) }
        if let tree = o.sessionTree {
            fields["sessionTree"] = .object([
                "parents": .object(Dictionary(uniqueKeysWithValues: tree.parents.map { ($0.key.rawValue, .string($0.value.rawValue)) })),
                "collapsed": ids(tree.collapsed), "opened": ids(tree.opened), "foldsDeep": .bool(tree.foldsDeep),
                "hidesStarted": .bool(tree.hidesStarted), "keeps": ids(tree.keeps),
            ])
        }
        if let history = o.chatHistory {
            fields["chatHistory"] = .object([
                "pinned": .number(Double(history.pinned.count)), "hasEarlier": .bool(history.hasEarlier),
                "earlierFolded": .bool(history.earlierFolded), "earlier": .number(Double(history.earlier.count)),
                "hasMore": .bool(history.hasMore), "showsLoading": .bool(history.showsLoading),
            ])
        }
        return .object(fields)
    }

    static func gap(_ gap: DropPosition) -> JSONValue {
        var fields: [String: JSONValue] = ["section": sectionID(gap.section), "index": .number(Double(gap.index))]
        if let group = gap.group { fields["group"] = .string(group.rawValue) }
        return .object(fields)
    }

    static func foldID(_ id: SidebarDoneFoldID) -> JSONValue {
        let kind = switch id.kind {
        case .done: "done"
        case .settled: "settled"
        case .archived: "archived"
        case .projects: "projects"
        }
        var fields: [String: JSONValue] = ["section": sectionID(id.section), "kind": .string(kind)]
        if let group = id.group { fields["group"] = .string(group.rawValue) }
        if let folder = id.folder { fields["folder"] = .string(folder) }
        return .object(fields)
    }

    static func key(_ key: SidebarRowKey) -> JSONValue {
        switch key {
        case let .section(id): .object(["section": sectionID(id)])
        case let .group(id): .object(["group": .string(id.rawValue)])
        case let .workspace(id): .object(["workspace": .string(id.rawValue)])
        case let .emptySection(id): .object(["empty_section": sectionID(id)])
        case let .emptyGroup(id): .object(["empty_group": .string(id.rawValue)])
        case let .folder(id, folder): .object(["folder": .array([sectionID(id), .string(folder)])])
        case let .status(status): .object(["status": .string(statusSection(status))])
        case let .item(id): .object(["item": .string(id)])
        case let .block(id): .object(["block": .string(id)])
        case let .doneFold(id): .object(["done_fold": foldID(id)])
        case let .showMore(id): .object(["show_more": foldID(id)])
        case let .listHeader(header): .object(["list_header": .string(header.rawValue)])
        }
    }

    static func layout(_ l: SidebarLayout) -> JSONValue {
        func optional(_ v: CGFloat?) -> JSONValue { v.map { .number(Double($0)) } ?? .null }
        return .object([
            "rows": .array(l.rows.map(row)), "totalHeight": .number(Double(l.totalHeight)), "gapY": optional(l.gapY),
            "gapHeight": .number(Double(l.gapHeight)), "gapShift": .number(Double(l.gapShift)),
            "rowSpacing": .number(Double(l.rowSpacing)), "pinnedChatsY": optional(l.pinnedChatsY),
            "earlierChatsY": optional(l.earlierChatsY),
        ])
    }

    static func row(_ r: SidebarRow) -> JSONValue {
        let content: JSONValue = r.content.map { c in
            var fields: [String: JSONValue] = ["treeDepth": .number(Double(c.treeDepth)), "treeFold": c.treeFold.map { .string(treeFold($0)) } ?? .null]
            fields["rollUp"] = c.rollUp.map { u in
                .object(["blocked": .number(Double(u.blocked)), "failed": .number(Double(u.failed)), "running": .number(Double(u.running)),
                         "unread": .number(Double(u.unread)), "total": .number(Double(u.total))])
            } ?? .null
            return .object(fields)
        } ?? .null
        return .object([
            "key": key(r.key), "y": .number(Double(r.y)), "height": .number(Double(r.height)), "section": sectionID(r.section),
            "group": r.group.map { .string($0.rawValue) } ?? .null, "siblingIndex": .number(Double(r.siblingIndex)),
            "parentIndex": r.parentIndex.map { .number(Double($0)) } ?? .null, "isLastInGroup": .bool(r.isLastInGroup),
            "isCollapsed": .bool(r.isCollapsed), "childCount": .number(Double(r.childCount)),
            "groupColor": r.groupColor.map { .string($0.rawValue) } ?? .null, "titlesProjects": .bool(r.titlesProjects),
            "depth": .number(Double(r.depth)), "standsForGroup": .bool(r.standsForGroup), "content": content,
        ])
    }

    static func statusSection(_ s: SidebarStatusSection) -> String {
        switch s {
        case .needsYou: "needs_you"
        case .done: "done"
        case .failed: "failed"
        case .ciFailing: "ci_failing"
        case .working: "working"
        case .idle: "idle"
        }
    }

    static func agentState(_ s: SidebarAgentState) -> String {
        switch s {
        case .idle: "idle"
        case .finishedUnread: "finished_unread"
        case .running: "running"
        case .failed: "failed"
        case .blocked: "blocked"
        }
    }

    static func treeFold(_ f: SidebarTreeFold) -> String {
        switch f {
        case .expanded: "expanded"
        case .collapsed: "collapsed"
        }
    }

    // MARK: - Decoding

    /// A reply's layout as rows: each workspace row keeps the content `old` drew for it when Rust left its tree
    /// fields as they were, else takes `content(id)` (nil: a plain row) with Rust's tree fields.
    static func layout(_ value: JSONValue, old: SidebarLayout,
                       content: (WorkspaceID) -> WorkspaceRowContent?) -> SidebarLayout? {
        guard case let .object(l) = value, case let .array(rawRows) = l["rows"] ?? .null else { return nil }
        var rows: [SidebarRow] = []
        rows.reserveCapacity(rawRows.count)
        for raw in rawRows {
            guard var row = row(raw) else { return nil }
            if case let .object(fields) = raw, case let .object(c) = fields["content"] ?? .null {
                let depth = c["treeDepth"]?.int ?? 0
                let fold = c["treeFold"]?.string.flatMap(treeFold)
                let rollUp = c["rollUp"].flatMap(rollUp)
                var drawn: WorkspaceRowContent
                if case let .workspace(id) = row.key {
                    drawn = old.row(for: row.key)?.content ?? content(id) ?? WorkspaceRowContent()
                } else {
                    drawn = WorkspaceRowContent()
                }
                (drawn.treeDepth, drawn.treeFold, drawn.rollUp) = (depth, fold, rollUp)
                row.content = drawn
            }
            rows.append(row)
        }
        var layout = SidebarLayout(rows: rows, totalHeight: CGFloat(l["totalHeight"]?.double ?? 0),
                                   gapY: l["gapY"]?.double.map { CGFloat($0) }, gapHeight: CGFloat(l["gapHeight"]?.double ?? 0),
                                   gapShift: CGFloat(l["gapShift"]?.double ?? 0))
        layout.rowSpacing = CGFloat(l["rowSpacing"]?.double ?? 0)
        layout.pinnedChatsY = l["pinnedChatsY"]?.double.map { CGFloat($0) }
        layout.earlierChatsY = l["earlierChatsY"]?.double.map { CGFloat($0) }
        return layout
    }

    static func row(_ value: JSONValue) -> SidebarRow? {
        guard case let .object(r) = value, let key = r["key"].flatMap(key), let section = r["section"].flatMap(sectionID) else { return nil }
        var row = SidebarRow(
            key: key, y: CGFloat(r["y"]?.double ?? 0), height: CGFloat(r["height"]?.double ?? 0), section: section,
            group: r["group"]?.string.map(GroupID.init(rawValue:)), siblingIndex: r["siblingIndex"]?.int ?? 0,
            parentIndex: r["parentIndex"]?.int, isLastInGroup: r["isLastInGroup"]?.bool ?? false,
            isCollapsed: r["isCollapsed"]?.bool ?? false, childCount: r["childCount"]?.int ?? 0,
            groupColor: r["groupColor"]?.string.flatMap(GroupColor.init(rawValue:))
        )
        row.titlesProjects = r["titlesProjects"]?.bool ?? false
        row.depth = r["depth"]?.int ?? 0
        row.standsForGroup = r["standsForGroup"]?.bool ?? false
        return row
    }

    static func sectionID(_ value: JSONValue) -> SectionID? {
        if value.string == "pinned" { return .pinned }
        guard case let .object(o) = value else { return nil }
        if let id = o["machine"]?.string { return .machine(MachineID(rawValue: id)) }
        if let id = o["custom"]?.string { return .custom(id) }
        return nil
    }

    static func foldID(_ value: JSONValue) -> SidebarDoneFoldID? {
        guard case let .object(o) = value, let section = o["section"].flatMap(sectionID) else { return nil }
        let kind: SidebarDoneFoldID.Kind
        switch o["kind"]?.string ?? "done" {
        case "done": kind = .done
        case "settled": kind = .settled
        case "archived": kind = .archived
        case "projects": kind = .projects
        default: return nil
        }
        return SidebarDoneFoldID(section: section, group: o["group"]?.string.map(GroupID.init(rawValue:)), kind: kind,
                                 folder: o["folder"]?.string)
    }

    static func key(_ value: JSONValue) -> SidebarRowKey? {
        guard case let .object(o) = value, let (tag, body) = o.first, o.count == 1 else { return nil }
        switch tag {
        case "section": return sectionID(body).map(SidebarRowKey.section)
        case "group": return body.string.map { .group(GroupID(rawValue: $0)) }
        case "workspace": return body.string.map { .workspace(WorkspaceID(rawValue: $0)) }
        case "empty_section": return sectionID(body).map(SidebarRowKey.emptySection)
        case "empty_group": return body.string.map { .emptyGroup(GroupID(rawValue: $0)) }
        case "folder":
            guard case let .array(pair) = body, pair.count == 2, let id = sectionID(pair[0]), let folder = pair[1].string else { return nil }
            return .folder(id, folder)
        case "status": return body.string.flatMap(statusSection).map(SidebarRowKey.status)
        case "item": return body.string.map(SidebarRowKey.item)
        case "block": return body.string.map(SidebarRowKey.block)
        case "done_fold": return foldID(body).map(SidebarRowKey.doneFold)
        case "show_more": return foldID(body).map(SidebarRowKey.showMore)
        case "list_header": return body.string.flatMap(SidebarListHeader.init(rawValue:)).map(SidebarRowKey.listHeader)
        default: return nil
        }
    }

    static func statusSection(_ s: String) -> SidebarStatusSection? {
        SidebarStatusSection.allCases.first { statusSection($0) == s }
    }

    static func treeFold(_ s: String) -> SidebarTreeFold? {
        switch s {
        case "expanded": .expanded
        case "collapsed": .collapsed
        default: nil
        }
    }

    static func rollUp(_ value: JSONValue) -> SidebarTreeRollUp? {
        guard case let .object(u) = value else { return nil }
        return SidebarTreeRollUp(blocked: u["blocked"]?.int ?? 0, failed: u["failed"]?.int ?? 0, running: u["running"]?.int ?? 0,
                                 unread: u["unread"]?.int ?? 0, total: u["total"]?.int ?? 0)
    }

    // MARK: - Call

    /// One rule of the op `op` (`{"rule": rule, ...fields}`); nil when the FFI cannot answer.
    static func call(_ op: String, rule: String, _ fields: [String: JSONValue]) -> JSONValue? {
        var request = fields
        request["rule"] = .string(rule)
        return RustSidebarClient.call(op, JSONValue.object(request), as: JSONValue.self)
    }
}
