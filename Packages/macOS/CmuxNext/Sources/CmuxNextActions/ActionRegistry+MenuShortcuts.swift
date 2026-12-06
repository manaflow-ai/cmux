public import AppKit
import CmuxNextCompat

/// One way a menu row shows its action's key (Lawrence 2026-12-04: "every single tooltip and context menu ... render
/// the proper keyboard shortcut ... must handle if user has a custom keyboard shortcut too"). Every registry row (the
/// menu bar, right-click menus, the dock and menu bar menus) draws its key here, from the bindings as they are now: a
/// person's override, a cleared key (nothing), a chord.
extension ActionRegistry {
    /// Shows `id`'s key on `item` as bound now. One key is the row's native key equivalent: right-aligned in the menu's
    /// key column in its secondary ink, and the key AppKit matches. A key AppKit cannot hold (a chord `⌘J I`, a numbered
    /// family `⌘1…9`) shows as the row's trailing badge, in the same place and ink. No key: neither.
    public func showShortcut(of id: ActionID, on item: NSMenuItem) {
        let id = canonicalID(for: id)
        // The keys every surface shows (the palette, tooltips, Settings): one key as itself, else as text.
        let shown = shortcutDisplay(for: id)
        // A numbered family (`⌘1…9`) never holds a key equivalent, even bound to one key: its key carries a digit
        // argument the menu row cannot pass (a row with ⌃⌘0 would run it with none).
        let family = descriptor(for: id)?.shortcutFamily != nil
        if !family, let shortcut = shownShortcut(for: id), shown == shortcut.displayString {
            (item.keyEquivalent, item.keyEquivalentModifierMask) = (shortcut.key, shortcut.modifiers)
            setShortcutBadge(nil, on: item)
        } else {
            (item.keyEquivalent, item.keyEquivalentModifierMask) = ("", [])
            setShortcutBadge(shown, on: item)
        }
    }

    /// Clears the key a row draws: its key equivalent and a badge ``showShortcut(of:on:)`` drew, never a badge someone
    /// else set. For a row per object (a history entry), and a row that says why it is disabled: AppKit lays a menu
    /// item's subtitle under the shortcut column, so its reason drew through the key (⌥⌘T over "Pinned tabs stay open.").
    /// Such a row shows the reason and no key; the key still runs the action from the main menu.
    public func hideShortcut(on item: NSMenuItem) {
        (item.keyEquivalent, item.keyEquivalentModifierMask) = ("", [])
        setShortcutBadge(nil, on: item)
    }

    /// The keys a badge shows on `item` (tests and the guard): nil while ``showShortcut(of:on:)`` drew none.
    public func shortcutBadge(on item: NSMenuItem) -> String? { shortcutBadges.object(forKey: item) as String? }

    /// Shows the key of every row ``makeMenuItem(for:)`` made in `menu` and its submenus as bound now. The menu bar is
    /// built once, so the App runs this on every binding change (a rebind in Settings or cmux.json shows at once, with no
    /// restart). Right-click menus are built at each open and need none. Rows that run an action on an object of
    /// their own (a payload) keep what their builder drew.
    public func refreshShortcuts(in menu: NSMenu) {
        for item in menu.items {
            if let submenu = item.submenu { refreshShortcuts(in: submenu) }
            guard item.action == #selector(ActionMenuTarget.performAction(_:)), let raw = item.representedObject as? String else { continue }
            showShortcut(of: ActionID(rawValue: raw), on: item)
        }
    }

    /// Keeps `menu`'s keys the bindings as they are now: the menu bar is built once, so on each rebind (Settings >
    /// Keyboard Shortcuts, cmux.json, keybindings.json) its rows draw their new keys with no restart
    /// (``refreshShortcuts(in:)``). One menu at a time: a new call (the menu bar replaced) cancels the last.
    /// task-owner: this registry (``menuShortcutsTask``); event-driven (Observation).
    @discardableResult
    public func followShortcuts(in menu: NSMenu) -> Task<Void, Never> {
        let bindings = ObservationStream({ [weak self] () -> ObservationTrigger<Int> in
            self?.readBindings()
            return ObservationTrigger(0)
        })
        menuShortcutsTask?.cancel()
        let task = Task { [weak menu, weak self] in
            // The first value too: a rebind between the build and this task's first read (cmux.json applied at launch)
            // would be lost if the first were skipped as "the keys the menu was built with".
            for await _ in bindings {
                guard let menu, let self else { return }
                self.refreshShortcuts(in: menu)
            }
        }
        menuShortcutsTask = task
        return task
    }

    /// Reads every binding a key shown in a menu depends on (overrides, chords, alternates, keybindings.json layers,
    /// features turned off), so an observation that calls this wakes on any rebind and on nothing else.
    public func readBindings() {
        _ = (shortcutOverrides.count, chordOverrides.count, alternateShortcuts.count, disabledFeatures.count)
        _ = keyBindingLayers
    }

    private func setShortcutBadge(_ keys: String?, on item: NSMenuItem) {
        if let keys, !keys.isEmpty {
            if shortcutBadge(on: item) != keys { item.badge = NSMenuItemBadge(string: keys) }
            shortcutBadges.setObject(keys as NSString, forKey: item)
        } else if shortcutBadges.object(forKey: item) != nil {
            item.badge = nil
            shortcutBadges.removeObject(forKey: item)
        }
    }
}
