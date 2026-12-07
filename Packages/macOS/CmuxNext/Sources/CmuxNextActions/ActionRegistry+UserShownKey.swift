/// The key a person's keybindings.json gives an action, as every surface shows it (tooltips, menu rows, the palette).
/// The binding table already runs these entries (``RegistryKeyBindings/table`` puts the user layer last), but the shown
/// key read only cmux.json and the catalog: a person who bound New Workspace to ⇧⌘K in keybindings.json, or removed its
/// ⌘N there, still saw ⌘N on the `+` and in the File menu (Lawrence 2026-12-04: "must handle if user has a custom
/// keyboard shortcut too"). Display only: key dispatch keeps reading the table, and ``effectiveShortcut(for:)`` (which
/// builds the table's default entries) is unchanged.
extension ActionRegistry {
    enum UserShownKey: Equatable {
        /// The keys as pressed: one key, or a sequence (`⌘J`, then `N`).
        case keys([Shortcut])
        /// A removal took the key the action showed, and no entry adds one.
        case cleared
    }

    /// What keybindings.json does to `id`'s shown key; nil when it does not touch it. Its last plain entry for `id` (no
    /// argument: a numbered family's `⌘3` runs one tab, not the action) wins, as in the table. A removal clears the
    /// shown key when it takes every key of `id`, or the one key shown; cmux.json's own key stays, since a removal takes
    /// only default and app entries (``KeyBindingRemoval``).
    func userShownKey(for id: ActionID) -> UserShownKey? {
        let layers = keyBindingLayers
        if let entry = layers.user.last(where: { $0.command == id && $0.argument == nil && $0.arguments.isEmpty }) {
            return .keys(entry.keys)
        }
        guard shortcutOverrides[id] == nil, chordOverrides[id] == nil else { return nil }
        let removals = layers.removals.filter { $0.command == id && $0.when == .any }
        guard !removals.isEmpty else { return nil }
        if removals.contains(where: { $0.keys == nil }) { return .cleared }
        let shown = LeaderLayer(registry: self).shownDefaultChord(for: id).map { [$0.first, $0.second] }
            ?? effectiveShortcut(for: id).map { [$0] }
        guard let shown, removals.contains(where: { $0.keys == shown }) else { return nil }
        return .cleared
    }

    /// The one key a menu row matches for `id`, as shown: keybindings.json's single key, else
    /// ``effectiveShortcut(for:)``; nil when the shown key is a sequence or was removed.
    public func shownShortcut(for id: ActionID) -> Shortcut? {
        let id = canonicalID(for: id)
        switch userShownKey(for: id) {
        case .keys(let keys): return keys.count == 1 ? keys[0] : nil
        case .cleared: return nil
        case nil: return effectiveShortcut(for: id)
        }
    }
}
