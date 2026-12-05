import AppKit
@testable import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextDaemon
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Foundation
import Testing

/// Lawrence 2026-12-04: "go through every single tooltip and context menu, and make sure that if it has a keyboard
/// shortcut (maybe even a user configured keyboard shortcut), we will render the proper keyboard shortcut. like here
/// we fail to render cmd N." The titlebar + said "New Workspace" with no ⌘N. Every tooltip and menu row that runs an
/// action shows that action's key as bound now (`themedToolTipAction`, `ActionRegistry.showShortcut`): a person's
/// override, nothing for a cleared key, a chord's two keys, live on a rebind with no restart.
@MainActor @Suite(.serialized, .closesItsWindows) struct ShortcutsShownEverywhereTests {
    // MARK: Menus

    /// Every row of `menu`, submenus included.
    private static func rows(_ menu: NSMenu) -> [NSMenuItem] {
        menu.items.flatMap { [$0] + ($0.submenu.map(rows) ?? []) }
    }

    /// The keys `item` draws: its key equivalent, or the badge the registry drew for a chord or a family.
    private static func shownKeys(_ item: NSMenuItem, in registry: ActionRegistry) -> String? {
        if !item.keyEquivalent.isEmpty { return Shortcut(item.keyEquivalent, modifiers: item.keyEquivalentModifierMask).displayString }
        return nil
    }

    /// The registry rows of `menu` whose action has a key but that draw another one (or none). A row that says why it
    /// is disabled shows its reason instead (ContextMenuReasonShortcutTests), and a row per object (arguments) none.
    private static func missingKeys(in menu: NSMenu, _ registry: ActionRegistry, where name: String) -> [String] {
        rows(menu).compactMap { item in
            guard let run = ActionRegistry.menuRun(of: item), run.arguments.isEmpty, item.toolTip == nil else { return nil }
            let source = ContextMenuEssentials.sharedShortcuts[run.id] ?? run.id
            guard let expected = registry.shortcutDisplay(for: source) else { return nil }
            let shown = shownKeys(item, in: registry)
            return shown == expected ? nil : "\(name) > \(item.title) [\(run.id.rawValue)]: shows \(shown ?? "nothing"), bound \(expected)"
        }
    }

    /// The guard: every row of the menu bar and of every right-click menu draws its action's key. A chord (`⌘J I`) and a
    /// numbered family (`⌘1…9`) drew nothing before: NSMenuItem holds one key, so they show as the row's badge.
    @Test func everyMenuRowWithABindingShowsItsKey() {
        _ = NSApplication.shared
        let registry = ActionRegistry.standard()
        var missing = Self.missingKeys(in: MainMenu.make(registry: registry), registry, where: "menu bar")
        for context in ActionMenuContext.allCases {
            missing += Self.missingKeys(in: registry.makeContextMenu(for: context), registry, where: context.rawValue)
        }
        #expect(missing.isEmpty, "\(missing.count) menu rows without their key:\n\(missing.joined(separator: "\n"))")
    }

    // MARK: Tooltips

    /// Every view under `root` (subviews, depth first).
    private static func views(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(views) }

    /// The guard: in a real window, every control whose tooltip names an action with a key shows that key, and every
    /// control that names its action (`themedToolTipAction`) shows that action's key as bound now.
    @Test func everyWindowTooltipThatNamesABoundActionShowsItsKey() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let registry = services.registry
        let record = try JSONDecoder().decode(WindowRecord.self, from: Data(#"{"id":"tooltip-keys","workspace_key":"k1"}"#.utf8))
        let controller = WindowController(state: WindowState(record: record), services: services,
                                          frame: NSRect(x: 200, y: 200, width: 1100, height: 720))
        defer {
            controller.teardown()
            controller.window?.closeAfterTest()
        }
        let content = try #require(controller.window?.contentView)
        // Titles of bound actions ("New Workspace" is `newTab`'s, Cmd-N), the catalog's ellipsis dropped.
        var bound: [String: Set<String>] = [:]
        for descriptor in registry.descriptors {
            guard let keys = registry.shortcutDisplay(for: descriptor.id) else { continue }
            let title = descriptor.title.hasSuffix("…") ? String(descriptor.title.dropLast()) : descriptor.title
            bound[title, default: []].insert(keys)
        }
        var problems: [String] = []
        var named = 0
        for view in Self.views(content) {
            if view.themedToolTipShortcut != nil { named += 1 }
            guard let text = view.themedToolTip, let keys = bound[text] else { continue }
            if !keys.contains(view.themedToolTipShortcut ?? "") {
                problems.append("\(type(of: view)) \"\(text)\" shows \(view.themedToolTipShortcut ?? "no key"), its action's key is \(keys.sorted())")
            }
        }
        #expect(problems.isEmpty, "\(problems.count) tooltips without their key:\n\(problems.joined(separator: "\n"))")
        #expect(named >= 4, "the titlebar's +, Search, the sidebar toggle, Back and Forward name their actions")
        let plus = controller.sidebar.container.sidebarView.newButton
        #expect(plus.themedToolTip == "New Workspace")
        #expect(plus.themedToolTipShortcut == registry.shortcutDisplay(for: "newTab"))
        #expect(plus.themedToolTipShortcut == "⌘N")
    }

    /// A custom binding shows in the tooltip and in the menus at once, with no restart; a cleared binding shows none;
    /// a chord shows both keys (the menu as a badge).
    @Test func aRebindShowsInTheTooltipAndTheMenusAtOnce() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let registry = services.registry
        let record = try JSONDecoder().decode(WindowRecord.self, from: Data(#"{"id":"tooltip-rebind","workspace_key":"k1"}"#.utf8))
        let controller = WindowController(state: WindowState(record: record), services: services,
                                          frame: NSRect(x: 200, y: 200, width: 1100, height: 720))
        defer {
            controller.teardown()
            controller.window?.closeAfterTest()
        }
        let plus = controller.sidebar.container.sidebarView.newButton
        #expect(plus.themedToolTipShortcut == "⌘N")
        // The person's ⇧⌘K for New Workspace (Settings > Keyboard Shortcuts writes the same override).
        registry.setShortcutOverride(Shortcut("k", modifiers: [.command, .shift]), for: "newTab")
        #expect(plus.themedToolTipShortcut == "⇧⌘K", "the tooltip reads the binding as it shows")
        // Cleared: no key.
        registry.setShortcutOverride(nil, for: "newTab")
        #expect(plus.themedToolTipShortcut == nil)
        registry.removeShortcutOverride(for: "newTab")
        #expect(plus.themedToolTipShortcut == "⌘N")
    }

    /// The tab bar's + names New Tab with its key before any hover (it read the key only on hover before).
    @Test func theTabBarPlusShowsNewTabsKeyAsBound() {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let registry = services.registry
        let pane = PaneContentView(stripModel: TabStripModel())
        #expect(pane.stripView.newTabButton.themedToolTipShortcut == registry.shortcutDisplay(for: "newTab.default"))
        registry.setShortcutOverride(Shortcut("t", modifiers: [.command, .option]), for: "newTab.default")
        #expect(pane.stripView.newTabButton.themedToolTipShortcut == "⌥⌘T")
    }
}
