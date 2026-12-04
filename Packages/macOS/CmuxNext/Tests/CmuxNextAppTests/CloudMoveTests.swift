import AppKit
import CmuxNextActions
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextBridge
import CmuxNextCloud
import CmuxNextCloudUI
import CmuxNextControl
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextLayout
@testable import CmuxNextSettings
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import CmuxNextWakeups
import Foundation
import Testing

/// Move to Cloud (cmuxterm-hq#1874 slice 3) at the app boundary: `cmux cloud move` on a live
/// chat tab, sent as the CLI sends it (`action.run`, `cli: true`, origin `cli`, a `tab:` target)
/// to the app's real action registry. This Mac is a real cmux-tui daemon; the Cloud machine is a
/// second real daemon reached the way the app reaches a machine's link socket
/// (`DaemonService.start(remote:)` on a ``CloudMachineSession``). `cmux link seed push` and
/// `cmux link agent move` are a stand-in `cmux` that records its arguments and answers their
/// JSON lines as the case asks; the Rust suites cover those CLIs against daemons (link_sync.rs,
/// link_agent_move.rs, cloud_move_journey.rs).
@MainActor @Suite(.serialized, .timeLimit(.minutes(2)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct CloudMoveTests {
    /// The live chat moves: its folder is synced under the machine's work root, the chat is moved
    /// from this Mac's tab to that folder, and the machine shows it in a Cloud workspace whose
    /// only tab is the chat: no terminal is made beside it. The chat's tab there is bound to the moved session
    /// through the machine's store (so it attaches through that machine and carries its badge),
    /// and this Mac's tab, whose chat closed, is gone.
    @Test func aCLIMoveOfALiveChatEndsWithTheTabAttachedToTheMachineChat() async throws {
        try await Self.withMove("moves") { move in
            if let error = await move.run() { Issue.record("cmux cloud move: \(error.code) \(error.message)") }
            let moved = try await move.read()

            let synced = move.workRoot.appendingPathComponent(moved.folderName).path
            // The machine's preflight before the sync (7684f275); no folder walk (2ee104ae dropped it: nobody read its answer).
            #expect(move.calls(preflight: true).first == ["link", "agent", "preflight", "--from-socket", moved.macSocket, "--surface",
                                                          String(moved.surface), "--to-socket", move.vmSocket, "--vm-kind", "none"],
                    "no preflight before the sync")
            #expect(!move.calls(preflight: true).contains { $0.prefix(3) == ["link", "start-chat", "preflight"] })
            #expect(moved.calls.first == ["link", "seed", "push", "--socket", move.vmSocket, move.project.path, synced])
            #expect(moved.calls.dropFirst().first == ["link", "agent", "move", "--from-socket", moved.macSocket, "--surface", String(moved.surface),
                                                     "--to-socket", move.vmSocket, "--cwd", synced, "--interrupt",
                                                     "--sync", "seed", "--sync-socket", move.vmSocket, "--sync-local", move.project.path,
                                                     "--sync-remote", synced, "--vm-kind", "none"],
                    "no link said this caller owns the machine: the pump says so, and the machine refuses")
            #expect(moved.calls.count == 2)
            // The machine shows the chat: bound to the moved session through that machine's store.
            let tab = try #require(moved.machineTab, "no chat tab on the machine")
            #expect(tab.agentSession?.session == "chat-on-vm")
            #expect(tab.agentSession?.host == "registry:" + moved.machineStore)
            #expect(tab.agentSession?.harness == "claude")
            #expect(moved.attachesThroughMachine, "the moved chat does not attach through the machine")
            #expect(moved.badge == "Move VM", "the moved chat's tab carries no Cloud badge")
            #expect(moved.terminalFolders.isEmpty, "the machine workspace has a terminal beside the chat: \(moved.terminalFolders)")
            // This Mac's tab is gone (its chat closed with the move), with nothing left to retry.
            #expect(!moved.macStillHasTab)
            #expect(move.services.cloud.moveRetries[move.key] == nil)
        }
    }

    /// Move to Cloud's new Cloud workspace is placed like every new workspace of its machine (`workspaces.newPlacement`, here After
    /// Current), not at the slot the machine's daemon gives it (Leo 2026-11-06: "there should just be one behavior"; #37328 F1).
    /// The sidebar has one section per machine and the selected workspace is this Mac's, so After Current is the top of the
    /// machine's section (`NewWorkspaceDefaultSlot`): above its earlier workspace, not at its end; this Mac's rows keep their order.
    @Test func theMovedChatsCloudWorkspaceGoesAtTheTopOfItsMachinesSection() async throws {
        try await Self.withMove("moves") { move in
            let services = move.services
            let url = move.project.deletingLastPathComponent().appendingPathComponent("cmux.json")
            try Data(#"{"workspaces":{"newPlacement":"afterCurrent"}}"#.utf8).write(to: url)
            let settings = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []), design: DesignSettings(), fileURL: url,
                                              managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
            await settings.reload()
            services.settings = settings
            try #require(services.settings?.snapshot.newWorkspacePlacement == .afterCurrent)
            let controller = try #require(services.windows.active)
            @MainActor func rows() -> [String] { controller.sidebar.container.sidebarView.list.displayed.rows.compactMap { if case let .workspace(id) = $0.key { id.rawValue } else { nil } } }
            // A second workspace here, so a row placed at the end differs from one right below the selected one.
            let connection = try #require(services.daemon.connection)
            try await connection.createWorkspace(name: "Second", key: WorkspaceKey.generate())
            @MainActor func locals() -> [String] { services.daemon.store.workspaces.filter { $0.kind != SidebarMapping.homeKind }.map(\.id) }
            try await Self.waitUntil { locals().count >= 2 && locals().allSatisfy(rows().contains) }
            let selected = try #require(locals().first { rows().last != $0 }, "rows: \(rows())")
            // An earlier workspace on the machine, so the top of its section differs from its end.
            try await Self.waitUntil { move.machine.daemon.connection != nil }
            try await #require(move.machine.daemon.connection).createWorkspace(name: "Earlier", key: WorkspaceKey.generate())
            @MainActor func onMachine() -> [String] { rows().filter(Set(move.machine.daemon.store.workspaces.filter { $0.kind != SidebarMapping.homeKind }.map(\.id)).contains) }
            try await Self.waitUntil { !onMachine().isEmpty }
            let mac = rows().filter(locals().contains)
            _ = services.windows.reveal(workspaceID: selected)
            try await Self.waitUntil { controller.state.workspaceID == selected && controller.state.page == nil }

            if let error = await move.run() { Issue.record("cmux cloud move: \(error.code) \(error.message)") }
            let moved = try await move.read()
            let tab = try #require(moved.machineTab, "no chat tab on the machine")
            let cloud = try #require(move.machine.daemon.store.workspaces.first { $0.screens.flatMap(\.panes).contains { $0.tabs.contains { $0.id == tab.id } } }).id
            // Placed once its pending placement resolved (it may wait for the selected row: `anchorWaitLimit`), not when its row first lists.
            try await Self.waitUntil { rows().contains(cloud) && PendingWorkspaceRows.shared.rows(in: controller.state.id).isEmpty && services.windows.pendingPlacements[cloud] == nil }
            #expect(onMachine().first == cloud && onMachine().count >= 2, "not at the top of its machine's section: \(rows()), cloud \(cloud)")
            #expect(rows().filter(mac.contains) == mac, "this Mac's rows moved: \(rows())")
        }
    }

    /// A CLI move with no `--focus` of the chat a window shows keeps it on screen (the cloud-ergo-handoff capture at
    /// fde02dbe1ae0: the window fell back to Home, the chat sat in a machine workspace called "Home", and an untargeted
    /// `cmux cloud bring-back` found only the Chief): the window shows the chat's Cloud workspace with the chat selected
    /// and focused, the workspace is never called Home, and Bring Back Local with no target acts on the moved chat.
    @Test func aCLIMoveOfTheChatAWindowShowsKeepsItOnScreenForBringBack() async throws {
        try await Self.withMove("moves") { move in
            let services = move.services
            let (controller, _, _, local) = try await Self.putOnScreen(move.tabID, machine: services.machines.local, services: services)

            if let error = await move.run() { Issue.record("cmux cloud move: \(error.code) \(error.message)") }
            let moved = try await move.read()
            let tab = try #require(moved.machineTab, "no chat tab on the machine")
            let store = move.machine.daemon.store
            let cloud = try #require(store.workspaces.first { $0.screens.flatMap(\.panes).contains { $0.tabs.contains { $0.id == tab.id } } })
            let machinePane = try #require(cloud.screens.flatMap(\.panes).first { $0.tabs.contains { $0.id == tab.id } })
            try await Self.waitUntil { controller.state.workspaceID == cloud.id && controller.focusedPane?.stripModel.selectedID?.rawValue == tab.id }
            #expect(controller.state.workspaceID == cloud.id, "the window no longer shows the moved chat: \(controller.state.workspaceID ?? "nil")")
            #expect(controller.state.selection.selection(in: machinePane.id) == tab.id, "the moved chat is not the selected tab")
            #expect(controller.focusedPane?.stripModel.selectedID?.rawValue == tab.id, "the focused tab is not the moved chat")
            #expect(cloud.name == CloudMove.movedName(local, folder: move.project.path))
            #expect(cloud.name != "Home" || local.kind != SidebarMapping.homeKind, "the moved chat's workspace took Home's name")

            // `cmux cloud bring-back` with no target, as the capture ran it: it acts on the moved chat (its pull runs).
            let back = await move.cli("cloud bring-back", targeted: false)
            #expect(back?.message.contains(CloudBringBackStrings.notFromMove) != true, "bring back found no moved chat: \(back?.message ?? "")")
            try await Self.waitUntil { move.calls().contains { $0.prefix(3) == ["link", "seed", "pull"] } }
            #expect(move.calls().contains { $0.prefix(3) == ["link", "seed", "pull"] }, "bring back did not act on the moved chat: \(move.calls())")
        }
    }

    /// Ways the window remembers the chat as its pane's selected tab while it draws something else. A CLI move with no
    /// `--focus` then changes nothing on screen: the window keeps its workspace, its screen and its top page (the review of
    /// #39834: History dismissed, then an inactive screen replaced).
    enum Hidden: String, CaseIterable, Sendable { case topPage, inactiveScreen, otherWorkspace }

    @Test(arguments: Hidden.allCases)
    func aCLIMoveOfAChatTheWindowRemembersButHidesChangesNothingOnScreen(_ hidden: Hidden) async throws {
        try await Self.withMove("moves") { move in
            let services = move.services
            let (controller, chat, pane, local) = try await Self.putOnScreen(move.tabID, machine: services.machines.local, services: services)
            let screen = try await Self.hide(chat, in: pane, of: local, hidden, controller: controller, daemon: services.daemon)
            #expect(controller.state.selection.selection(in: pane.id) == chat.id, "the window no longer remembers the chat")
            let (workspace, page) = (controller.state.workspaceID, controller.state.page)

            if let error = await move.run() { Issue.record("cmux cloud move: \(error.code) \(error.message)") }
            let moved = try await move.read()
            #expect(moved.machineTab != nil, "no chat tab on the machine")
            #expect(controller.state.workspaceID == workspace, "the move changed the window's workspace")
            #expect(controller.state.page == page, "the move changed the window's top page")
            if let screen { #expect(controller.content?.layoutModel.activeScreenID == screen, "the move changed the window's screen") }
        }
    }

    /// Shows `tabID` (a chat tab of `machine`) in the active window: its workspace, the tab selected, the pane laid out on
    /// screen (``WindowController/showsOnScreen(_:in:)``).
    static func putOnScreen(_ tabID: String, machine daemon: DaemonService, services: AppServices) async throws
        -> (WindowController, TabModel, PaneModel, WorkspaceModel) {
        let controller = try #require(services.windows.active)
        let (chat, pane) = try #require(services.locateTab(tabID, onMachine: daemon.machineID))
        let workspace = try #require(daemon.store.workspace(containing: pane.handle))
        _ = services.windows.reveal(workspaceID: workspace.id)
        // The person's pick of the tab in its strip (a remembered selection alone leaves the strip on the tab it shows).
        try await waitUntil {
            if let strip = services.paneController(for: pane), strip.stripModel.selectedID?.rawValue != chat.id { strip.select(StripTabID(chat.id)) }
            controller.content?.contentView.layoutSubtreeIfNeeded()
            return controller.showsOnScreen(chat.id, in: pane)
        }
        try #require(controller.showsOnScreen(chat.id, in: pane), "the window does not draw the chat")
        return (controller, chat, pane, workspace)
    }

    /// Hides `chat` from `controller` as `hidden` says, leaving it remembered as its pane's selection; the screen the
    /// window shows after it (inactiveScreen), else nil.
    static func hide(_ chat: TabModel, in pane: PaneModel, of workspace: WorkspaceModel, _ hidden: Hidden, controller: WindowController,
                     daemon: DaemonService) async throws -> LayoutScreenID? {
        let services = controller.services
        switch hidden {
        case .topPage:
            try #require(TopPages.show(.page(.history), services: services, in: controller.state) != nil, "History did not open as a top page")
        case .inactiveScreen:
            let content = try #require(controller.content)
            _ = try await #require(daemon.connection).newScreen(in: workspace.handle)
            try await waitUntil { content.layoutModel.screens.count >= 2 }
            let other = try #require(content.layoutModel.screens.first { !$0.layout.contains(LayoutPaneID(pane.id)) }, "no second screen")
            ScreenCommands.select(other.id, in: content)
            try await waitUntil {
                content.contentView.layoutSubtreeIfNeeded()
                return !content.layoutModel.visiblePanes.contains(LayoutPaneID(pane.id))
            }
            #expect(!controller.showsOnScreen(chat.id, in: pane), "a chat on an inactive screen counts as drawn")
            return other.id
        case .otherWorkspace:
            let key = WorkspaceKey.generate()
            try await #require(daemon.connection).createWorkspace(name: "Elsewhere", key: key)
            try await waitUntil { daemon.store.workspaces.contains { $0.key == key } }
            _ = services.windows.reveal(workspaceID: try #require(daemon.store.workspaces.first { $0.key == key }).id)
        }
        try await waitUntil { !controller.showsOnScreen(chat.id, in: pane) }
        #expect(!controller.showsOnScreen(chat.id, in: pane), "a hidden chat (\(hidden)) counts as drawn")
        return nil
    }

    /// Waits up to 30 seconds for `condition`.
    static func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
    }

    /// A CLI run whose daemon command reports an event sequence (here a rename of the chat tab) answers once a
    /// snapshot shows that sequence, never at its deadline. A move whose window-record save (a focus move) joined
    /// its run waited out the whole minute on aws-m4pro-8, where that save opened inside the run.
    @Test func aCLIRunThatSendsADaemonCommandAnswersOnceTheSnapshotShowsIt() async throws {
        try await Self.withMove("moves") { move in
            let started = ContinuousClock.now
            let error = await move.cli("tab rename", args: ["name": .string("Renamed Chat")])
            let took = ContinuousClock.now - started
            #expect(error == nil, "cmux tab rename: \(error.map { "\($0.code) \($0.message)" } ?? "")")
            #expect(took < .seconds(10), "the run answered after \(took), not once its rename showed")
        }
    }

    /// How a move stops: the stand-in `cmux link agent move` answer (or the machine tab's failure).
    enum Stop: String, CaseIterable, Sendable {
        case unresolved, inProgress, badAnswer, timeout, tabFailed, teamMachine, unavailable
    }

    /// A move that stops keeps this Mac's tab and leaves the right Retry: one that may not have
    /// moved the chat runs the move again on the same machine; one whose chat moved but whose
    /// machine tab didn't open only opens that tab, without syncing or moving again; a team
    /// machine offers none.
    @Test(arguments: Stop.allCases)
    func aMoveThatStopsKeepsTheTabAndRetriesOnlyWhatIsLeft(_ stop: Stop) async throws {
        try await Self.withMove(stop.rawValue) { move in
            let error = await move.run()
            #expect(error != nil, "the move did not report that it stopped")
            #expect(move.services.locateTab(move.tabID, onMachine: move.services.machines.local.machineID) != nil, "this Mac's tab closed though its chat is not on the machine")
            let calls = move.calls()
            #expect(calls.count == 2, "\(calls)")
            let retry = move.services.cloud.moveRetries[move.key]
            switch stop {
            case .teamMachine:
                #expect(retry == nil, "a team machine is offered Retry")
            // `unavailable`: the machine had no acpmux up to take the chat (cmux#31198); it comes
            // back here, so the same move can run again.
            case .unresolved, .inProgress, .badAnswer, .timeout, .unavailable:
                #expect(retry == .move(machineID: "vm-move"), "Retry does not finish the move on its machine: \(String(describing: retry))")
            case .tabFailed:
                guard case .show(let shown) = retry else {
                    Issue.record("Retry does not only open the moved chat's tab: \(String(describing: retry))")
                    return
                }
                let synced = try #require(calls.first?.last)
                #expect(shown.session == "chat-on-vm" && shown.machineID == "vm-move" && shown.folder == synced && shown.key == "tr-1")
                // Retry, once the machine's daemon knows the chat landed: only the tab opens.
                try await move.land()
                if let again = await move.run() { Issue.record("Retry failed: \(again.code) \(again.message)") }
                let moved = try await move.read()
                #expect(moved.calls.count == 2, "Retry synced or moved the chat again: \(moved.calls)")
                #expect(moved.machineTab?.agentSession?.session == "chat-on-vm", "Retry did not open the moved chat's tab")
                #expect(moved.terminalFolders.isEmpty, "the reopened chat's workspace has a terminal beside it: \(moved.terminalFolders)")
                #expect(!moved.macStillHasTab)
                #expect(move.services.cloud.moveRetries[move.key] == nil)
            }
        }
    }

    /// The transfer refuses after the ordinary control deadline. The waiter needs that
    /// refusal even though its source chat stays in this Mac's workspace.
    @Test func waitedMoveReturnsTheLateTransferRefusal() async throws {
        try await Self.withMove("lateRefusal") { move in
            let error = await CloudCLIActionRun(services: move.services, deadline: .seconds(2))([
                "action": "cloud move", "cli": true, "origin": "cli", "wait": true,
                "target": .string("tab:" + move.tabID), "args": ["path": .string(move.project.path), "machine": .string(Move.machineID)],
            ])
            let refusal = try #require(error)
            #expect(refusal.message.contains("transfer refused by test destination"), "\(refusal)")
            #expect(move.services.locateTab(move.tabID, onMachine: move.services.machines.local.machineID) != nil)
        }
    }

    /// A sync that throws instead of answering (the CLI timed out, or didn't launch) keeps this
    /// Mac's tab and the move retryable on the same machine; it never clears that Retry (cx-rppd.8).
    @Test func aSyncThatThrowsKeepsTheMoveRetryableOnItsMachine() async throws {
        try await Self.withMove("syncTimeout") { move in
            // The sync is the move's first CLI run and never answers: a short deadline ends it sooner.
            move.services.cloud.move.timeout = .seconds(1)
            let error = await move.run()
            #expect(error != nil, "the move did not report that it stopped")
            #expect(move.services.locateTab(move.tabID, onMachine: move.services.machines.local.machineID) != nil, "this Mac's tab closed though nothing moved")
            #expect(move.calls().count == 1, "the chat moved after a failed sync: \(move.calls())")
            let retry = move.services.cloud.moveRetries[move.key]
            #expect(retry == .move(machineID: "vm-move"), "Retry does not run the move again on its machine: \(String(describing: retry))")
        }
    }

    /// A moved chat stays where the move put it across a quit and relaunch: the relaunched app shows
    /// its tab on the machine, still bound to the moved session through the machine's store (so it
    /// attaches through that machine), offers Bring Back Local for it, and has no Retry left.
    @Test func aMovedChatStaysAttachedToTheMachineChatAfterARelaunch() async throws {
        try await Self.withMove("moves") { move in
            if let error = await move.run() { Issue.record("cmux cloud move: \(error.code) \(error.message)") }
            _ = try await move.read()
            try await move.relaunch(tabClosed: true)
            let moved = try await move.read()
            let tab = try #require(moved.machineTab, "the relaunched app shows no chat tab on the machine")
            #expect(tab.agentSession?.session == "chat-on-vm")
            #expect(tab.agentSession?.host == "registry:" + moved.machineStore)
            #expect(moved.attachesThroughMachine, "after the relaunch the moved chat does not attach through the machine")
            let record = try #require(tab.agentSession)
            #expect(!CloudBringBack.hiddenMenuItems(record, movedChats: move.services.cloud.movedChats).contains(CloudBringBack.action),
                    "after the relaunch the machine tab has no Bring Back Local row")
            #expect(move.services.cloud.moveRetries[move.key] == nil)
        }
    }

    /// A quit or an update relaunch after a move committed but its machine tab didn't open keeps
    /// the move's Retry: the relaunched app (same daemons, same defaults) only opens the moved
    /// chat's tab on its machine, without syncing or moving the chat again.
    @Test func aCommittedMoveWhoseTabFailedStillOpensItAfterARelaunch() async throws {
        try await Self.withMove("tabFailed") { move in
            #expect(await move.run() != nil, "the move did not report that it stopped")
            let synced = try #require(move.calls().first?.last)
            try await move.relaunch()
            guard case .show(let shown)? = move.services.cloud.moveRetries[move.key] else {
                Issue.record("the relaunched app lost the move's Retry: \(String(describing: move.services.cloud.moveRetries[move.key]))")
                return
            }
            #expect(shown.session == "chat-on-vm" && shown.machineID == "vm-move" && shown.folder == synced)
            try await move.land()
            if let again = await move.run() { Issue.record("Retry after the relaunch failed: \(again.code) \(again.message)") }
            let moved = try await move.read()
            #expect(moved.calls.count == 2, "Retry after the relaunch synced or moved the chat again: \(moved.calls)")
            #expect(moved.machineTab?.agentSession?.session == "chat-on-vm", "Retry after the relaunch did not open the moved chat's tab")
            #expect(!moved.macStillHasTab)
            #expect(move.services.cloud.moveRetries[move.key] == nil)
        }
    }

    /// A move the app quits in the middle of (here, while its folder syncs) is pinned to its
    /// machine for the relaunched app: running it again finishes it there, never on another one.
    @Test func aMoveInterruptedByAQuitFinishesOnItsMachineAfterTheRelaunch() async throws {
        try await Self.withMove("syncTimeout") { move in
            move.services.cloud.move.timeout = .seconds(60)
            move.start()
            let deadline = ContinuousClock.now + .seconds(20)
            while move.calls().isEmpty, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
            #expect(move.calls().count == 1, "the move never started its sync: \(move.calls())")
            try await move.relaunch()
            let retry = move.services.cloud.moveRetries[move.key]
            #expect(retry == .move(machineID: "vm-move"), "the relaunched app does not finish the move on its machine: \(String(describing: retry))")
        }
    }

    /// A move a quit interrupted is never left half-done without a word: the relaunched app shows
    /// a card in the chat (the move didn't finish, Retry or dismiss), and its Retry runs the move
    /// again on the machine it was pinned to (cx-rppd.16).
    @Test func aMoveInterruptedByAQuitOffersRetryInItsChatAfterTheRelaunch() async throws {
        try await Self.withMove("syncTimeout") { move in
            try await Self.interruptByQuit(move)
            let card = try #require(await move.toolCards()?.first, "the relaunched app says nothing about the unfinished move")
            #expect(Self.text(card, "text") == CloudMoveStrings.unfinishedMove)
            #expect(Self.actionIDs(card) == ["retry", "dismiss"], "\(Self.actionIDs(card))")

            // The chat's folder, as this Mac's acpmux reports it for the chat's session (a person's
            // Retry names no path; the CLI run before the quit did).
            move.services.agentTabs.localSessionHost = SessionFolderHost(folder: move.project.path)
            _ = await move.answer(try #require(Self.text(card, "id")), "retry", gesture: true)
            let deadline = ContinuousClock.now + .seconds(20)
            while move.calls().count < 2, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
            let after = await move.toolCards(waiting: false)?.first.flatMap { Self.text($0, "text") }
            let again = try #require(move.calls().dropFirst().first, "Retry did not run the move again: \(move.calls()); card: \(after ?? "none")")
            #expect(Array(again.prefix(5)) == ["link", "seed", "push", "--socket", move.vmSocket], "Retry ran somewhere else: \(again)")
        }
    }

    /// A person who dismissed that card is not asked again at the next launch for the same move.
    @Test func aDismissedUnfinishedMoveStaysQuietAfterTheNextRelaunch() async throws {
        try await Self.withMove("syncTimeout") { move in
            try await Self.interruptByQuit(move)
            let card = try #require(await move.toolCards()?.first, "the relaunched app says nothing about the unfinished move")
            _ = await move.answer(try #require(Self.text(card, "id")), "dismiss", gesture: true)
            try await move.relaunch()
            // The relaunched app's offer runs once this Mac's tree is loaded (relaunch waited for the tab).
            await move.services.cloud.moveAsks.unfinishedOffer?.value
            #expect(move.services.cloud.toolCards.cards(tab: move.key).isEmpty, "the dismissed move asks again")
            #expect(move.services.cloud.moveRetries[move.key] == .move(machineID: "vm-move"), "dismissing dropped the move's machine pin")
        }
    }

    /// Starts the move, lets its folder sync begin, then quits and relaunches the app.
    private static func interruptByQuit(_ move: Move) async throws {
        move.services.cloud.move.timeout = .seconds(60)
        move.start()
        let deadline = ContinuousClock.now + .seconds(20)
        while move.calls().isEmpty, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        try #require(move.calls().count == 1, "the move never started its sync: \(move.calls())")
        try await move.relaunch()
    }

    /// A machine whose cmux-tui is too old for the move (cx-rppd.13) is named as one in plain words,
    /// whether the folder copy or the chat move found it, and nothing moves: this Mac's tab stays and
    /// the toast offers "Update Machine" on that machine.
    @Test(arguments: ["syncOutdated", "outdated"])
    func anOutdatedMachineIsNamedAndTheChatStaysHere(_ mode: String) async throws {
        try await Self.withMove(mode) { move in
            let error = try #require(await move.run(), "the move did not report the older machine")
            #expect(error.message == CloudMoveStrings.outdatedMachine("Move VM"), "\(error.message)")
            #expect(move.calls().count == (mode == "syncOutdated" ? 1 : 2), "\(move.calls())")
            #expect(move.services.locateTab(move.tabID, onMachine: move.services.machines.local.machineID) != nil, "this Mac's tab closed though its chat did not move")
            #expect(move.services.cloud.moveRetries[move.key] == .update(machineID: "vm-move"))
        }
    }

    /// "Update Machine" (cx-rppd.13): after a move stopped on a machine whose cmux-tui is too old,
    /// only the person's button (an invocation from this app's own UI) updates the machine, through
    /// `cmux link machine update` with nothing but the machine's socket, then moves the chat there.
    /// The same argument from the CLI, MCP, a script or another client updates nothing.
    @Test func updateMachineUpdatesAnOutdatedMachineThenMovesTheChat() async throws {
        try await Self.withMove("updates") { move in
            #expect(await move.run() != nil, "the move did not report the older machine")
            #expect(move.services.cloud.moveRetries[move.key] == .update(machineID: "vm-move"))

            // The argument from anywhere but this app's own UI: never an update, only the move again.
            var performed: [ActionOrigin] = []
            for origin in [ActionOrigin.cli, .mcp, .script, .remote] {
                let before = move.calls().count
                let invocation = ActionInvocation(target: ActionTargetRef(kind: .tab, id: move.key),
                                                  arguments: [CloudMachineUpdate.argument: .bool(true), "path": .string(move.project.path),
                                                              "machine": .string("vm-move")],
                                                  origin: origin)
                // An origin the registry refuses outright updates nothing either.
                var accepted = false
                let work = move.services.registry.capturingWork {
                    accepted = move.services.registry.perform(CloudMove.action, invocation: invocation)
                }
                guard accepted else { continue }
                performed.append(origin)
                // Whatever the run started has ended, its stop's bookkeeping included: an origin the
                // action holds reports no work; the CLI's ran the move.
                for task in work { _ = await task.value }
                let ran = move.calls().dropFirst(before).map { Array($0.prefix(3)) }
                if origin == .cli { #expect(ran == [["link", "seed", "push"], ["link", "agent", "move"]], "\(ran)") }
            }
            #expect(performed.contains(.cli), "the CLI's invocation never ran: \(performed)")
            #expect(!move.calls().contains { $0.prefix(3) == ["link", "machine", "update"] }, "an update ran: \(move.calls())")
            #expect(move.services.locateTab(move.tabID, onMachine: move.services.machines.local.machineID) != nil)

            // The toast's "Update Machine".
            let before = move.calls().count
            let update = ActionInvocation(target: ActionTargetRef(kind: .tab, id: move.key),
                                          arguments: [CloudMachineUpdate.argument: .bool(true), "path": .string(move.project.path), "machine": .string("vm-move")],
                                          origin: .user)
            #expect(move.services.registry.perform(CloudMove.action, invocation: update))
            let moved = try await move.read()
            let calls = Array(moved.calls.dropFirst(before))
            #expect(calls.first == ["link", "machine", "update", "--socket", move.vmSocket], "\(calls)")
            #expect(calls.dropFirst().map { Array($0.prefix(3)) } == [["link", "seed", "push"], ["link", "agent", "move"]], "\(calls)")
            #expect(moved.machineTab?.agentSession?.session == "chat-on-vm", "the chat did not move after the update")
            #expect(!moved.macStillHasTab)
        }
    }

    /// The person's own Move to Cloud on a machine too old for it updates the machine, then moves the
    /// chat, with no stop asking them to press "Update Machine" (lens review of the UI ceremony audit,
    /// 2026-11-05: the app does the step it would ask for).
    @Test func thePersonsMoveUpdatesAnOutdatedMachineFirstThenMoves() async throws {
        try await Self.withMove("updates") { move in
            let invocation = ActionInvocation(target: ActionTargetRef(kind: .tab, id: move.key),
                                              arguments: ["path": .string(move.project.path), "machine": .string("vm-move")], origin: .user)
            #expect(move.services.registry.perform(CloudMove.action, invocation: invocation))
            let moved = try await move.read()
            let calls = moved.calls.map { Array($0.prefix(3)) }
            #expect(calls == [["link", "seed", "push"], ["link", "agent", "move"], ["link", "machine", "update"], ["link", "seed", "push"], ["link", "agent", "move"]],
                    "\(moved.calls)")
            #expect(moved.machineTab?.agentSession?.session == "chat-on-vm", "the chat did not move after the update")
            #expect(!moved.macStillHasTab)
            #expect(move.services.cloud.moveRetries[move.key] == nil)
        }
    }

    /// A machine too old to update in place says so and offers no button: retrying can't help.
    @Test func aMachineTooOldToUpdateSaysSoAndKeepsTheChat() async throws {
        try await Self.withMove("updateUnsupported") { move in
            #expect(await move.run() != nil)
            let update = ActionInvocation(target: ActionTargetRef(kind: .tab, id: move.key),
                                          arguments: [CloudMachineUpdate.argument: .bool(true), "path": .string(move.project.path), "machine": .string("vm-move")],
                                          origin: .user)
            #expect(move.services.registry.perform(CloudMove.action, invocation: update))
            let deadline = ContinuousClock.now + .seconds(30)
            while move.services.cloud.moveRetries[move.key] != nil, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
            #expect(move.services.cloud.moveRetries[move.key] == nil, "a machine too old to update offers a retry")
            let calls = move.calls()
            #expect(calls.last == ["link", "machine", "update", "--socket", move.vmSocket], "the move ran after a refused update: \(calls)")
            #expect(move.services.locateTab(move.tabID, onMachine: move.services.machines.local.machineID) != nil, "this Mac's tab closed though its chat did not move")
        }
    }

    /// When this Mac's own daemon is the one too old for the move, the machine is not blamed: the
    /// move fails with the CLI's own words and no machine update is suggested.
    @Test func anOutdatedDaemonOnThisMacIsNotBlamedOnTheMachine() async throws {
        try await Self.withMove("macOutdated") { move in
            let error = try #require(await move.run(), "the move did not stop")
            #expect(error.message != CloudMoveStrings.outdatedMachine("Move VM"), "\(error.message)")
            #expect(error.message.hasPrefix(CloudMoveStrings.moveFailed("")), "\(error.message)")
            #expect(!error.message.contains("update the machine"), "\(error.message)")
            #expect(move.services.locateTab(move.tabID, onMachine: move.services.machines.local.machineID) != nil)
        }
    }

    /// By default an agent's Move to Cloud moves its chat at once, with no card asking first (Leo, 2026-11-04:
    /// "just auto/bypass permissions by default"): the person lets agents use Cloud without asking
    /// (`cloud.agentsStartWithoutAsking`, on unless they turn it off).
    @Test func anAgentsMoveMovesItsChatWithNoCardByDefault() async throws {
        try await Self.withMove("moves") { move in
            #expect(CloudAgentStartSetting().delegated(in: move.services.settings?.snapshot.root ?? .object([:])))
            if let error = await move.runAsAgent() { Issue.record("the agent's move was refused: \(error.code) \(error.message)") }
            let moved = try await move.read()
            #expect(moved.calls.count == 2, "\(moved.calls)")
            #expect(moved.machineTab?.agentSession?.session == "chat-on-vm", "the agent's move did not move the chat")
            #expect(!moved.macStillHasTab)
            let cards = await move.toolCards(waiting: false) ?? []
            #expect(!cards.contains { Self.text($0, "state") == "ask" }, "the agent's move asked first: \(cards)")
        }
    }

    /// With asking turned on, an agent's Move to Cloud (cmuxterm-hq#1874 slice 5): `cmux cloud move` from the chat's own
    /// agent moves nothing. It shows a card in that chat (Move, Not now, Always); a click that is no
    /// real gesture in the pane moves nothing either, and the person's Move runs the move above.
    @Test func anAgentsMoveAsksInItsChatAndOnlyThePersonsMoveMovesIt() async throws {
        try await Self.withMove("moves") { move in
            try await CloudStartSessionTests.askingFirst(move.services)
            if let error = await move.runAsAgent() { Issue.record("the agent's ask was refused: \(error.code) \(error.message)") }
            let cards = try #require(await move.toolCards(), "the chat has no page")
            let card = try #require(cards.first, "no card in the chat")
            #expect(move.calls().isEmpty, "the agent's run moved the chat: \(move.calls())")
            #expect(Self.text(card, "state") == "ask")
            // A signed-out chat can approve one move, but has no Cloud identity for an "Always" grant.
            let canRemember = move.services.cloud.auth.isSignedIn && move.services.cloud.auth.user != nil && move.services.cloud.auth.teamID != nil
            #expect(Self.actionIDs(card) == (canRemember ? ["move", "notNow", "always"] : ["move", "notNow"]))
            let id = try #require(Self.text(card, "id"))

            // Page script can't answer for the person.
            #expect(await move.answer(id, "move", gesture: false)["ok"] as? Bool != true)
            #expect(move.calls().isEmpty, "a click without a gesture moved the chat")

            #expect(await move.answer(id, "move", gesture: true)["ok"] as? Bool == true)
            let moved = try await move.read()
            #expect(moved.calls.count == 2, "\(moved.calls)")
            #expect(moved.machineTab?.agentSession?.session == "chat-on-vm", "the person's Move did not move the chat")
            #expect(!moved.macStillHasTab)
        }
    }

    /// Not now leaves the chat on this Mac and takes the card away; an agent never brings a chat back.
    @Test func notNowKeepsTheChatAndAnAgentCantBringOneBack() async throws {
        try await Self.withMove("moves") { move in
            let refused = await move.runAsAgent("cloud bring-back")
            #expect(refused?.message.contains(CloudMoveAskStrings.bringBackIsPersons) == true, "an agent's Bring Back Local was not refused as one: \(String(describing: refused?.message))")
            try await CloudStartSessionTests.askingFirst(move.services)
            if let error = await move.runAsAgent() { Issue.record("the agent's ask was refused: \(error.code) \(error.message)") }
            let card = try #require(await move.toolCards()?.first, "no card in the chat")
            let id = try #require(Self.text(card, "id"))
            #expect(await move.answer(id, "notNow", gesture: true)["ok"] as? Bool == true)
            #expect(await move.toolCards(waiting: false)?.isEmpty == true, "the card stayed after Not now")
            #expect(move.calls().isEmpty, "Not now moved the chat: \(move.calls())")
            #expect(move.services.locateTab(move.tabID, onMachine: move.services.machines.local.machineID) != nil)
        }
    }

    /// A card's text field.
    static func text(_ card: [String: CmuxNextSettings.JSONValue], _ key: String) -> String? {
        guard case .string(let value)? = card[key] else { return nil }
        return value
    }

    /// A card's buttons, by id.
    static func actionIDs(_ card: [String: CmuxNextSettings.JSONValue]) -> [String] {
        guard case .array(let list)? = card["actions"] else { return [] }
        return list.compactMap { value -> String? in
            guard case .object(let action) = value, case .string(let id)? = action["id"] else { return nil }
            return id
        }
    }

    // MARK: The harness

    /// One move's world: this Mac's daemon with a live chat tab, a Cloud machine on a second daemon, and the stand-in CLI.
    @MainActor
    final class Move {
        nonisolated static let machineID = "vm-move"  // Every move names it: one naming none makes a new machine (0f6b52ae).
        private(set) var services: AppServices
        private(set) var machine: CloudMachineSession
        /// Builds the relaunched app: a second app on the same daemons and defaults.
        var relaunched: (@MainActor () async throws -> (AppServices, CloudMachineSession))?
        let project: URL
        let workRoot: URL
        let log: URL
        let vmSocket: String
        var tabID = ""

        /// The machine's daemon, which ``land()`` restarts.
        var machineLauncher: DaemonLauncher?

        /// Leaves the landed chat's record a `tabFailed` move left out (``standInCLI(in:log:mode:vmState:)``), then
        /// restarts the machine's daemon, which reads its landed chats once, and relaunches the app on it: the
        /// machine's daemon then takes a `registry:` tab naming the chat.
        func land() async throws {
            let state = log.deletingLastPathComponent().appendingPathComponent("vm-state")
            let files = FileManager.default.enumerator(at: state, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
            let registry = try #require(files.first { $0.lastPathComponent == "workspace-registry.sqlite3" }, "the machine's daemon has no registry")
            let landed: [[String: Any]] = [["session": "chat-on-vm", "landed_at_ms": Int(Date().timeIntervalSince1970 * 1000)]]
            try JSONSerialization.data(withJSONObject: landed).write(to: registry.deletingLastPathComponent().appendingPathComponent("agent-transfer-landed.json"))
            let launcher = try #require(machineLauncher)
            await CloudMoveTests.end(machine.daemon)
            let gone = ContinuousClock.now + .seconds(5)
            while FileManager.default.fileExists(atPath: vmSocket), ContinuousClock.now < gone { try? await Task.sleep(for: .milliseconds(100)) }
            _ = try await launcher.endpointProvider()
            try await relaunch()
        }
        /// The chat tab's id on this Mac, as the app keys it.
        var key = ""
        /// The chat tab's surface on this Mac.
        var surface: UInt64 = 0

        init(services: AppServices, machine: CloudMachineSession, project: URL, workRoot: URL, log: URL, vmSocket: String) {
            self.services = services
            self.machine = machine
            self.project = project
            self.workRoot = workRoot
            self.log = log
            self.vmSocket = vmSocket
        }

        /// Quits this app as a quit keeping sessions does (its daemons and their chats keep
        /// running) and opens the relaunched app, which shows this Mac's tab again unless a move
        /// closed it (`tabClosed`). The quit app's work still running reaches no defaults, as a
        /// process that ended.
        func relaunch(tabClosed: Bool = false) async throws {
            let build = try #require(relaunched)
            services.cloud.move.ledger = nil
            services.daemon.shutdownConnection()
            machine.daemon.shutdownConnection()
            for controller in services.windows.controllers { controller.window?.close() }
            (services, machine) = try await build()
            let deadline = ContinuousClock.now + .seconds(60)
            func ready() -> Bool {
                machine.daemon.connection != nil && AgentTabStore.registryHost(of: machine.daemon) != nil
                    && (tabClosed || services.locateTab(tabID, onMachine: services.machines.local.machineID) != nil)
            }
            while !ready(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
            try #require(ready(), "the relaunched app did not reconnect, or does not show this Mac's chat tab")
            if !tabClosed { #expect(services.locateTab(tabID, onMachine: services.machines.local.machineID)?.0.id == key, "the relaunched app keys this Mac's chat tab differently") }
        }

        /// `cmux cloud move` on the chat tab, without waiting for it.
        func start() {
            let services = services, tabID = tabID, path = project.path
            Task { @MainActor in
                _ = await Self.send(services, ["action": .string("cloud move"), "cli": .bool(true), "origin": .string("cli"), "wait": .bool(true),
                                               "target": .string("tab:" + tabID), "args": .object(["path": .string(path), "machine": .string(Self.machineID)])])
            }
        }

        /// `cmux cloud move` on the chat tab; its error when it stopped.
        func run() async -> ControlError? {
            await send(["action": .string("cloud move"), "cli": .bool(true), "origin": .string("cli"), "wait": .bool(true),
                        "target": .string("tab:" + tabID), "args": .object(["path": .string(project.path), "machine": .string(Self.machineID)])])
        }

        /// `cmux <action>` on the chat tab, as the CLI sends it; its error when it stopped.
        /// With `targeted` false it names no target, as `cmux cloud bring-back` run bare does: it acts on the focused tab.
        func cli(_ action: String, args: [String: CmuxNextSettings.JSONValue] = [:], targeted: Bool = true) async -> ControlError? {
            var params: [String: CmuxNextSettings.JSONValue] = ["action": .string(action), "cli": .bool(true), "origin": .string("cli"),
                                                                 "wait": .bool(true), "args": .object(args)]
            if targeted { params["target"] = .string("tab:" + tabID) }
            return await send(params)
        }

        /// `action` as the chat's own agent runs it from its shell: the CLI names the agent's session
        /// as the caller (`CMUX_AGENT_SESSION`) and no target. Its error when it was refused.
        func runAsAgent(_ action: String = "cloud move") async -> ControlError? {
            // The chat's folder, as this Mac's acpmux reports it for the chat's session. Only `cloud move` takes a machine.
            services.agentTabs.localSessionHost = SessionFolderHost(folder: project.path)
            return await send(["action": .string(action), "cli": .bool(true), "origin": .string("cli"), "wait": .bool(true),
                        "caller": .object(["agent_session": .string("chat-live")]), "args": .object(action == "cloud move" ? ["machine": .string(Self.machineID)] : [:])])
        }

        /// The chat's page's tool cards as the page gets them (its `toolCards` event), once there are
        /// some (or ten seconds passed); nil when the chat has no page.
        func toolCards(waiting: Bool = true) async -> [[String: CmuxNextSettings.JSONValue]]? {
            let deadline = ContinuousClock.now + .seconds(10)
            func cards() -> [[String: CmuxNextSettings.JSONValue]]? {
                guard let view = services.agentTabs.existingView(key) else { return nil }
                guard let event = AgentPanePageHost.currentEvents(view).first(where: { $0.kind == "toolCards" }), case .array(let list) = event.value else { return [] }
                return list.compactMap { value -> [String: CmuxNextSettings.JSONValue]? in
                    guard case .object(let card) = value else { return nil }
                    return card
                }
            }
            while waiting, cards()?.isEmpty != false, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
            return cards()
        }

        /// A click on `action` of card `card` in the chat's page, after a real click in the pane when `gesture`.
        func answer(_ card: String, _ action: String, gesture: Bool) async -> [String: Any] {
            guard let model = services.agentTabs.existingView(key)?.model else { return ["ok": false] }
            if gesture { model.transport.gestures.record() }
            return await model.respond(to: AgentPaneRequest(body: ["method": "chat.toolCard.respond", "params": ["id": card, "action": action]]))
        }

        private func send(_ params: [String: CmuxNextSettings.JSONValue]) async -> ControlError? {
            await Self.send(services, params)
        }

        private static func send(_ services: AppServices, _ params: [String: CmuxNextSettings.JSONValue]) async -> ControlError? {
            await CloudCLIActionRun(services: services)(params)
        }

        /// The stand-in CLI's calls so far, each as its arguments; not `link access` (a moved chat's
        /// file requests, polled on their own: ``CloudBringBackTests``), nor unless asked the folder's preflight (cmux#45324).
        func calls(preflight: Bool = false) -> [[String]] {
            let lines = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            return lines.split(separator: "\n").map { $0.split(separator: "\u{1f}").map(String.init) }
                // The machine's preflight (`link agent preflight`, 7684f275: asked before any update, copy or freeze) is a
                // preflight too, as the folder's is.
                .filter {
                    $0.prefix(2) != ["link", "access"]
                        && (preflight || ($0.prefix(3) != ["link", "start-chat", "preflight"] && $0.prefix(3) != ["link", "agent", "preflight"]))
                }
        }

        /// Both trees once the machine shows a chat and this Mac's tab is gone (or a minute passed).
        func read() async throws -> Moved {
            let deadline = ContinuousClock.now + .seconds(60)
            var moved = Moved()
            moved.surface = surface
            moved.macSocket = await services.daemon.connection?.endpoint?.socketPath ?? ""
            moved.machineStore = (AgentTabStore.registryHost(of: machine.daemon) ?? "").replacingOccurrences(of: "registry:", with: "")
            func machineChat() -> (TabModel, PaneModel)? {
                for workspace in machine.daemon.store.workspaces {
                    for pane in workspace.screens.flatMap(\.panes) {
                        if let tab = pane.tabs.first(where: { $0.agentSession != nil }) { return (tab, pane) }
                    }
                }
                return nil
            }
            while machineChat() == nil || services.locateTab(tabID, onMachine: services.machines.local.machineID) != nil, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(50))
            }
            if let (tab, pane) = machineChat() {
                moved.machineTab = tab
                let daemon = services.machines.daemon(forTab: tab)
                moved.attachesThroughMachine = (try? services.machines.agentDaemon(forTab: tab)) === machine.daemon
                moved.badge = services.machines.machineBadge(daemon.machineID)
                if let key = machine.daemon.store.workspace(containing: pane.handle)?.key,
                   let listed = try await machine.daemon.connection?.listWorkspaces().workspaces.first(where: { $0.key == key }) {
                    moved.terminalFolders = listed.screens.flatMap(\.panes).flatMap(\.tabs).filter { $0.kind == .pty }.map { $0.cwd ?? "" }
                }
            }
            moved.macStillHasTab = services.locateTab(tabID, onMachine: services.machines.local.machineID) != nil
            moved.calls = calls()
            moved.folderName = moved.calls.first?.last.map { URL(fileURLWithPath: $0).lastPathComponent } ?? ""
            return moved
        }
    }

    /// A chat host that knows only the chat's folder, as this Mac's acpmux reports it.
    struct SessionFolderHost: AgentPaneHostProviding {
        let folder: String
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
        func sessionFolder(sessionId: String) async throws -> AgentPaneSessionFolder? { AgentPaneSessionFolder(cwd: folder, isLocal: true) }
    }

    struct Moved {
        var calls: [[String]] = []
        var macSocket = ""
        var surface: UInt64 = 0
        var folderName = ""
        var machineStore = ""
        var machineTab: TabModel?
        var attachesThroughMachine = false
        var badge: String?
        var terminalFolders: [String] = []
        var macStillHasTab = true
    }

    /// Runs `body` with a live chat tab on this Mac and a connected Cloud machine; the stand-in
    /// CLI answers as `mode` says (``Stop``'s raw values, or `moves`).
    private static func withMove(_ mode: String, _ body: (Move) async throws -> Void) async throws {
        let binary = try #require(SameTreeDaemonBinary.url)
        // A real path (no /tmp symlink): the daemon reports a terminal's folder as it launched it.
        let root = URL(fileURLWithPath: "/private/tmp/cn-move-\(UUID().uuidString.prefix(8).lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("proj", isDirectory: true)
        try FileManager.default.createDirectory(at: project.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let workRoot = root.appendingPathComponent("vm-home/work", isDirectory: true)
        try FileManager.default.createDirectory(at: workRoot, withIntermediateDirectories: true)
        let log = root.appendingPathComponent("cli.log")
        let cli = try standInCLI(in: root, log: log, mode: mode, vmState: root.appendingPathComponent("vm-state"))

        let environment: @Sendable () -> [String: String] = {
            ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "SHELL": "/bin/sh", "TERM": "xterm-256color"]
        }
        let mac = DaemonLauncher(configuration: .init(binary: binary, session: "cn-move-mac-\(UUID().uuidString.prefix(6).lowercased())",
                                                      stateDirectory: root.appendingPathComponent("mac-state")), environment: environment)
        let vm = DaemonLauncher(configuration: .init(binary: binary, session: "cn-move-vm-\(UUID().uuidString.prefix(6).lowercased())",
                                                     stateDirectory: root.appendingPathComponent("vm-state")), environment: environment)
        _ = NSApplication.shared
        // The app's own defaults, as the app keeps them, for this run only.
        let suite = "cn-move-\(UUID().uuidString.prefix(8).lowercased())"
        let ledger = try #require(UserDefaults(testSuiteName: suite))
        defer { ledger.removePersistentDomain(forName: suite) }
        let vmSocket = try await vm.endpointProvider().socketPath
        func app() async throws -> (AppServices, CloudMachineSession) {
            let services = AppServices(environment: AppEnvironment.current([:]))
            AppActions.bind(services)
            services.windows.ordersWindowsIn = false
            services.cloud.move = CloudMoveSetup(cli: cli, workRoots: [workRoot.path], timeout: .seconds(5), ledger: ledger)
            services.daemon.start {
                DaemonConnection(configuration: DaemonConnection.Configuration(terminalEnvironment: nil), endpointProvider: mac.endpointProvider)
            }
            services.windows.restoreWhenLoaded()
            let machine = Self.machine(services, cli: cli, root: root)
            services.machines.add(machine)
            machine.daemon.start(remote: { vmSocket })
            return (services, machine)
        }
        let (services, machine) = try await app()

        let move = Move(services: services, machine: machine, project: project, workRoot: workRoot, log: log, vmSocket: vmSocket)
        move.relaunched = app
        move.machineLauncher = vm
        let result: Result<Void, any Error>
        do {
            try await openChat(move)
            try await body(move)
            result = .success(())
        } catch {
            result = .failure(error)
        }
        await end(move.services.daemon)
        await end(move.machine.daemon)
        for controller in move.services.windows.controllers { controller.window?.close() }
        try result.get()
    }

    /// Opens a live chat (with a session) in this Mac's first workspace, as a chat the app opened.
    private static func openChat(_ move: Move) async throws {
        let services = move.services, machine = move.machine
        let deadline = ContinuousClock.now + .seconds(60)
        func ready() -> Bool {
            services.daemon.store.workspaces.contains { $0.screens.contains { !$0.panes.isEmpty } }
                && machine.daemon.connection != nil && AgentTabStore.registryHost(of: machine.daemon) != nil
        }
        while !ready(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(100)) }
        try #require(ready(), "the daemons did not come up")
        let connection = try #require(services.daemon.connection)
        let pane = try #require(services.daemon.store.workspaces.first?.screens.first?.panes.first)
        let record = AgentSessionRef(host: AgentSessionRef.host(installID: "cn-move-test"), hostName: "This Mac", session: "chat-live", harness: "claude")
        let created = try await connection.request(NewConversationTabRequest(agentSession: record, pane: pane.handle))
        move.tabID = created.tabResourceID?.rawValue ?? "surface:\(created.surface.rawValue)"
        move.surface = created.surface.rawValue
        while services.locateTab(move.tabID, onMachine: services.machines.local.machineID) == nil, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        move.key = try #require(services.locateTab(move.tabID, onMachine: services.machines.local.machineID)?.0.id, "the chat tab did not appear")
    }

    /// A stand-in `cmux`: records each call's arguments (unit-separated). Like the real sync,
    /// `link seed push` creates the synced folder (in `syncTimeout` it outlives the CLI timeout);
    /// `link agent move` answers as `mode` says. A move that answers ok also leaves what the machine
    /// daemon's own `agent-transfer-finish` would: the landed chat's record (`agent-transfer-landed.json`
    /// next to that daemon's registry in `vmState`), without which the daemon refuses a `registry:` tab
    /// naming the chat (cx-k21v). `tabFailed` leaves it out, so the machine's chat tab can't open
    /// until ``Move/land()``.
    private static func standInCLI(in root: URL, log: URL, mode: String, vmState: URL) throws -> URL {
        let url = root.appendingPathComponent("cmux")
        let script = """
            #!/bin/sh
            line=""
            for arg in "$@"; do line="$line$(printf '\\037')$arg"; done
            printf '%s\\n' "${line#?}" >> '\(log.path)'
            case "$1 $2 $3" in
            "link seed push")
                [ '\(mode)' = syncTimeout ] && exec sleep 30
                if [ '\(mode)' = syncOutdated ]; then
                    echo '{"ok":false,"error":"the machine runs an older cmux-tui (0000old) without fs-v1; update the machine","error_code":"machine_outdated"}'
                    exit 1
                fi
                for target in "$@"; do :; done
                mkdir -p "$target"
                echo '{"ok":true,"written":1,"unchanged":0,"deleted":0,"skipped":0,"bytes":4}' ;;
            "link machine update")
                case '\(mode)' in
                updates) : > '\(root.path)/updated'; echo '{"ok":true,"updated":true,"build":"new","previous_build":"0000old"}' ;;
                updateUnsupported) echo '{"ok":false,"error":"too old to update in place","error_code":"machine_update_unsupported"}'; exit 1 ;;
                *) exit 64 ;;
                esac ;;
            "link agent move")
                case '\(mode)' in
                updates | updateUnsupported)
                    if [ ! -e '\(root.path)/updated' ]; then
                        echo '{"ok":false,"error":"the machine runs an older cmux-tui (0000old) without agent-transfer-v1; update the machine","error_code":"machine_outdated"}'
                        exit 1
                    fi ;;
                esac
                case '\(mode)' in
                lateRefusal) sleep 3; echo '{"ok":false,"error":"transfer refused by test destination","error_code":"agent_transfer.unavailable"}'; exit 1 ;;
                unresolved) echo '{"ok":false,"error":"the move did not finish","error_code":"move_unresolved","retry_after_seconds":5}'; exit 1 ;;
                inProgress) echo '{"ok":false,"error":"the chat is moving","error_code":"move_in_progress"}'; exit 1 ;;
                badAnswer) echo 'thread main panicked'; exit 101 ;;
                timeout) exec sleep 30 ;;
                teamMachine) echo '{"ok":false,"error":"a team machine","error_code":"agent_session.team_vm_blocked"}'; exit 1 ;;
                unavailable) echo '{"ok":false,"error":"this daemon has no acpmux or host to move chats with","error_code":"agent_transfer.unavailable","side":"target"}'; exit 1 ;;
                outdated) echo '{"ok":false,"error":"the target daemon runs an older cmux-tui (0000old) without agent-transfer-v1","error_code":"machine_outdated","side":"target"}'; exit 1 ;;
                macOutdated) echo '{"ok":false,"error":"the source daemon runs an older cmux-tui (0000old) without agent-transfer-v1","error_code":"machine_outdated","side":"source"}'; exit 1 ;;
                *)
                    registry=$(find '\(vmState.path)' -name workspace-registry.sqlite3 -print | head -n 1)
                    [ -n "$registry" ] || exit 70
                    [ '\(mode)' = tabFailed ] || printf '[{"session":"chat-on-vm","landed_at_ms":%s000}]' "$(date +%s)" > "$(dirname "$registry")/agent-transfer-landed.json"
                    echo '{"ok":true,"session_id":"chat-on-vm","transfer_id":"tr-1","bytes":42,"resolved":false}' ;;
                esac ;;
            *) exit 64 ;;
            esac

            """
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    /// A Cloud machine whose link this test replaces: its daemon is started on the second
    /// daemon's socket, and its app link answers `owner` with a socket no connect reaches.
    static func machine(_ services: AppServices, cli: URL, root: URL) -> CloudMachineSession {
        CloudTestLink.session(id: "vm-move", name: "Move VM")
    }

    /// Ends `daemon`'s connection and its daemon with its terminals, so no host outlives the test.
    static func end(_ daemon: DaemonService) async {
        guard let connection = daemon.connection else { return }
        daemon.shutdownConnection()
        await connection.close()
        _ = try? await connection.shutdownDaemon(endTerminals: true)
    }
}
