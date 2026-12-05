import AppKit
@testable import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextCompat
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
        return registry.shortcutBadge(on: item)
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
    @Test func everyMenuRowWithABindingShowsItsKey() throws {
        _ = NSApplication.shared
        let registry = ActionRegistry.standard()
        var missing = Self.missingKeys(in: MainMenu.make(registry: registry), registry, where: "menu bar")
        for context in ActionMenuContext.allCases {
            missing += Self.missingKeys(in: registry.makeContextMenu(for: context), registry, where: context.rawValue)
        }
        #expect(missing.isEmpty, "\(missing.count) menu rows without their key:\n\(missing.joined(separator: "\n"))")
        // A numbered family (`⌘1…9`) is a key a key equivalent cannot hold: its row shows the badge and holds no key,
        // which would run the action with no digit.
        let family = try #require(registry.makeMenuItem(for: "selectWorkspaceByNumber"))
        #expect(registry.shortcutBadge(on: family) == "⌘1…9")
        #expect(family.keyEquivalent.isEmpty)
    }

    // MARK: Tooltips

    /// Every view under `root` (subviews, depth first).
    private static func views(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(views) }

    /// The guard: in a real window, every control whose tooltip names an action with a key shows that key, and every
    /// control that names its action (`themedToolTipAction`) shows that action's key as bound now.
    @Test func everyWindowTooltipThatNamesABoundActionShowsItsKey() async throws {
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
        // The sidebar toggle's title comes one main-actor hop after the window (its observation): wait for the
        // tooltips of the controls that name an action. A control with no text shows no tooltip, so no key to check.
        await Self.until { Self.views(content).allSatisfy { $0.themedToolTipAction == nil || $0.themedToolTip?.isEmpty == false } }
        var problems: [String] = []
        var named = 0
        for view in Self.views(content) {
            if let action = view.themedToolTipAction, view.themedToolTip?.isEmpty == false {
                named += 1
                let expected = registry.shortcutDisplay(for: ActionID(rawValue: action))
                if view.themedToolTipShortcut != expected {
                    problems.append("\(type(of: view)) \(view.themedToolTip ?? "") [\(action)]: \(view.themedToolTipShortcut ?? "no key"), bound \(expected ?? "none")")
                }
            }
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
    @Test func aRebindShowsInTheTooltipAndTheMenusAtOnce() async throws {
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
        let bar = MainMenu.make(registry: registry)
        let following = MainMenu.followShortcuts(of: bar, registry: registry)
        defer { following.cancel() }
        func menuRow() throws -> NSMenuItem {
            try #require(Self.rows(bar).first { ActionRegistry.menuRun(of: $0)?.id == "newTab" })
        }
        // Waits for the menu bar's redraw to show `keys` on the row, then puts back the App's one reader
        // (AppServices): another suite's App made during an await may have replaced it.
        func settle(showing keys: String?) async {
            await Self.until { (try? menuRow()).map { Self.shownKeys($0, in: registry) } == keys }
            ActionShortcuts.shared.display = { [weak registry] in registry?.shortcutDisplay(for: ActionID(rawValue: $0)) }
        }
        #expect(plus.themedToolTipShortcut == "⌘N")
        #expect(try menuRow().keyEquivalent == "n")
        // The person's ⇧⌘K for New Workspace (Settings > Keyboard Shortcuts writes the same override).
        registry.setShortcutOverride(Shortcut("k", modifiers: [.command, .shift]), for: "newTab")
        #expect(plus.themedToolTipShortcut == "⇧⌘K", "the tooltip reads the binding as it shows")
        let plusMenu = registry.makeContextMenu(for: .sidebarNew)
        let plusRow = Self.rows(plusMenu).first { ActionRegistry.menuRun(of: $0)?.id == "newTab" }
        if let plusRow { #expect(Self.shownKeys(plusRow, in: registry) == "⇧⌘K") }
        await settle(showing: "⇧⌘K")
        #expect(try menuRow().keyEquivalent == "k")
        #expect(try menuRow().keyEquivalentModifierMask == [.command, .shift])
        // Cleared: no key anywhere.
        registry.setShortcutOverride(nil, for: "newTab")
        #expect(plus.themedToolTipShortcut == nil)
        await settle(showing: nil)
        #expect(try menuRow().keyEquivalent.isEmpty)
        #expect(try registry.shortcutBadge(on: menuRow()) == nil)
        // A chord: both keys on the tooltip's keycap and the menu row's badge, no single key equivalent.
        registry.setChordOverride(ShortcutChord(Shortcut("j"), Shortcut("n", modifiers: [])), for: "newTab")
        #expect(plus.themedToolTipShortcut == "⌘J N")
        await settle(showing: "⌘J N")
        #expect(try menuRow().keyEquivalent.isEmpty)
        #expect(try registry.shortcutBadge(on: menuRow()) == "⌘J N")
        // Back to the default.
        registry.removeShortcutOverride(for: "newTab")
        #expect(plus.themedToolTipShortcut == "⌘N")
        await settle(showing: "⌘N")
        #expect(try menuRow().keyEquivalent == "n")
        #expect(try registry.shortcutBadge(on: menuRow()) == nil)
    }

    /// keybindings.json (the table's user layer, loaded as the app's file service loads it) shows as well as a Settings
    /// rebind: the rig's file `[{"key": "cmd+n", "command": "-newTab"}, {"key": "cmd+shift+k", "command": "newTab"}]`
    /// ran ⇧⌘K while the `+` and the File menu still said ⌘N (2026-12-05, cmux-lawrence-2).
    @Test func aKeybindingsFileKeyShowsInTheTooltipAndTheMenus() async throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let registry = services.registry
        let record = try JSONDecoder().decode(WindowRecord.self, from: Data(#"{"id":"tooltip-file-keys","workspace_key":"k1"}"#.utf8))
        let controller = WindowController(state: WindowState(record: record), services: services,
                                          frame: NSRect(x: 200, y: 200, width: 1100, height: 720))
        defer {
            controller.teardown()
            controller.window?.closeAfterTest()
        }
        let plus = controller.sidebar.container.sidebarView.newButton
        let bar = MainMenu.make(registry: registry)
        let following = MainMenu.followShortcuts(of: bar, registry: registry)
        defer { following.cancel() }
        func menuRow() throws -> NSMenuItem {
            try #require(Self.rows(bar).first { ActionRegistry.menuRun(of: $0)?.id == "newTab" })
        }
        func settle(showing keys: String?) async {
            await Self.until { (try? menuRow()).map { Self.shownKeys($0, in: registry) } == keys }
            ActionShortcuts.shared.display = { [weak registry] in registry?.shortcutDisplay(for: ActionID(rawValue: $0)) }
        }
        func file(user: [KeyBinding] = [], removals: [KeyBindingRemoval] = []) {
            _ = KeyBindingLoader(registry).load(KeyBindingLayers(app: registry.keyBindingLayers.app, user: user, removals: removals))
        }
        let shiftK = Shortcut("k", modifiers: [.command, .shift])
        // ⌘N removed, ⇧⌘K added.
        file(user: [KeyBinding(keys: [shiftK], command: "newTab", source: .user)],
             removals: [KeyBindingRemoval(command: "newTab", keys: [Shortcut("n")])])
        #expect(plus.themedToolTipShortcut == "⇧⌘K")
        let plusMenu = registry.makeContextMenu(for: .sidebarNew)
        if let plusRow = Self.rows(plusMenu).first(where: { ActionRegistry.menuRun(of: $0)?.id == "newTab" }) {
            #expect(Self.shownKeys(plusRow, in: registry) == "⇧⌘K")
        }
        await settle(showing: "⇧⌘K")
        #expect(try menuRow().keyEquivalent == "k")
        #expect(try menuRow().keyEquivalentModifierMask == [.command, .shift])
        // Every key removed (`-newTab`): no key anywhere, and the menu row no longer matches ⌘N.
        file(removals: [KeyBindingRemoval(command: "newTab")])
        #expect(plus.themedToolTipShortcut == nil)
        await settle(showing: nil)
        #expect(try menuRow().keyEquivalent.isEmpty)
        #expect(try registry.shortcutBadge(on: menuRow()) == nil)
        // A sequence: both keys on the keycap and the row's badge.
        file(user: [KeyBinding(keys: [Shortcut("j"), Shortcut("n", modifiers: [])], command: "newTab", source: .user)])
        #expect(plus.themedToolTipShortcut == "⌘J N")
        await settle(showing: "⌘J N")
        #expect(try registry.shortcutBadge(on: menuRow()) == "⌘J N")
        // The file emptied: the default again.
        file()
        #expect(plus.themedToolTipShortcut == "⌘N")
        await settle(showing: "⌘N")
        #expect(try menuRow().keyEquivalent == "n")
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

    /// Yields to the main actor until `done` holds, at most 1,000 times: the menu bar's observation redraws its rows
    /// one main-actor hop after a change. No clock: a slow host takes more hops, never a timeout.
    private static func until(_ done: () -> Bool) async {
        var hops = 0
        while !done(), hops < 1_000 {
            await Task.yield()
            hops += 1
        }
    }
}
