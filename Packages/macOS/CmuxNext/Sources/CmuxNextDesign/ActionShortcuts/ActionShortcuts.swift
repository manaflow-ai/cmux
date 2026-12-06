public import AppKit

/// The key bindings as a view outside the action registry's module reads them: a tooltip's key
/// (``NSView/themedToolTipAction``) and a hand-built menu row's (``show(_:on:)``). One per app, held by the settings
/// the App fills (``DesignSettings/actionShortcuts``); the App installs the registry's reads once (`AppServices`), so every surface shows the binding as it is now: a person's override, a cleared key (nothing),
/// a chord (`⌘J I`). No control keeps a copy of a binding (Lawrence 2026-12-04: "make sure that if it has a keyboard
/// shortcut (maybe even a user configured keyboard shortcut), we will render the proper keyboard shortcut").
@MainActor
public final class ActionShortcuts {
    public init() {}

    /// An action's keys as text (`⌘N`, a chord's `⌘J I`), nil without a binding. Nil before the App installs it (a test
    /// with no App): no key shows.
    public var display: (@MainActor (String) -> String?)?
    /// Draws an action's key on a menu row as the registry's own rows do (a native key equivalent, or a trailing badge
    /// for a chord), and clears it without a binding. Nil before the App installs it.
    public var showOnMenuItem: (@MainActor (String, NSMenuItem) -> Void)?

    /// Installs the registry's reads (the App, once): `display` for ``display``, `menuRow` for ``showOnMenuItem``.
    public func install(display: @escaping @MainActor (String) -> String?, menuRow: @escaping @MainActor (String, NSMenuItem) -> Void) {
        (self.display, showOnMenuItem) = (display, menuRow)
    }

    /// `action`'s keys now; nil for none.
    public func keys(for action: String) -> String? {
        guard let keys = display?(action), !keys.isEmpty else { return nil }
        return keys
    }

    /// Shows `action`'s key on a row of a menu built by hand (the terminal's Copy and Paste, a page's Back), as bound now.
    public func show(_ action: String, on item: NSMenuItem) {
        showOnMenuItem?(action, item)
    }
}
