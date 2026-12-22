import AppKit
import CmuxNextActions
import CmuxNextCompat
import CmuxNextPalette
@testable import CmuxNextApp
import Testing

/// Every catalog action placed in a main menu (`mainMenu`) shows in the
/// built menu bar under that top menu (menu audit S10/S11, hq #2015). The
/// bar never read the Help placements, so Send Feedback, Documentation and
/// the rest were in no menu, and the app menu listed About cmux twice.
@MainActor @Suite struct MainMenuPlacementTests {
    /// The action ids of every registry item anywhere under `menu`.
    static func actionIDs(in menu: NSMenu) -> [String] {
        menu.items.flatMap { item -> [String] in
            var ids = (item.representedObject as? String).map { [$0] } ?? []
            if let submenu = item.submenu { ids += actionIDs(in: submenu) }
            return ids
        }
    }

    static func topMenu(_ placement: ActionMainMenu, in bar: NSMenu) -> NSMenu? {
        // macOS finds the Help menu through `NSApp.helpMenu` (its search field).
        if placement == .help {
            return bar.items.compactMap(\.submenu).first { $0 === NSApp.helpMenu }
        }
        if placement == .app { return bar.items.first?.submenu }
        let title: String? = switch placement {
        case .file: Strings.menuFile
        case .edit: Strings.menuEdit
        case .view: Strings.menuView
        case .server: Strings.menuServer
        case .window: Strings.menuWindow
        case .app, .help: nil
        }
        return bar.items.first { $0.title == title }?.submenu
    }

    @Test func compactMainMenuPlacementsStayInTheirTopMenu() {
        _ = NSApplication.shared
        let registry = ActionRegistry.standard()
        let bar = MainMenu.make(registry: registry)
        var missing: [String] = []
        for (placement, ids) in MainMenu.compactActionIDs {
            guard let menu = Self.topMenu(placement, in: bar) else {
                missing.append("no \(placement) menu")
                continue
            }
            let shown = Set(Self.actionIDs(in: menu))
            for id in ids where !shown.contains(id.rawValue) {
                missing.append("\(id) not in the \(placement) menu")
            }
        }
        #expect(missing.isEmpty, "\(missing.count) compact placements missing:\n\(missing.joined(separator: "\n"))")
    }

    /// A catalog placement alone can disappear from the compact File menu or the sidebar's curated rows.
    @Test func newWorkspaceGroupRunsWithoutAWorkspaceFromAllThreeMenus() throws {
        _ = NSApplication.shared
        let registry = ActionRegistry.standard()
        var runs = 0
        registry.bind("newWorkspaceGroup", invoke: { invocation in
            #expect(invocation.origin == .user)
            #expect(invocation.target == nil)
            #expect(invocation["workspace"] == nil)
            runs += 1
        })
        let file = try #require(Self.topMenu(.file, in: MainMenu.make(registry: registry)))
        for menu in [file, registry.makeContextMenu(for: .sidebarNew), registry.makeContextMenu(for: .sidebarBackground)] {
            let indices = menu.items.indices.filter {
                let item = menu.items[$0]
                return !item.isHidden && ActionRegistry.menuRun(of: item)?.id == "newWorkspaceGroup"
            }
            try #require(indices.count == 1, "Expected one New Workspace Group in \(menu.items.map(\.title))")
            menu.performActionForItem(at: indices[0])
        }
        #expect(runs == 3)
    }

    @Test func removedMainMenuActionsResolveFromPaletteSearch() {
        let registry = ActionRegistry.standard()
        // Give the provider every catalog fact so target-sensitive actions are included in
        // this catalog-level reachability check; runtime palette filtering still follows focus.
        registry.context = registry.descriptors.reduce(into: ActionContext()) { $0.formUnion($1.requires) }
        let items = RegistryPaletteProvider(registry: registry, includeUnbound: true).makeItems()
        let actionIDs = Set(items.compactMap(\.actionID))
        // Empty and current-workspace creation must both stay searchable, even with a File menu item.
        #expect(actionIDs.contains("newWorkspaceGroup"))
        #expect(actionIDs.contains("workspace.moveToNewGroup"))
        for id in MainMenu.removedMainMenuActionIDs {
            #expect(actionIDs.contains(id), "removed menu action \(id) is not palette-searchable")
        }
    }

    @Test func compactMenuCountsMatchAudit() {
        _ = NSApplication.shared
        let registry = ActionRegistry.standard()
        let bar = MainMenu.make(registry: registry)
        // The audit counts the rows a menu shows. An alternate (Edit's Opt-Shift-Cmd-V Paste and
        // Match Style, #27619) takes its primary's row while Option is held, so it adds none; a hidden item (a palette-only
        // action's key holder, ``ActionID/isPaletteOnly``) shows none.
        let counts = ActionMainMenu.allCases.reduce(into: [ActionMainMenu: Int]()) { result, menu in
            result[menu] = Self.topMenu(menu, in: bar)?.items.filter { !$0.isSeparatorItem && !$0.isAlternate && !$0.isHidden }.count ?? 0
        }
        // Install an Earlier Nightly… (Leo 2026-11-02); one Quit (CMUX-630, Leo 2026-11-15). Set Up cmux… is in Help.
        #expect(counts[.app] == 9)
        // New Terminal Tab (`newSurface`, Leo #60727). Screen Sharing's File item is hidden: it is palette-only (Lawrence 2026-12-07).
        #expect(counts[.file] == 17)
        #expect(counts[.edit] == 7)
        // The right sidebar and Feed rows left with #41025; Split Right and Split Down (Leo #60854);
        // Toggle Right Dock (⌥⌘B) directly beneath Toggle Left Sidebar (#74660).
        #expect(counts[.view] == 13)
        #expect(counts[.server] == 2)
        // Merge All Windows (Leo 2026-10-29); New / Previous / Next Space (2026-11-15); Go to Longest-Waiting Agent and
        // Allow and Go to Next Waiting Agent (`agent.triage.next`, `agent.triage.answer`, Leo #63099).
        #expect(counts[.window] == 15)
        #expect(counts[.help] == 6)
        #expect(NSApp.helpMenu.map { Self.actionIDs(in: $0).contains("home.showSetup") } == true)
    }

    /// The space keys show where a person looks for them (Lawrence, Nov 15: "sidebar needs keyboard shortcuts
    /// for making new spaces"): Window lists New Space, Previous Space and Next Space with their keys,
    /// Ctrl-Opt-Cmd-N, -H and -L. The compact bar had left every space action out.
    @Test func windowMenuShowsTheSpaceKeys() throws {
        _ = NSApplication.shared
        let registry = ActionRegistry.standard()
        let window = try #require(Self.topMenu(.window, in: MainMenu.make(registry: registry)))
        for (id, key) in [("space.new", "n"), ("space.previous", "h"), ("space.next", "l")] {
            let row = try #require(window.items.first { $0.representedObject as? String == id }, "\(id) not in Window")
            #expect(row.keyEquivalent == key, "\(id): \(row.keyEquivalent)")
            #expect(row.keyEquivalentModifierMask.intersection([.control, .option, .shift, .command]) == [.control, .option, .command], "\(id)")
        }
    }

    /// A rebind reaches the menu bar's key equivalents (feedback: Cmd-B moved to another action still toggled the
    /// sidebar, because AppKit matched the menu's stale Cmd-B before the key router). `MainMenu.make` installs
    /// ``MenuShortcutSync``; the refresh comes one main-actor hop after the change.
    @Test(.timeLimit(.minutes(1))) func menuKeyEquivalentsRefreshWhenRegistryShortcutsChange() async throws {
        _ = NSApplication.shared
        let registry = ActionRegistry.standard()
        let bar = MainMenu.make(registry: registry)
        let view = try #require(Self.topMenu(.view, in: bar))
        let sidebar = try #require(view.items.first { $0.representedObject as? String == "toggleSidebar" })
        let window = try #require(Self.topMenu(.window, in: bar))
        let newWindow = try #require(window.items.first { $0.representedObject as? String == "newWindow" })
        let defaultShortcut = try #require(registry.effectiveShortcut(for: "toggleSidebar"))
        #expect(sidebar.keyEquivalent == defaultShortcut.key)
        #expect(sidebar.keyEquivalentModifierMask == defaultShortcut.modifiers)

        registry.setShortcutOverride(Shortcut("x", modifiers: [.command, .shift]), for: "toggleSidebar")
        try await Self.until { sidebar.keyEquivalent == "x" }
        #expect(sidebar.keyEquivalentModifierMask == [.command, .shift])

        // Two rebinds in one turn: the bar ends on both (one refresh for the burst).
        registry.setShortcutOverride(Shortcut("b", modifiers: [.command]), for: "newWindow")
        registry.setShortcutOverride(nil, for: "toggleSidebar")
        try await Self.until { newWindow.keyEquivalent == "b" && sidebar.keyEquivalent.isEmpty }
        #expect(sidebar.keyEquivalentModifierMask.isEmpty)
        #expect(newWindow.keyEquivalentModifierMask == [.command])
    }

    /// Waits for `condition` (a refresh one main-actor hop away) up to a deadline.
    static func until(_ condition: () -> Bool, within timeout: Duration = .seconds(10),
                      sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + timeout
        // test harness: the menu refresh runs on a later main-actor turn; yield until it has.
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition(), "timed out", sourceLocation: sourceLocation)
    }

    /// One Quit (CMUX-630, Leo 2026-11-15: "we should just have the one quit and it's the same quit when i right
    /// click the icon in the dock"): the cmux menu ends with Quit cmux (Cmd-Q) and no other quit; the quits that end
    /// the sessions stay command palette rows.
    @Test func appMenuHasOneQuit() throws {
        _ = NSApplication.shared
        let registry = ActionRegistry.standard()
        let app = try #require(MainMenu.make(registry: registry).items.first?.submenu)
        let quits = app.items.filter { ($0.representedObject as? String)?.hasPrefix("quit") == true }
        #expect(quits.map { $0.representedObject as? String } == ["quit"], "quit rows: \(app.items.map(\.title))")
        #expect(app.items.last?.representedObject as? String == "quit")
        #expect(quits.first?.keyEquivalent == "q")
        for id: ActionID in ["quitEndSessions", "quitEndEverything"] {
            #expect(MainMenu.removedMainMenuActionIDs.contains(id), "\(id) is not a palette-only row")
        }
    }

    @Test func appMenuStartsWithOneAbout() throws {
        _ = NSApplication.shared
        let registry = ActionRegistry.standard()
        let app = try #require(MainMenu.make(registry: registry).items.first?.submenu)
        let about = try #require(registry.title(for: "about"))
        #expect(app.items.filter { $0.title == about }.count == 1, "About rows: \(app.items.map(\.title))")
        #expect(app.items.first?.representedObject as? String == "about", "first row: \(app.items.first?.title ?? "none")")
    }
}
