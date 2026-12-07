import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import Foundation
import Observation
import Testing

/// The daemon sends the whole personal list on every personal change: a reorder, a pin, a group change, and the move
/// to the top a notification makes when that setting is on (so one per agent event). Three readers read that whole
/// list, and two of them the workspace list too: the theme coordinator's one observation (every workspace's theme,
/// then an apply over every window), each visible browser tab item's profile badge, and each window's profile control.
/// In a session of 1,451 workspaces each such change woke all of them.
///
/// The count (no clock): how many of those readers ONE change wakes, in a session of 200 workspaces and in one of
/// 2,000, each reader armed with `withObservationTracking` on what the app reads. Each test also prints what the old
/// reads woke for the same change.
@MainActor @Suite(.serialized)
struct PersonalChoiceReadersWakeTests {
    /// The browser tab items armed: a few windows' strips, the same number at every session size.
    static let tabItems = 40
    static let session = "s-local"
    static let room = ProfileID(rawValue: "room-a")

    static func key(_ index: Int) -> String { "pk-\(index)" }

    /// The personal rows: every tenth workspace has a theme, every seventh a browser profile; `order` gives each its index.
    static func rows(_ workspaces: Int, order: (Int) -> Int = { $0 }, edit: (inout PersonalWorkspace) -> Void = { _ in }) -> [PersonalWorkspace] {
        (0..<workspaces).map { index in
            var row = PersonalWorkspace(sessionID: session, workspaceKey: WorkspaceKey(rawValue: key(index)), index: order(index),
                                        browserProfileID: index % 7 == 0 ? BrowserProfileKey(rawValue: "work") : nil,
                                        theme: index % 10 == 0 ? "Dracula" : nil)
            edit(&row)
            return row
        }
    }

    static func personal(revision: UInt64, rows: [PersonalWorkspace], pins: [WorkspacePin] = []) -> PersonalState {
        var state = PersonalState(revision: revision, sessions: [SessionRecord(id: session)],
                                  profiles: [ProfileSnapshot(id: room, name: "A", index: 0)], pins: pins, workspaces: rows)
        state.browserProfiles = [BrowserProfileSnapshot(id: "work", name: "Work", index: 1)]
        return state
    }

    static func browserWorkspace(_ index: Int) -> WorkspaceSnapshot {
        let id = UInt64(index + 1)
        let pane = PaneSnapshot(id: PaneID(rawValue: id), tabs: [TabSnapshot(surface: SurfaceID(rawValue: id), kind: .browser, title: "Page",
                                                                              url: "https://example.com/\(index)")])
        let screen = ScreenSnapshot(id: ScreenID(rawValue: id), layout: .leaf(pane.id), panes: [pane])
        return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: id), key: WorkspaceKey(rawValue: key(index)), name: key(index), screens: [screen])
    }

    /// App services whose home store lists `workspaces` workspaces, one browser tab each, with personal state.
    static func services(_ workspaces: Int) throws -> AppServices {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let store = services.machines.local.store
        let json = #"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1","capabilities":["profiles-v1","personal-terminals-v1"]}"#
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(json.utf8))
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        var tree = DaemonTree(registryID: session, workspaces: (0..<workspaces).map(browserWorkspace))
        tree.personal = personal(revision: 1, rows: rows(workspaces))
        store.apply(snapshot: tree)
        try #require(store.workspaces.count == workspaces, "fixture: \(store.workspaces.count) of \(workspaces) workspaces")
        try #require(store.personal.workspaces.count == workspaces, "fixture: \(store.personal.workspaces.count) personal rows")
        try #require(services.browserProfiles.usesPersonalState, "fixture: the home store serves no personal state")
        return services
    }

    /// Counts the readers a change wakes: each reader is armed once, and fires at most once.
    final class Wakes: @unchecked Sendable {
        private let lock = NSLock()
        private var fired: [String: Int] = [:]
        func fire(_ reader: String) { lock.withLock { fired[reader, default: 0] += 1 } }
        var total: Int { lock.withLock { fired.values.reduce(0, +) } }
        func count(_ prefix: String) -> Int { lock.withLock { fired.filter { $0.key.hasPrefix(prefix) }.values.reduce(0, +) } }
    }

    /// Arms `readers` (name, read), runs `change`, and returns what it woke.
    static func wakes(_ readers: [(String, @MainActor () -> Void)], _ change: () -> Void) -> Wakes {
        let wakes = Wakes()
        for (name, read) in readers {
            withObservationTracking { read() } onChange: { wakes.fire(name) }
        }
        change()
        return wakes
    }

    /// The readers the app arms, and the old reads, for the first `tabItems` workspaces' browser tabs.
    static func readers(_ services: AppServices, state: WindowState) -> (now: [(String, @MainActor () -> Void)], old: [(String, @MainActor () -> Void)]) {
        let store = services.machines.local.store
        let coordinator = services.themes
        let shown = Array(store.workspaces.prefix(tabItems))
        var now: [(String, @MainActor () -> Void)] = [("theme", {
            _ = ThemeCoordinator.themeInputs(store, terminalThemes: coordinator.terminalThemes, workspaceBackgrounds: coordinator.workspaceBackgrounds,
                                             workspaceOpacities: coordinator.workspaceOpacities, appearanceScopes: coordinator.appearanceScopes)
        })]
        var old: [(String, @MainActor () -> Void)] = [("theme", { _ = store.personal.workspaces.map(\.theme) })]
        for workspace in shown {
            guard let tab = workspace.screens.first?.panes.first?.tabs.first else { continue }
            let id = workspace.id
            now.append(("tab", { _ = services.browserProfiles.tabBadge(for: tab, workspaceID: id, roomBrowserProfile: nil) }))
            old.append(("tab", {
                _ = services.machines.workspace(id: id)
                _ = store.personal.workspace(session: session, key: id)?.browserProfileID
            }))
        }
        let control = SidebarProfileControl(services: services, state: state)
        let active = shown[3].id
        now.append(("control", { _ = control.shown(workspace: active) }))
        old.append(("control", {
            _ = services.machines.workspace(id: active)
            _ = store.personal.workspace(session: session, key: active)?.browserProfileID
        }))
        return (now, old)
    }

    @Test(.timeLimit(.minutes(3)), arguments: [200, 2_000])
    func onePersonalChangeWakesOnlyItsOwnReaders(workspaces: Int) throws {
        let services = try Self.services(workspaces)
        let store = services.machines.local.store
        let state = WindowState(id: "w-choices", focusInput: services.focusInput)
        var revision: UInt64 = 1
        func apply(_ rows: [PersonalWorkspace], pins: [WorkspacePin] = []) {
            revision += 1
            store.applyPersonal(Self.personal(revision: revision, rows: rows, pins: pins))
        }
        func measure(_ name: String, _ change: () -> Void, undo: () -> Void) -> (now: Wakes, old: Wakes) {
            let (now, old) = Self.readers(services, state: state)
            let woke = Self.wakes(now, change)
            undo()
            let before = Self.wakes(old, change)
            undo()
            print("personal choices, \(workspaces) workspaces, \(name): woke theme \(woke.count("theme")), tab items \(woke.count("tab")), controls \(woke.count("control"))"
                + " (old reads: theme \(before.count("theme")), tab items \(before.count("tab")), controls \(before.count("control")))")
            return (woke, before)
        }
        let base = Self.rows(workspaces)

        // A notification's move to the top: the twentieth workspace first, every other row one index down.
        let reorder = measure("move to top", { apply(Self.rows(workspaces, order: { $0 == 20 ? 0 : $0 + 1 })) }, undo: { apply(base) })
        #expect(reorder.now.total == 0, "a reorder woke \(reorder.now.total) readers")
        #expect(reorder.old.count("tab") == Self.tabItems, "fixture: the old reads did not wake every tab item on a reorder")

        // A pin of one workspace to a room.
        let pin = [WorkspacePin(sessionID: Self.session, workspaceKey: WorkspaceKey(rawValue: Self.key(30)), profile: Self.room)]
        let pinned = measure("pin", { apply(base, pins: pin) }, undo: { apply(base) })
        #expect(pinned.now.total == 0, "a pin woke \(pinned.now.total) readers")

        // A group change of one workspace no reader shows.
        let grouped = measure("group change", {
            apply(Self.rows(workspaces) { if $0.workspaceKey.rawValue == Self.key(workspaces - 1) { $0.group = WorkspaceGroupID(rawValue: "g1") } })
        }, undo: { apply(base) })
        #expect(grouped.now.total == 0, "a group change of a hidden workspace woke \(grouped.now.total) readers")

        // One workspace's theme: the theme observation once, and that workspace's own tab item.
        let themed = measure("theme of one workspace", {
            apply(Self.rows(workspaces) { if $0.workspaceKey.rawValue == Self.key(5) { $0.theme = "Nord" } })
        }, undo: { apply(base) })
        #expect(themed.now.count("theme") == 1, "a theme change woke the theme observation \(themed.now.count("theme")) times")
        #expect(themed.now.count("tab") <= 1, "a theme change woke \(themed.now.count("tab")) tab items")
        #expect(themed.now.count("control") == 0)

        // One workspace's browser profile: its tab item only; the theme observation not at all.
        let profiled = measure("browser profile of one workspace", {
            apply(Self.rows(workspaces) { if $0.workspaceKey.rawValue == Self.key(3) { $0.browserProfileID = BrowserProfileKey(rawValue: "work") } })
        }, undo: { apply(base) })
        #expect(profiled.now.count("tab") == 1, "one workspace's browser profile woke \(profiled.now.count("tab")) tab items")
        #expect(profiled.now.count("control") == 1, "the control showing that workspace did not wake (\(profiled.now.count("control")))")
        #expect(profiled.now.count("theme") == 0)

        // A workspace made on the daemon: no reader of another workspace wakes.
        let entity = WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 900_001), key: WorkspaceKey(rawValue: "pk-new"), name: "new", screens: [])
        let (now, old) = Self.readers(services, state: state)
        let added = Self.wakes(now) {
            _ = store.apply(.workspaceAdded(WorkspaceDelta(workspace: entity.id, index: workspaces, entity: entity,
                                                          workspaceRevision: store.workspaceRevision + 1)))
        }
        try #require(store.workspaces.count == workspaces + 1, "fixture: the event added no workspace")
        let closedEntity = entity
        let oldAdded = Self.wakes(old) {
            _ = store.apply(.workspaceClosed(WorkspaceDelta(workspace: closedEntity.id, index: workspaces, entity: closedEntity,
                                                           workspaceRevision: store.workspaceRevision + 1)))
        }
        print("personal choices, \(workspaces) workspaces, workspace added: woke tab items \(added.count("tab")), controls \(added.count("control"))"
            + " (old reads, on its close: tab items \(oldAdded.count("tab")), controls \(oldAdded.count("control")))")
        #expect(added.count("tab") == 0, "a new workspace woke \(added.count("tab")) tab items")
        #expect(added.count("control") == 0, "a new workspace woke \(added.count("control")) profile controls")
    }

    /// A theme picked here stays shown until the daemon reports it, and a read never drops it: the drop happens where
    /// the theme is set and when a theme field changes, outside the strip items' tracked reads.
    @Test func aPendingThemeSettlesOutsideTrackedReads() throws {
        let services = try Self.services(20)
        let store = services.machines.local.store
        let themes = services.themes
        let id = store.workspaces[2].id
        themes.pending[.workspace(id)] = .some("Nord")
        #expect(themes.workspaceTheme(id) == "Nord")
        store.applyPersonal(Self.personal(revision: 2, rows: Self.rows(20) { if $0.workspaceKey.rawValue == id { $0.theme = "Nord" } }))
        #expect(themes.workspaceTheme(id) == "Nord")
        #expect(themes.pending[.workspace(id)] != nil, "a read dropped the pending theme")
        themes.settlePending()
        #expect(themes.pending[.workspace(id)] == nil, "the reported theme stayed pending")
        // Another client changes it later: the saved one shows.
        store.applyPersonal(Self.personal(revision: 3, rows: Self.rows(20) { if $0.workspaceKey.rawValue == id { $0.theme = "Dracula" } }))
        #expect(themes.workspaceTheme(id) == "Dracula")
    }
}
