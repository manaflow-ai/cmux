import AppKit
@testable import CmuxNextApp
@testable import CmuxNextControl
@testable import CmuxNextDaemon
import Foundation
import Testing

/// The control snapshot publisher's work per daemon change, with display frames the test runs itself (no display
/// link in a test process, no clock, no wait for time to pass):
/// - a daemon batch that changes nothing the topology shows (a busy terminal's activity, a status tick in another
///   workspace) moves the published sequence, so a CLI read waiting on its write barrier still wakes, but maps no
///   topology: each such batch rebuilt it (10 printing terminals in STRESS; perf-lead.md issue 5);
/// - a model change publishes on the next frame with one frame asked for: it waited for 100 ms after the last
///   publish (`modelChangeInterval`), asking for a frame on every display frame until then.
@MainActor @Suite(.serialized)
struct ControlSnapshotSequenceTests {
    @MainActor final class Executor: ControlActionExecutor {
        func performAction(_ request: ControlActionRequest) -> ControlActionOutcome { .ran }
    }

    /// Display frames the test runs: `fire()` runs the work asked for so far, as one frame.
    final class ManualFrames: ControlFrameSource, @unchecked Sendable { // touched on the main actor only
        nonisolated(unsafe) private var pending: [@MainActor @Sendable () -> Void] = [] // main actor only
        nonisolated(unsafe) private(set) var asked = 0 // main actor only
        func scheduleFrame(_ work: @escaping @MainActor @Sendable () -> Void) {
            asked += 1
            pending.append(work)
        }
        @MainActor func fire() {
            let due = pending
            pending = []
            due.forEach { $0() }
        }
        @MainActor var isEmpty: Bool { pending.isEmpty }
    }

    private struct Rig {
        let services: AppServices
        let router: ControlRouter
        let frames: ManualFrames
        let publisher: ControlSnapshotPublisher
        var store: DaemonStore { services.daemon.store }
    }

    /// One workspace with one tab, a started publisher on manual frames, its first publish done.
    private static func rig() async -> Rig {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let store = services.daemon.store
        _ = store.apply(.connected(DaemonIdentity(generation: "boot"), generationChanged: true))
        let pane = PaneSnapshot(id: PaneID(rawValue: 1), tabs: [TabSnapshot(surface: SurfaceID(rawValue: 1))])
        let screen = ScreenSnapshot(id: ScreenID(rawValue: 1), layout: .leaf(PaneID(rawValue: 1)), panes: [pane])
        store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: nil, name: "w1",
                                                                        screens: [screen])]))
        let router = ControlRouter(identity: ControlIdentity(version: "test", build: "1", bundleID: nil, tag: nil, processID: 0),
                                   executor: Executor(), configuration: .init(requestDeadline: .seconds(30)))
        let frames = ManualFrames()
        // A private center: the windows other suites open, key and close in this process post on the default one,
        // and each would publish (a topology build) inside a measured window (j912: 1 extra build in 541 s).
        let publisher = ControlSnapshotPublisher(router: router, services: services, frames: frames, notifications: NotificationCenter())
        publisher.start()
        let rig = Rig(services: services, router: router, frames: frames, publisher: publisher)
        await Self.settle(rig)
        return rig
    }

    /// Runs the main-actor work the change queued (observation hops) and the frames it asked for, until both are
    /// done: a bounded number of turns, never a wait for time.
    private static func settle(_ rig: Rig) async {
        for _ in 0..<50 {
            for _ in 0..<8 { await Task.yield() }
            if rig.frames.isEmpty { return }
            rig.frames.fire()
        }
    }

    @Test func aBatchThatChangesNoTopologyOnlyMovesTheSequence() async {
        let rig = await Self.rig()
        defer { rig.publisher.stop() }
        let builds = rig.publisher.builds
        let target = rig.store.appliedSequence + 7
        rig.store.advanceAppliedSequence(to: target)
        await Self.settle(rig)
        #expect(rig.router.snapshots.current.topology.daemonSequence == target, "a read waiting on the barrier would not wake")
        #expect(rig.publisher.builds == builds, "\(rig.publisher.builds - builds) topology builds for a batch that changed nothing it shows")
        #expect(rig.publisher.sequencePublishes > 0)
    }

    @Test func aModelChangePublishesOnTheNextFrame() async {
        let rig = await Self.rig()
        defer { rig.publisher.stop() }
        func title() -> String? { rig.router.snapshots.current.topology.workspaces.first?.panes.first?.tabs.first?.title }
        let asked = rig.frames.asked
        rig.store.apply(.titleChanged(surface: 1, title: "changed"))
        for _ in 0..<8 { await Task.yield() } // the observation hop that asks for the frame
        #expect(rig.frames.asked - asked == 1, "\(rig.frames.asked - asked) frames asked for one change (want 1)")
        rig.frames.fire() // the next display frame
        #expect(title() == "changed", "the change was not published on the next frame")
        for _ in 0..<8 { await Task.yield() }
        #expect(rig.frames.isEmpty, "the publisher asked for another frame after publishing (a re-arm)")
        #expect(rig.frames.asked - asked == 1)
    }

    @Test func aCachedWorkspacePaneReplacementIsVisibleToSystemIdentifyBeforeNextFrame() async throws {
        // test-category: guard why=cached workspace changes must mark snapshots stale and block sequence-only publishes over stale panes
        let rig = await Self.rig()
        defer { rig.publisher.stop() }
        let wsID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
        let wsRes = ResourceID(rawValue: "ws_d04df3826a9cc6b5cd1200157fd943bd")
        let oldPaneRes = ResourceID(rawValue: "pane_d233e51c4c9b300b147b76ee93de642e")
        let newPaneRes = ResourceID(rawValue: "pane_e8423cdb39f1aa1d044c09d2a98a9d34")
        var chatTab = TabSnapshot(
            surface: SurfaceID(rawValue: 10),
            tabResourceID: ResourceID(rawValue: "tab_chat1"),
            kind: .conversation,
            title: "Chat"
        )
        chatTab.conversation = ConversationTabRef(
            agentSession: AgentSessionRef(host: "local", session: "agent-restart", harness: "claude")
        )
        let oldPane = PaneSnapshot(id: PaneID(rawValue: 10), resourceID: oldPaneRes, tabs: [chatTab])
        let oldScreen = ScreenSnapshot(id: ScreenID(rawValue: 10), resourceID: ResourceID(rawValue: "screen_1"),
                                       layout: .leaf(PaneID(rawValue: 10)), panes: [oldPane])
        let oldWS = WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 10), key: WorkspaceKey(rawValue: wsID.uuidString.lowercased()),
                                      resourceID: wsRes, name: "Chat", screens: [oldScreen])
        rig.store.apply(snapshot: DaemonTree(workspaces: [oldWS]))
        await Self.settle(rig)
        // Run one more publish so `oldWS` is served from ControlWorkspaceInfoCache (not outer tracking).
        rig.publisher.publishNow()
        await Self.settle(rig)

        // Simulate daemon restart replacing `oldPaneRes` with `newPaneRes` in the same workspace,
        // followed immediately by advancing `appliedSequence`, WITHOUT firing the next display frame.
        let newPane = PaneSnapshot(id: PaneID(rawValue: 11), resourceID: newPaneRes, tabs: [chatTab])
        let newScreen = ScreenSnapshot(id: ScreenID(rawValue: 10), resourceID: ResourceID(rawValue: "screen_1"),
                                       layout: .leaf(PaneID(rawValue: 11)), panes: [newPane])
        let newWS = WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 10), key: WorkspaceKey(rawValue: wsID.uuidString.lowercased()),
                                      resourceID: wsRes, name: "Chat", screens: [newScreen])
        let target = rig.store.appliedSequence + 5
        rig.store.apply(snapshot: DaemonTree(workspaces: [newWS]))
        rig.store.advanceAppliedSequence(to: target)
        for _ in 0..<8 { await Task.yield() } // lets sequencesChanged() and stale hop run without firing display frames

        // Sequence-only publish must NOT have advanced daemonSequence over the stale oldPaneRes topology.
        let current = rig.router.snapshots.current
        if current.topology.daemonSequence >= target {
            let panes = current.topology.workspaces.flatMap(\.panes).map(\.id)
            #expect(panes.contains(newPaneRes.rawValue), "daemonSequence advanced to \(target) over stale panes \(panes)")
        }

        // system.identify must immediately see newPaneRes before any display frame fires.
        let reply = try await rig.router.handle(ControlRequest(
            method: "system.identify",
            params: ["caller": ["agent_session": "agent-restart"]]
        )).get()
        #expect(reply["caller"]?["pane"]?.stringValue == newPaneRes.rawValue, "expected live pane \(newPaneRes.rawValue), got \(reply)")

        // And an `after` read barrier for `target` must resolve immediately with the new pane.
        let synced = try await rig.router.handle(ControlRequest(
            method: "system.identify",
            params: ["caller": ["agent_session": "agent-restart"], "after": .number(Double(target))]
        )).get()
        #expect(synced["caller"]?["pane"]?.stringValue == newPaneRes.rawValue, "expected synced pane \(newPaneRes.rawValue), got \(synced)")
    }

    @Test func aCachedWorkspacePaneSplitIsVisibleToActionRunSyncBarrierBeforeNextFrame() async throws {
        // test-category: guard why=pane split in a cached workspace must be visible to action.run after-sync without waiting for a display frame
        let rig = await Self.rig()
        defer { rig.publisher.stop() }
        let fileOpen = ControlActionInfo(
            id: "file.open", title: "Open File", category: "file", categoryTitle: "File",
            cliName: "file open", symbol: "doc", keywords: [], shortcut: nil, shortcutConfig: nil,
            arguments: [ControlArgumentInfo(name: "path", title: "Path", kind: .string, isRequired: false)],
            targets: ["pane"], requiresMask: 0, requires: [], isBound: true, isDebugOnly: false, mainMenu: nil
        )
        rig.router.updateCatalog(ControlCatalog(actions: [fileOpen], contextMask: 0, aliases: [:],
                                                targetKinds: ["pane"], debugActionsAvailable: true))
        let wsID = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
        let wsRes = ResourceID(rawValue: "ws_22222222222222222222222222222222")
        let chatPaneRes = ResourceID(rawValue: "pane_e8423cdb39f1aa1d044c09d2a98a9d34")
        let splitPaneRes = ResourceID(rawValue: "pane_d233e51c4c9b300b147b76ee93de642e")
        let chatPane = PaneSnapshot(id: PaneID(rawValue: 20), resourceID: chatPaneRes,
                                    tabs: [TabSnapshot(surface: SurfaceID(rawValue: 20))])
        let screenBefore = ScreenSnapshot(id: ScreenID(rawValue: 20), resourceID: ResourceID(rawValue: "screen_20"),
                                          layout: .leaf(PaneID(rawValue: 20)), panes: [chatPane])
        let wsBefore = WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 20), key: WorkspaceKey(rawValue: wsID.uuidString.lowercased()),
                                         resourceID: wsRes, name: "Split", screens: [screenBefore])
        rig.store.apply(snapshot: DaemonTree(workspaces: [wsBefore]))
        await Self.settle(rig)
        // Second publish caches `wsBefore` in ControlWorkspaceInfoCache.
        rig.publisher.publishNow()
        await Self.settle(rig)

        // Daemon creates splitPaneRes and advances sequence; no display frame fires yet.
        let splitPane = PaneSnapshot(id: PaneID(rawValue: 21), resourceID: splitPaneRes,
                                     tabs: [TabSnapshot(surface: SurfaceID(rawValue: 21))])
        let screenAfter = ScreenSnapshot(id: ScreenID(rawValue: 20), resourceID: ResourceID(rawValue: "screen_20"),
                                         layout: .split(id: SplitID(rawValue: 1), resourceID: nil, direction: .right, ratio: 0.5,
                                                        a: .leaf(PaneID(rawValue: 20)), b: .leaf(PaneID(rawValue: 21))),
                                         panes: [chatPane, splitPane])
        let wsAfter = WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 20), key: WorkspaceKey(rawValue: wsID.uuidString.lowercased()),
                                        resourceID: wsRes, name: "Split", screens: [screenAfter])
        let target = rig.store.appliedSequence + 3
        rig.store.apply(snapshot: DaemonTree(workspaces: [wsAfter]))
        rig.store.advanceAppliedSequence(to: target)
        for _ in 0..<8 { await Task.yield() }

        let result = await rig.router.handle(ControlRequest(
            method: "action.run",
            params: [
                "action": "file.open",
                "target": .string("pane:" + splitPaneRes.rawValue),
                "args": ["path": "/tmp/index.html"],
                "after": .number(Double(target)),
            ]
        ))
        #expect((try? result.get()) != nil, "action.run targeting newly split pane failed with stale topology: \(result)")
    }
}
