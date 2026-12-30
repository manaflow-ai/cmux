import AppKit

/// A right-click menu's row for one of the person's own actions (cmux.json `actions`), which the catalog does not
/// list: a key their layout names (``ContextMenuLayout/isOwn(_:)``). It runs on the menu's target like the rows
/// beside it.
public enum OwnActionRow {
    /// Starts reading the picture the person gave `action` as its icon, so the menus built after it draw it and none
    /// waits for the disk. Nil when there is nothing to read; a repository's action is no row, so its file is not read.
    @discardableResult
    public static func loadPicture(of action: Action, in registry: ActionRegistry) -> Task<Void, Never>? {
        guard ContextMenuLayout.isOwn(action.id.rawValue), case .image(let file) = action.menuIcon else { return nil }
        // task-owner: one read of one file; it ends with it.
        return Task { await registry.menuIcons.pictures.load(file) }
    }

    /// The own action `id` as a descriptor; nil while it is not registered, and for every other id the
    /// catalog lacks, so no other uncatalogued action becomes a row.
    static func descriptor(for id: ActionID, in registry: ActionRegistry) -> ActionDescriptor? {
        guard ContextMenuLayout.isOwn(id.rawValue) else { return nil }
        return registry.action(for: id).map(ActionRegistry.synthesizedDescriptor(for:))
    }

    /// The icon the person gave the action, sized as the rows beside it; nil without one.
    static func icon(for id: ActionID, in registry: ActionRegistry) -> NSImage? {
        guard ContextMenuLayout.isOwn(id.rawValue) else { return nil }
        return switch registry.action(for: id)?.menuIcon {
        case .symbol(let name): registry.symbolOverride?(name, NSFont.menuFont(ofSize: 0).pointSize) ?? registry.menuIcons.symbol(named: name)
        case .image(let file): registry.menuIcons.pictures[file]
        case nil: nil
        }
    }

    /// Settings > Menus' rows of the own actions in `layout`. While an action does not exist the menu leaves its
    /// row out; the editor still lists it, by the name it has in cmux.json, so it can be moved or hidden there.
    static func editorRows(of layout: ContextMenuLayout, in registry: ActionRegistry) -> [ContextMenuEditorMenu.Row] {
        layout.ownKeys.map { key in
            let action = registry.action(for: ActionID(rawValue: key))
            let symbol: String? = if case .symbol(let name) = action?.menuIcon { name } else { nil }
            return .init(key: key, title: action?.title ?? String(key.dropFirst(ContextMenuLayout.ownPrefix.count)),
                         symbol: symbol, kind: .item, home: nil)
        }
    }
}
