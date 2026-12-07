import AppKit
@testable import CmuxNextApp
import CmuxNextBridge
import CmuxNextCompat
@testable import CmuxNextDaemon
import CmuxNextDesign
@testable import CmuxNextSidebar
import Foundation
import Testing

/// Sidebar rows are keyed: a row maps when the code that wrote a change names its workspace (`WorkspaceRowChanges`),
/// not because the row observed what its mapping read. A write with no keyed source leaves its row as it was in a
/// release build, so every source a row shows needs a writer that names it.
///
/// Each test here makes ONE write through the source's public write API, on the app's own mapping
/// (`SidebarBridge.sections` with `AppServices.sidebarPageFace` and `SidebarBridge.tabTitle`, as
/// `SidebarRowFanOutTests` does) through a feed that is keyed AND audited: its rows also observe their reads, and a
/// row an observation woke that no writer named and whose map changed is a miss. A test passes when
/// (a) the write mapped at most the rows of the workspaces it concerns (`row_maps`), and
/// (b) the feed counted no miss: the writer named the row.
/// It also requires that the write did change the row, or (b) would prove nothing.
///
/// `// DEPENDS:` names the publish site each test needs. Counts are of work; frames run by hand.
@MainActor @Suite(.serialized) struct SidebarRowKeyedSourcesTests {
    nonisolated static let count = 40
    static let host = "install:keyed-sources"
    static var keys: [String] { (0..<count).map { String(format: "ks%03d", $0) } }
    /// The workspace the writes concern.
    static let target = 7
    static var targetKey: String { keys[target] }
    static func terminal(_ index: Int) -> SurfaceID { SurfaceID(rawValue: UInt64(index + 1) * 100 + 1) }
    static func browser(_ index: Int) -> SurfaceID { SurfaceID(rawValue: UInt64(index + 1) * 100 + 2) }
    static func chat(_ index: Int) -> SurfaceID { SurfaceID(rawValue: UInt64(index + 1) * 100 + 3) }
    static func session(_ index: Int) -> String { "keyed-sources-s\(index)" }

    /// How one workspace differs from the fixture's plain one (a terminal and a browser tab in one pane).
    struct Shape {
        /// The terminal's title, and the page's ("<title> page").
        var title: String?
        var cwd: String?
        /// More terminals.
        var extra = 0
        var markedUnread = false
        /// An unread notification on the terminal.
        var notification: UInt64?
        /// A third tab: an agent chat of the workspace's own session.
        var chat = false
        /// The browser tab in a second pane.
        var split = false
    }

    static func workspace(_ index: Int, _ shape: Shape = Shape()) -> WorkspaceSnapshot {
        let key = keys[index], base = UInt64(index + 1) * 100
        var shell = TabSnapshot(surface: terminal(index), kind: .pty, cwd: shape.cwd ?? "/tmp/\(key)")
        if let title = shape.title { shell.title = title }
        if let id = shape.notification { shell.notification = TabNotification(notification: NotificationID(rawValue: id), unread: true) }
        var page = TabSnapshot(surface: browser(index), kind: .browser, cwd: nil)
        page.url = "https://example.com/\(key)"
        page.title = shape.title.map { "\($0) page" } ?? "Page \(key)"
        var tabs = [shell]
        if !shape.split { tabs.append(page) }
        if shape.chat {
            var talk = TabSnapshot(surface: chat(index), kind: .conversation, cwd: "/tmp/\(key)")
            talk.title = "chat \(key)"
            talk.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: host, session: session(index), harness: "claude"))
            tabs.append(talk)
        }
        for e in 0..<shape.extra { tabs.append(TabSnapshot(surface: SurfaceID(rawValue: base + 10 + UInt64(e)), kind: .pty, cwd: "/tmp/\(key)")) }
        var panes = [PaneSnapshot(id: PaneID(rawValue: base), tabs: tabs)]
        var layout = LayoutNode.leaf(panes[0].id)
        if shape.split {
            panes.append(PaneSnapshot(id: PaneID(rawValue: base + 50), tabs: [page]))
            layout = LayoutNode.split(id: nil, resourceID: nil, direction: .right, ratio: 0.5, a: .leaf(panes[0].id), b: .leaf(panes[1].id))
        }
        let screen = ScreenSnapshot(id: ScreenID(rawValue: base), layout: layout, panes: panes)
        var snapshot = WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(index + 1)), key: WorkspaceKey(rawValue: key), name: key, screens: [screen])
        snapshot.markedUnread = shape.markedUnread
        return snapshot
    }

    /// The home session's tree: every workspace plain, except the ones `shapes` names.
    static func tree(_ shapes: [Int: Shape] = [:]) -> DaemonTree {
        var tree = DaemonTree(registryID: "s-local", workspaces: keys.indices.map { workspace($0, shapes[$0] ?? Shape()) })
        tree.personal = PersonalState(groups: [], workspaces: keys.enumerated().map { index, key in
            PersonalWorkspace(sessionID: "s-local", workspaceKey: WorkspaceKey(rawValue: key), index: index, group: nil)
        })
        return tree
    }

    /// One window's rows over `count` workspaces through a keyed, audited row feed whose frames run only in `frame()`.
    @MainActor final class Fixture {
        /// What the feed told since the last `cost`: the misses, and the rows it sent as patches.
        final class Heard {
            var misses: [SidebarWorkspaceID: Int] = [:]
            var changed: Set<SidebarWorkspaceID> = []
        }

        struct Cost: CustomStringConvertible {
            var invalidated: Int, mapped: Int
            var misses: [SidebarWorkspaceID: Int]
            var changed: Set<SidebarWorkspaceID>
            var description: String {
                "invalidated=\(invalidated) mapped=\(mapped) changed=\(changed.map(\.rawValue).sorted()) misses=\(misses.keys.map(\.rawValue).sorted())"
            }
        }

        let services: AppServices
        let state: WindowState
        let feed: SidebarRowFeed
        final class Frames { var work: [@MainActor @Sendable () -> Void] = [] }
        let frames = Frames()
        let heard = Heard()
        /// The window's own tab selection and focus, which each row's mapping reads; it reports where the app's stores do.
        let selection: TabSelectionMemory
        let base: [Int: Shape]
        private(set) var listed = 0
        /// The app's one set of row changes (`AppServices.rowChanges`): every store under test reports to it, its
        /// resolvers are the app's own (`AppServices.wireRowKeys`), and the feed hears it.
        var rowChanges: WorkspaceRowChanges { services.rowChanges }
        var store: DaemonStore { services.machines.local.store }

        /// `base`: the workspaces that are not plain from the start.
        init(base: [Int: Shape] = [:]) throws {
            _ = NSApplication.shared
            self.base = base
            for (index, shape) in base where shape.chat {
                AgentTurnStateStore.shared.mirroredHosts.insert(SidebarRowKeyedSourcesTests.host)
                AgentTurnStateStore.shared.sessionEnded(SidebarRowKeyedSourcesTests.session(index))
                AgentTurnStateStore.shared.apply(session: SidebarRowKeyedSourcesTests.session(index), state: nil, lastMessage: "hello \(index)",
                                                 muted: false, title: "chat \(index)", detail: nil, recordsTimeline: false)
            }
            // The composition root hands its one instance to every store, the ones made before the app too.
            services = AppServices(environment: AppEnvironment.current([:]))
            selection = TabSelectionMemory(rows: services.rowChanges)
            let store = services.machines.local.store
            let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(#"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1"}"#.utf8))
            store.noteHandshake(identity)
            store.connectionState = .connected(identity)
            store.apply(snapshot: SidebarRowKeyedSourcesTests.tree(base))
            let record = try JSONDecoder().decode(WindowRecord.self, from: Data(#"{"id":"keyed-sources","workspace_key":"keyed-sources-home"}"#.utf8))
            state = WindowState(record: record)
            services.windows.registry.provisional[state.id] = SidebarRowKeyedSourcesTests.keys
            feed = SidebarRowFeed(schedule: { [frames] work in frames.work.append(work) })
            feed.onChange = { [heard] rows in heard.changed.formUnion(rows.map(\.id)) }
            feed.hears(services.rowChanges, audits: true, onMiss: { [heard] id in heard.misses[id, default: 0] += 1 })
            settle()
        }

        /// The structural pass, as the window's sidebar runs it.
        func pass() {
            feed.beginPass(inputs: 0)
            let sections = SidebarBridge.sections(services.machines, doc: services.sidebarDoc, members: SidebarRowKeyedSourcesTests.keys,
                                                  profile: state.profileID, selection: self.selection, pageFace: services.sidebarPageFace,
                                                  tabTitle: SidebarBridge.tabTitle(services), rows: feed.rowSource)
            listed = feed.fill(sections).flatMap(\.workspaces).count
        }

        /// One display frame: the row feed's flush maps its dirty rows again.
        func frame() {
            let work = frames.work
            frames.work.removeAll()
            work.forEach { $0() }
        }

        /// A pass and a frame: what a setup write changed is mapped, and not counted.
        func settle() {
            pass()
            frame()
            frame() // the audit counts a miss one frame after the map that showed it: not in the next `cost`
        }

        /// What `body`, the pass and the ONE frame after it cost: rows invalidated and mapped, the misses, the rows sent.
        func cost(_ body: () -> Void) -> Cost {
            (heard.misses, heard.changed) = ([:], [])
            _ = SidebarPerfCounters.report(reset: true)
            body()
            pass()
            frame()
            let report = SidebarPerfCounters.report(reset: true)
            frame() // the audit counts a miss one frame after the map that showed it
            return Cost(invalidated: report["row_invalidations"] ?? 0, mapped: report["row_maps"] ?? 0, misses: heard.misses, changed: heard.changed)
        }

        /// The write of `what` concerned `rows` (workspace keys): it mapped no more rows than those, no row was a miss,
        /// and (`changes`) those rows did change.
        func expectNamed(_ cost: Cost, _ what: String, rows: [String] = [SidebarRowKeyedSourcesTests.targetKey], changes: Bool = true,
                         sourceLocation: SourceLocation = #_sourceLocation) {
            let ids = Set(rows.map { SidebarWorkspaceID($0) }), all = SidebarRowKeyedSourcesTests.count
            print("SIDEBAR-KEYED-SOURCES \(what): \(cost)")
            #expect(cost.mapped <= rows.count, "\(what) mapped \(cost.mapped) of \(all) rows for \(rows.count) workspaces", sourceLocation: sourceLocation)
            #expect(cost.misses.isEmpty, "\(what) has no keyed source: no writer named \(cost.misses.keys.map(\.rawValue).sorted())", sourceLocation: sourceLocation)
            if changes {
                #expect(ids.isSubset(of: cost.changed),
                        "fixture: \(what) did not change the rows of \(rows) (changed: \(cost.changed.map(\.rawValue).sorted())), so no miss proves nothing",
                        sourceLocation: sourceLocation)
            }
        }

        /// Workspace `index`'s record and its tabs in pane order.
        func workspace(_ index: Int) throws -> (model: WorkspaceModel, tabs: [TabModel]) {
            let model = try #require(store.workspace(id: SidebarRowKeyedSourcesTests.keys[index]))
            return (model, model.screens.flatMap(\.panes).flatMap(\.tabs))
        }

        func tearDown() {
            feed.reset()
            rowChanges.remove(feed)
            for (index, shape) in base where shape.chat {
                AgentTurnStateStore.shared.sessionEnded(SidebarRowKeyedSourcesTests.session(index))
                AgentTurnStateStore.shared.mirroredHosts.remove(SidebarRowKeyedSourcesTests.host)
            }
        }
    }

    // MARK: The daemon's records

    // DEPENDS: the daemon records' `rowChanged()` on a written field, published once per apply (`RowChangeBatch`,
    // `DaemonStore.apply(snapshot:)`).
    @Test(arguments: ["title", "cwd", "tab"]) func aSnapshotThatChangesOneWorkspaceNamesItsRow(change: String) throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        #expect(fixture.listed == Self.count, "the fixture lists every workspace")
        let shape: Shape = switch change {
        case "title": Shape(title: "vim notes.md")
        case "cwd": Shape(cwd: "/tmp/\(Self.targetKey)/src")
        default: Shape(extra: 1)
        }
        let changed = fixture.cost { fixture.store.apply(snapshot: Self.tree([Self.target: shape])) }
        fixture.expectNamed(changed, "a snapshot that changes one workspace's \(change)")
        // The same snapshot again writes nothing: no row is named, mapped or missed.
        let same = fixture.cost { fixture.store.apply(snapshot: Self.tree([Self.target: shape])) }
        fixture.expectNamed(same, "the same snapshot again", rows: [], changes: false)
        let back = fixture.cost { fixture.store.apply(snapshot: Self.tree()) }
        fixture.expectNamed(back, "a snapshot that takes one workspace's \(change) back")
    }

    // DEPENDS: `TabModel.titleText` / its title fields' `rowChanged()` under the event apply's `RowChangeBatch`
    // (`DaemonStore.apply(_:)`).
    @Test func aTitleChangedEventNamesItsWorkspacesRow() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        let surface = Self.terminal(Self.target)
        let titled = fixture.cost {
            _ = fixture.store.apply(LargeSessionWindowFixture.titleChanged(surface, raw: "vim notes.md", text: "vim notes.md", activity: nil))
        }
        fixture.expectNamed(titled, "a title-changed event for one surface")
        let again = fixture.cost {
            _ = fixture.store.apply(LargeSessionWindowFixture.titleChanged(surface, raw: "vim notes.md", text: "vim notes.md", activity: nil))
        }
        fixture.expectNamed(again, "the same title again", rows: [], changes: false)
    }

    // DEPENDS: `TabModel.agent`'s `rowChanged()` (`TabModel.setAgent`) under the event apply's `RowChangeBatch`.
    @Test func anAgentStatusChangeNamesItsWorkspacesRow() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        let surface = Self.terminal(Self.target)
        let working = fixture.cost {
            _ = fixture.store.apply(.agentChanged(AgentStatus(surface: surface, state: .working, source: "hook", agent: "claude", updatedAtMs: 1000)))
        }
        fixture.expectNamed(working, "an agent that starts working in one tab")
        let blocked = fixture.cost {
            _ = fixture.store.apply(.agentChanged(AgentStatus(surface: surface, state: .blocked, source: "hook", agent: "claude", updatedAtMs: 2000)))
        }
        fixture.expectNamed(blocked, "an agent that waits on the person in one tab")
    }

    // DEPENDS: `WorkspaceModel.markedUnread`'s `rowChanged()`, and the unread count's (a tab's notification) through
    // the tab's parents, under the snapshot apply's `RowChangeBatch`.
    @Test func aWorkspaceMarkedUnreadNamesItsRow() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        let marked = fixture.cost { fixture.store.apply(snapshot: Self.tree([Self.target: Shape(markedUnread: true)])) }
        fixture.expectNamed(marked, "a workspace marked unread")
        let read = fixture.cost { fixture.store.apply(snapshot: Self.tree()) }
        fixture.expectNamed(read, "a workspace's unread mark cleared")
        let notified = fixture.cost { fixture.store.apply(snapshot: Self.tree([Self.target: Shape(notification: 41)])) }
        fixture.expectNamed(notified, "an unread notification on one tab")
        let seen = fixture.cost { fixture.store.apply(snapshot: Self.tree()) }
        fixture.expectNamed(seen, "one tab's notification read")
    }

    // MARK: This client's seen state

    // DEPENDS: `SidebarStatusSeenStore.markSeen(_:workspaceID:)` naming `workspaceID` when its revision moves
    // (through `StatusMapping.shared.markSeen(tabs:status:workspaceID:)`, the public write).
    @Test func aStatusSeenMarkNamesItsWorkspacesRow() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        // An agent waits on the person in the workspace: its row shows that until the person enters the workspace.
        // The report's time makes it one the process-wide seen store has not seen.
        let at = UInt64.random(in: 1...UInt64(UInt32.max))
        _ = fixture.store.apply(.agentChanged(AgentStatus(surface: Self.terminal(Self.target), state: .blocked, source: "hook", agent: "claude", updatedAtMs: at)))
        fixture.settle()
        let workspace = try fixture.workspace(Self.target)
        var marked = false
        let seen = fixture.cost {
            marked = StatusMapping.shared.markSeen(tabs: workspace.tabs, status: workspace.model.status, workspaceID: workspace.model.id)
        }
        #expect(marked, "fixture: the workspace had no status to see")
        fixture.expectNamed(seen, "a look at one workspace's status (SidebarStatusSeenStore)")
        // A second look sees nothing new: no row is named or mapped.
        let again = fixture.cost {
            marked = StatusMapping.shared.markSeen(tabs: workspace.tabs, status: workspace.model.status, workspaceID: workspace.model.id)
        }
        #expect(!marked)
        fixture.expectNamed(again, "a second look at the same status", rows: [], changes: false)
    }

    // DEPENDS: `ProgramStatusSeenStore.markSeen(_:)` naming the looked-at tab (`WorkspaceRowChanges.changed(tab:)`),
    // and the app's resolver of a tab's workspaces (`AppServices.wireRowKeys`).
    @Test func aProgramStatusSeenMarkNamesItsTerminalsRow() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        let tab = try #require(try fixture.workspace(Self.target).tabs.first)
        // A program in the terminal finished (OSC 7501 `done`): the row shows it until the person looks at the tab.
        // The record's sequence makes it one the process-wide seen store has not seen.
        tab.programStatus = [ProgramStatusRecord(state: .done, app: "cargo", title: "build", updatedSeq: UInt64.random(in: 1...UInt64(UInt32.max)))]
        fixture.settle()
        let seen = fixture.cost { ProgramStatusSeenStore.shared.markSeen(tab) }
        fixture.expectNamed(seen, "a look at one terminal's program status (ProgramStatusSeenStore)")
        let again = fixture.cost { ProgramStatusSeenStore.shared.markSeen(tab) }
        fixture.expectNamed(again, "a second look at the same terminal", rows: [], changes: false)
    }

    // MARK: Agent chats

    // DEPENDS: `AgentTurnStateStore.rowChanged(_:)` at its state and fact writes (`WorkspaceRowChanges.changed(session:)`),
    // and the app's resolver of a session's workspaces (`AppServices.wireRowKeys`).
    @Test func anAgentTurnStateChangeNamesItsChatsRow() throws {
        let fixture = try Fixture(base: [Self.target: Shape(chat: true)])
        defer { fixture.tearDown() }
        #expect(fixture.listed == Self.count, "the fixture lists every workspace")
        let turns = AgentTurnStateStore.shared, session = Self.session(Self.target)
        let working = fixture.cost {
            turns.apply(session: session, state: .working, lastMessage: "hello \(Self.target)", muted: false, title: "chat \(Self.target)",
                        detail: nil, recordsTimeline: false)
        }
        fixture.expectNamed(working, "a chat's turn that starts (AgentTurnStateStore state)")
        let message = fixture.cost {
            turns.apply(session: session, state: .working, lastMessage: "streaming text", muted: false, title: "chat \(Self.target)",
                        detail: nil, recordsTimeline: false)
        }
        fixture.expectNamed(message, "a chat's last message (AgentTurnStateStore facts)")
        let asks = fixture.cost {
            turns.apply(session: session, state: .needsInput, lastMessage: "streaming text", muted: false, title: "chat \(Self.target)",
                        detail: nil, recordsTimeline: false)
        }
        fixture.expectNamed(asks, "a chat's turn that waits on the person")
        // A session no tab shows: nothing to name, no row mapped.
        let other = fixture.cost {
            turns.apply(session: "keyed-sources-none-\(UUID().uuidString)", state: .working, lastMessage: nil, muted: false, title: nil,
                        detail: nil, recordsTimeline: false)
        }
        print("SIDEBAR-KEYED-SOURCES a turn of a session no tab shows: \(other)")
        // The audit's observation may wake the one chat row (it maps equal); no row changes and none is a miss.
        #expect(other.mapped <= 1 && other.changed.isEmpty && other.misses.isEmpty, "a turn of a session no tab shows: \(other)")
    }

    // MARK: The window's own focus

    // DEPENDS: `TabSelectionMemory.focus(_:in:)` naming `workspace` when the focused pane changes.
    @Test func aFocusChangeInOneWorkspaceNamesItsRow() throws {
        let fixture = try Fixture(base: [Self.target: Shape(split: true)])
        defer { fixture.tearDown() }
        let workspace = try fixture.workspace(Self.target).model
        let panes = workspace.screens.flatMap(\.panes).map(\.id)
        try #require(panes.count == 2, "fixture: the workspace has \(panes.count) panes, not two")
        // The window had no focus in the workspace (the row showed the daemon's): the first focus may be on the pane
        // the row shows already; the second moves it to the other pane, so one of the two changes the row for sure.
        let first = fixture.cost { fixture.selection.focus(panes[1], in: workspace.id) }
        fixture.expectNamed(first, "the window's first focus in one workspace (TabSelectionMemory)", changes: false)
        let second = fixture.cost { fixture.selection.focus(panes[0], in: workspace.id) }
        fixture.expectNamed(second, "a focus that moves to another pane of one workspace (TabSelectionMemory)", changes: false)
        #expect(first.changed.union(second.changed) == [SidebarWorkspaceID(Self.targetKey)],
                "fixture: two focus moves changed the rows of \(first.changed.union(second.changed).map(\.rawValue).sorted())")
        // A focus that stays on the pane (every key typed into it) writes nothing.
        let same = fixture.cost { fixture.selection.focus(panes[0], in: workspace.id) }
        fixture.expectNamed(same, "a focus that stays on its pane", rows: [], changes: false)
    }

    // MARK: A value every row reads

    /// `DesignSettings.shared.statusBehavior` is read by every row with a terminal (`StatusMapping.command`: whether a
    /// long shell command shows busy) and has no keyed source BY DESIGN: a setting names no workspace. In the app one
    /// shared observer hears such a write and says `changedAll`; that observer is started by the app, not by
    /// `AppServices` alone, so it does not run here. This pins what the audit then says, which is what a release build
    /// without that observer would get wrong:
    /// - every row the write changed is a miss (three terminals have run a command for long, so `inferCommandBusy`
    ///   turns their rows busy; their output changes),
    /// - no row whose output did not change is one (the other 37 woke, mapped equal and are not counted),
    /// - and the audit's own observations map each row once at most.
    /// When the shared observer is made to run under this fixture (started with `AppServices`), the misses become
    /// none and this test changes to: every row maps once, `alls` counts the cause, no miss.
    // DEPENDS: nothing on the source side; it fails (misses empty) only once a `changedAll` for this setting reaches
    // the fixture, and then it is to be rewritten as above.
    @Test func aSettingEveryRowReadsIsAMissOnlyForTheRowsItChanges() throws {
        let before = DesignSettings.shared.statusBehavior
        defer { DesignSettings.shared.statusBehavior = before }
        var off = before
        off.inferCommandBusy = false
        DesignSettings.shared.statusBehavior = off
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        let busy = [3, 11, 29]
        for index in busy {
            let shell = try #require(try fixture.workspace(index).tabs.first)
            shell.commandSinceMs = 1 // since 1970: long past `inferCommandBusyAfter`
        }
        fixture.settle()
        let alls = fixture.rowChanges.alls
        let shown = fixture.cost { DesignSettings.shared.statusBehavior.inferCommandBusy = true }
        print("SIDEBAR-KEYED-SOURCES a setting every row reads: \(shown)")
        let rows = Set(busy.map { SidebarWorkspaceID(Self.keys[$0]) })
        #expect(shown.changed == rows, "the setting changed the rows of \(shown.changed.map(\.rawValue).sorted()), not of the three busy terminals")
        #expect(Set(shown.misses.keys) == rows && shown.misses.values.allSatisfy { $0 == 1 },
                "misses: \(shown.misses.map { "\($0.key.rawValue)=\($0.value)" }.sorted()); expected one for each row the setting changed")
        #expect(shown.mapped <= Self.count, "one setting write mapped \(shown.mapped) rows of \(Self.count): a row mapped twice")
        #expect(fixture.rowChanges.alls == alls, "a changedAll reached this fixture: rewrite this test as its comment says")
        // The same value again changes no row (its rows may wake and map equal: that is no miss).
        let same = fixture.cost { DesignSettings.shared.statusBehavior.inferCommandBusy = true }
        #expect(same.misses.isEmpty && same.changed.isEmpty, "the same setting value again: \(same)")
    }
}
