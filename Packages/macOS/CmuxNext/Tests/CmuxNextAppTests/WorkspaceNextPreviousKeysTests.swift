import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextDesign
import CmuxNextSettings
@testable import CmuxNextSidebar
import Foundation
import Testing

/// Next / Previous Workspace (`workspace.next` / `workspace.previous`, Aziz 2026-12-18) ship with no keys: people
/// bind them on Settings > Shortcuts or in keybindings.json. They walk only the workspaces in sidebar order: a collapsed
/// group is one stop, an expanded group's workspaces are each a stop, and the walk wraps at both ends.
@MainActor @Suite(.serialized) struct WorkspaceNextPreviousKeysTests {
    static let next: ActionID = "workspace.next", previous: ActionID = "workspace.previous"

    /// Whether the catalog the app links (the pinned cmux-app-ffi release) has the actions yet: the key and shortcut
    /// list tests wait for the re-pin of their Rust rows (BoundActionCatalogTests.awaitingRepin); the walk tests do not.
    static var pinned: Bool { ActionRegistry.standard().descriptor(for: next) != nil }

    static func registry() -> ActionRegistry {
        let registry = ActionRegistry.standard()
        for id in [next, previous] { registry.bind(id, invoke: { _ in }) }
        return registry
    }

    /// The command `shortcut` runs in `surface`, as the window's key router resolves it.
    static func winner(_ shortcut: Shortcut, in surface: String, _ registry: ActionRegistry) -> String? {
        let context = KeyContext([KeyContext.surfaceKind: .string(surface)])
        guard case .object(let report)? = KeybindingReports.resolve(KeybindingReports.text([shortcut]), context: context,
                                                                     registry: registry, window: nil),
              report["outcome"]?.stringValue == "run", case .object(let winner)? = report["winner"] else { return nil }
        return winner["command"]?.stringValue
    }

    /// The shortcut list's rows of `id`, as Settings > Shortcuts and `keybinding.list` show them.
    static func rows(of id: ActionID, _ registry: ActionRegistry) -> [[String: JSONValue]] {
        guard case .object(let page) = KeybindingReports.pageList([:], registry: registry),
              case .array(let rows)? = page["bindings"] else { return [] }
        return rows.compactMap { row -> [String: JSONValue]? in
            guard case .object(let entry) = row, entry["command"]?.stringValue == id.rawValue else { return nil }
            return entry
        }
    }

    @Test func theAppBindsBothActions() {
        guard Self.pinned else { return }
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        #expect(services.registry.isBound(Self.next))
        #expect(services.registry.isBound(Self.previous))
        #expect(!services.registry.uncataloguedBindings.contains(Self.next))
        #expect(!services.registry.uncataloguedBindings.contains(Self.previous))
    }

    /// Unbound by default; a key the person records runs the action and shows as theirs in the shortcut list.
    @Test func aRecordedKeyRunsTheAction() {
        guard Self.pinned else { return }
        let registry = Self.registry()
        let chosen = Shortcut("j", modifiers: [.control, .option, .command])
        #expect(Self.rows(of: Self.next, registry).compactMap { $0["key"]?.stringValue }.allSatisfy(\.isEmpty))
        #expect(Self.winner(chosen, in: "terminal", registry) == nil, "the chosen key already runs something")
        registry.setShortcutOverride(chosen, for: Self.next)
        #expect(Self.winner(chosen, in: "terminal", registry) == Self.next.rawValue)
        #expect(Self.rows(of: Self.next, registry).first?["source"]?.stringValue == "user")
        registry.removeShortcutOverride(for: Self.next)
        #expect(Self.winner(chosen, in: "terminal", registry) == nil)
    }

    // The walk: the sidebar's top block (Home, the App Store), a loose workspace, an expanded group of two, a
    // collapsed group of two and a last loose workspace.

    static func ws(_ id: String) -> SidebarWorkspace { SidebarWorkspace(id: WorkspaceID(id), title: id) }
    static let open = GroupID("open"), shut = GroupID("shut")

    static func model() -> SidebarModel {
        let block = SidebarSection(
            kind: .custom(SidebarCustomSection(id: SidebarLayoutDocument.topSectionID.rawValue, title: "", showsTitle: false)), nodes: [])
        let list = SidebarSection(kind: .machine(SidebarMachine(id: .local, name: "This Mac", kind: .local)), nodes: [
            .workspace(ws("first")),
            .group(SidebarGroup(id: open, name: "Open", color: .red, isCollapsed: false, workspaces: [ws("open-1"), ws("open-2")])),
            .group(SidebarGroup(id: shut, name: "Shut", color: .green, isCollapsed: true, workspaces: [ws("shut-1"), ws("shut-2")])),
            .workspace(ws("last")),
        ])
        return SidebarModel(sections: [block, list])
    }

    /// Presses `count` times from `start` with the bound actions' walk, under `settings`.
    static func presses(_ count: Int, by offset: Int, from start: SidebarItem, _ settings: SidebarNavigationSettings = .defaults) -> [SidebarItem] {
        let model = model(), walk = SidebarNavigation.stepping(settings, scope: SidebarNavigation.workspacesScope)
        var at = start, seen: [SidebarItem] = []
        for _ in 0..<count {
            guard let step = model.step(from: at, by: offset, walk) else { break }
            // A collapsed group shows its first workspace (SidebarNavigation.activate); the next press starts there.
            if case .group(let id) = step, let first = model.group(id)?.workspaces.first { at = .workspace(first.id) } else { at = step }
            seen.append(step)
        }
        return seen
    }

    static let cycle: [SidebarItem] = [.workspace(WorkspaceID("open-1")), .workspace(WorkspaceID("open-2")), .group(shut),
                                       .workspace(WorkspaceID("last")), .workspace(WorkspaceID("first"))]

    @Test func nextWalksEveryWorkspaceInSidebarOrderAndWraps() throws {
        try #require(Self.model().itemOrder.items.contains(.topItem(LayoutItemID("itm_home"))), "no Home in the sidebar")
        #expect(Self.presses(5, by: 1, from: .workspace(WorkspaceID("first"))) == Self.cycle)
    }

    @Test func previousWalksBackAndWraps() {
        let back: [SidebarItem] = [.workspace(WorkspaceID("last")), .group(Self.shut), .workspace(WorkspaceID("open-2")),
                                   .workspace(WorkspaceID("open-1")), .workspace(WorkspaceID("first"))]
        #expect(Self.presses(5, by: -1, from: .workspace(WorkspaceID("first"))) == back)
    }

    @Test func aCollapsedGroupIsOneStopAndItsMembersAreNone() {
        let all = Self.presses(10, by: 1, from: .workspace(WorkspaceID("first")))
        #expect(!all.contains(.workspace(WorkspaceID("shut-1"))) && !all.contains(.workspace(WorkspaceID("shut-2"))))
        // Shown from the collapsed group (its first member), Next goes on past it and Previous back before it.
        #expect(Self.presses(1, by: 1, from: .workspace(WorkspaceID("shut-1"))) == [.workspace(WorkspaceID("last"))])
        #expect(Self.presses(1, by: -1, from: .workspace(WorkspaceID("shut-1"))) == [.workspace(WorkspaceID("open-2"))])
    }

    @Test func itNeverLandsOnHomeAndWrapsWithSteppingWrapsOff() {
        let settings = SidebarNavigationSettings(stepping: .allItems, steppingWraps: false)
        let all = Self.presses(12, by: 1, from: .workspace(WorkspaceID("first")), settings)
        #expect(all.count == 12, "the walk stopped: \(all)")
        #expect(!all.contains { if case .topItem = $0 { true } else { false } }, "the walk visited a top item: \(all)")
        // From Home (shown by a click), Next goes to the first workspace.
        #expect(Self.presses(1, by: 1, from: .topItem(LayoutItemID("itm_home"))) == [.workspace(WorkspaceID("first"))])
    }
}
