/// One entry of a declared context menu.
public nonisolated enum ContextMenuEntry: Sendable, Hashable {
    case action(ActionID)
    case separator
    /// A submenu titled by an action's title (without its ellipsis).
    case submenu(ActionID, [ContextMenuEntry])
    /// A submenu titled by an action, one item per value of its first
    /// enumeration argument (Set Room Theme > Nord, Vesper, ...). Hovering
    /// an item previews it (`ActionRegistry.choicePreview`).
    case choices(ActionID)
    /// A titled submenu of less used rows ("Move ▸").
    case folder(MenuFolder, [ContextMenuEntry])
    /// A submenu the person made in Settings > Menus (``ContextMenuLayout``), with its title.
    case group(ContextMenuGroup, [ContextMenuEntry])
}

/// Right-click menus generated from the actions' placements
/// (`ActionDescriptor.surfacePlan.contextMenus`). No menu is a hand list:
/// an action appears in a menu exactly when it declares a placement there,
/// so a menu cannot drift from the catalog. The registry renders the
/// entries (`ActionRegistry.makeContextMenu`) with titles, shortcuts and
/// enabled state.
public nonisolated struct ContextMenuCatalog: Sendable {
    public static let shared = Self(descriptors: ActionCatalog.all)

    private let menus: [ActionMenuContext: [ContextMenuEntry]]
    private let selectionMenus: [ActionMenuContext: [ContextMenuEntry]]
    private let labels: [ActionMenuContext: [ActionID: String]]

    public init(descriptors: [ActionDescriptor]) {
        var rows: [ActionMenuContext: [Row]] = [:]
        var labels: [ActionMenuContext: [ActionID: String]] = [:]
        // A palette-only action has no menu row, whatever placements the catalog gives it (``ActionID/isPaletteOnly``).
        for (index, descriptor) in descriptors.enumerated() where !descriptor.id.isPaletteOnly {
            for placement in descriptor.surfacePlan.contextMenus {
                rows[placement.context, default: []].append(Row(id: descriptor.id, placement: placement, index: index))
                if let label = placement.label { labels[placement.context, default: [:]][descriptor.id] = label }
            }
        }
        menus = Dictionary(uniqueKeysWithValues: rows.map { context, rows in
            let entries = Self.topLevel(rows)
            return (context, ContextMenuEssentials.menus[context].map { ContextMenuEssentials.apply($0, to: entries) } ?? entries)
        })
        selectionMenus = Dictionary(uniqueKeysWithValues: ContextMenuEssentials.selectionMenus.map { context, essentials in
            (context, ContextMenuEssentials.apply(essentials, to: Self.topLevel(rows[context] ?? [])))
        })
        self.labels = labels
    }

    public func entries(for context: ActionMenuContext) -> [ContextMenuEntry] {
        menus[context] ?? []
    }

    /// The menu for `context` opened on one of several selected rows
    /// (``ContextMenuEssentials/selectionMenus``); the one-row menu where it has none.
    public func selectionEntries(for context: ActionMenuContext) -> [ContextMenuEntry] {
        selectionMenus[context] ?? entries(for: context)
    }

    /// The menu-only row titles of `context` (``ContextMenuPlacement/label``).
    public func labels(for context: ActionMenuContext) -> [ActionID: String] {
        labels[context] ?? [:]
    }

    /// Every action ID an entry list references, submenus included.
    public func referencedIDs(_ entries: [ContextMenuEntry]) -> [ActionID] {
        Self.referencedIDs(entries)
    }

    static func referencedIDs(_ entries: [ContextMenuEntry]) -> [ActionID] {
        var result: [ActionID] = []
        result.reserveCapacity(entries.count)
        appendReferencedIDs(of: entries, into: &result)
        return result
    }

    private static func appendReferencedIDs(of entries: [ContextMenuEntry], into result: inout [ActionID]) {
        for entry in entries {
            switch entry {
            case .action(let id): result.append(id)
            case .separator: break
            case .submenu(let id, let children):
                result.append(id)
                appendReferencedIDs(of: children, into: &result)
            // A choices row's trailer is in its submenu (Move to Group > New Group).
            case .choices(let id):
                result.append(id)
                if let trailer = ContextMenuEssentials.choiceTrailers[id] { result.append(trailer) }
            case .folder(_, let children), .group(_, let children):
                appendReferencedIDs(of: children, into: &result)
            }
        }
    }

    static func insertReferencedIDs(of entries: [ContextMenuEntry], into set: inout Set<ActionID>) {
        for entry in entries {
            switch entry {
            case .action(let id): set.insert(id)
            case .separator: break
            case .submenu(let id, let children):
                set.insert(id)
                insertReferencedIDs(of: children, into: &set)
            case .choices(let id):
                set.insert(id)
                if let trailer = ContextMenuEssentials.choiceTrailers[id] { set.insert(trailer) }
            case .folder(_, let children), .group(_, let children):
                insertReferencedIDs(of: children, into: &set)
            }
        }
    }

    static func allReferencedIDsSatisfy(_ entry: ContextMenuEntry, _ predicate: (ActionID) -> Bool) -> Bool {
        switch entry {
        case .action(let id): return predicate(id)
        case .separator: return true
        case .submenu(let id, let children):
            return predicate(id) && children.allSatisfy { allReferencedIDsSatisfy($0, predicate) }
        case .choices(let id):
            guard predicate(id) else { return false }
            if let trailer = ContextMenuEssentials.choiceTrailers[id] { return predicate(trailer) }
            return true
        case .folder(_, let children), .group(_, let children):
            return children.allSatisfy { allReferencedIDsSatisfy($0, predicate) }
        }
    }

    static func referencedIDCount(_ entries: [ContextMenuEntry]) -> Int {
        var count = 0
        for entry in entries {
            switch entry {
            case .action: count += 1
            case .separator: break
            case .submenu(_, let children): count += 1 + referencedIDCount(children)
            case .choices(let id): count += ContextMenuEssentials.choiceTrailers[id] != nil ? 2 : 1
            case .folder(_, let children), .group(_, let children): count += referencedIDCount(children)
            }
        }
        return count
    }

    /// The menu for `context` without `hidden` rows, inside folders too
    /// (call-site filters: a page tab hides terminal themes). A folder left
    /// empty disappears; the registry collapses separator runs.
    public func entries(for context: ActionMenuContext, removing hidden: Set<ActionID>) -> [ContextMenuEntry] {
        Self.removing(hidden, from: entries(for: context))
    }

    public static func removing(_ hidden: Set<ActionID>, from entries: [ContextMenuEntry]) -> [ContextMenuEntry] {
        var result: [ContextMenuEntry] = []
        for entry in entries {
            switch entry {
            case .action(let id), .choices(let id):
                if !hidden.contains(id) { result.append(entry) }
            case .separator:
                result.append(entry)
            case .submenu(let id, let children):
                if !hidden.contains(id) { result.append(.submenu(id, removing(hidden, from: children))) }
            case .folder(let folder, let children):
                let kept = removing(hidden, from: children)
                if kept.contains(where: { if case .separator = $0 { false } else { true } }) { result.append(.folder(folder, kept)) }
            case .group(let group, let children):
                let kept = removing(hidden, from: children)
                if kept.contains(where: { if case .separator = $0 { false } else { true } }) { result.append(.group(group, kept)) }
            }
        }
        return result
    }

    /// The cmux items after an engine's own page menu (Chromium lists Back,
    /// Forward and Reload itself): the page menu without that group.
    public var browserPageAfterEngineMenu: [ContextMenuEntry] {
        Self.afterEngineMenu(entries(for: .browserPage))
    }

    /// A page menu (`entries`) without the navigation rows an engine's own menu lists, wherever the
    /// person put them (Settings > Menus can move them into a submenu).
    static func afterEngineMenu(_ entries: [ContextMenuEntry]) -> [ContextMenuEntry] {
        var entries = removing(["browserBack", "browserForward", "browserReload"], from: entries)
        while case .separator? = entries.first { entries.removeFirst() }
        return entries
    }

    private struct Row {
        let id: ActionID
        let placement: ContextMenuPlacement
        let index: Int
    }

    /// A top-level menu: unfoldered rows plus one row per folder at the
    /// folder's position. A folder with one row shows it inline.
    private static func topLevel(_ rows: [Row]) -> [ContextMenuEntry] {
        var childrenByParent: [ActionID: [Row]] = [:]
        var byFolder: [MenuFolder: [Row]] = [:]
        var items: [(group: MenuGroup, folder: Int, rank: Int, index: Int, band: Int, entry: ContextMenuEntry)] = []
        items.reserveCapacity(rows.count)
        var lastBand: [MenuGroup: Int] = [:]
        func makeEntry(_ row: Row) -> ContextMenuEntry {
            switch row.placement.style {
            case .item: .action(row.id)
            case .choices: .choices(row.id)
            case .submenu: .submenu(row.id, entries(childrenByParent[row.id] ?? [], childrenByParent: childrenByParent))
            }
        }
        var unfoldered: [Row] = []
        unfoldered.reserveCapacity(rows.count)
        for row in rows {
            if let parent = row.placement.parent {
                childrenByParent[parent, default: []].append(row)
            } else if let folder = row.placement.folder {
                byFolder[folder, default: []].append(row)
            } else {
                unfoldered.append(row)
            }
        }
        // Folders follow their group's rows, in the group's last section.
        func addRow(_ row: Row) {
            let band = row.placement.rank / 100
            lastBand[row.placement.group] = max(lastBand[row.placement.group] ?? band, band)
            items.append((row.placement.group, 0, row.placement.rank, row.index, band, makeEntry(row)))
        }
        for row in unfoldered { addRow(row) }
        var folders: [(Int, MenuFolder, [Row])] = []
        for (index, folder) in MenuFolder.allCases.enumerated() {
            guard let members = byFolder[folder] else { continue }
            if members.count == 1, let only = members.first { addRow(only) } else { folders.append((index, folder, members)) }
        }
        for (index, folder, members) in folders {
            items.append((folder.group, 1, index, index, lastBand[folder.group] ?? 0,
                          .folder(folder, entries(members, childrenByParent: childrenByParent))))
        }
        items.sort { ($0.group, $0.folder, $0.rank, $0.index) < ($1.group, $1.folder, $1.rank, $1.index) }
        var result: [ContextMenuEntry] = []
        result.reserveCapacity(items.count + 8)
        var lastSection: (MenuGroup, Int)?
        for item in items {
            let section = (item.group, item.band)
            if let lastSection, lastSection != section { result.append(.separator) }
            lastSection = section
            result.append(item.entry)
        }
        return result
    }

    /// Orders `rows` by group, rank and catalog order, with a separator
    /// between groups and between rank hundreds inside a group.
    private static func entries(_ rows: [Row], childrenByParent: [ActionID: [Row]]) -> [ContextMenuEntry] {
        guard !rows.isEmpty else { return [] }
        let sorted = rows.count > 1 ? rows.sorted {
            ($0.placement.group, $0.placement.rank, $0.index) < ($1.placement.group, $1.placement.rank, $1.index)
        } : rows
        var result: [ContextMenuEntry] = []
        result.reserveCapacity(sorted.count)
        var lastSection: (MenuGroup, Int)?
        for row in sorted {
            let section = (row.placement.group, row.placement.rank / 100)
            if let lastSection, lastSection != section { result.append(.separator) }
            lastSection = section
            switch row.placement.style {
            case .item: result.append(.action(row.id))
            case .choices: result.append(.choices(row.id))
            case .submenu:
                result.append(.submenu(row.id, entries(childrenByParent[row.id] ?? [], childrenByParent: childrenByParent)))
            }
        }
        return result
    }
}
