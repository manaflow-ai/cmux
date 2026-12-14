import AppKit
import CmuxNextAgentActivity
@testable import CmuxNextAgentLanes
@testable import CmuxNextApp
import CmuxNextCompat
@testable import CmuxNextDesign
import CmuxNextDesignTokens
@testable import CmuxNextSidebar
import CmuxNextTestSupport
@testable import CmuxNextUpdater
import Foundation
import Observation
import Testing

/// On an update and restart (`LaunchShell` does not cover the window with a cached screenshot),
/// every debug tunable override and sidebar startup feed must settle synchronously before the first
/// frame commits. Previously `DebugSettingsService.start()` activated `TunableStore.shared` via an
/// asynchronous detached read while `followTopItems`, `SidebarCardFeed.start` (for `updateCard` and
/// `noticeCard`), `followAvailableUpdate`, and `SidebarPriorityFeed` all waited for an async `Task`
/// turn — painting frame 1 with defaults/missing chrome and then thrashing the sidebar layout a turn
/// later.
@MainActor
@Suite(.serialized, .closesItsWindows)
struct SidebarLaunchDebugTunablesTests {
    @Test func debugSettingsLaunchReadAppliesSavedSidebarTunablesBeforeFirstFrame() async throws {
        _ = NSApplication.shared
        let file = FileManager.default.temporaryDirectory
            .appending(path: "sidebar-launch-tunables-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let payload = """
        {
          "version": 1,
          "values": {
            "sidebar.workspacesAsTabs": true,
            "sidebar.groupByStatus": true,
            "sidebar.rowTitle": "focusedTab"
          }
        }
        """
        try Data(payload.utf8).write(to: file)

        let services = AppServices(environment: AppEnvironment.current([:]))
        let read = try #require(await DebugSettingsService.startLaunchRead(
            launch: services.environment.launch,
            environment: [DebugSettingsService.fileOverrideKey: file.path],
            devTools: true
        ).value)

        // Isolated store so this test never mutates `TunableStore.shared` or leaks a writer to a temp file.
        let store = TunableStore()
        services.debugSettings.start(launch: read, store: store, applyProcessSideEffects: false)

        // Synchronous check in the launch turn, before any window paints:
        #expect(SidebarTunables.workspacesAsTabs.value(in: store) == true,
                "sidebar.workspacesAsTabs was still at its default before the first frame")
        #expect(SidebarTunables.groupByStatus.value(in: store) == true,
                "sidebar.groupByStatus was still at its default before the first frame")
        #expect(SidebarTunables.rowTitle.value(in: store) == .focusedTab,
                "sidebar.rowTitle was still at its default before the first frame")

        // Zero post-first-frame tunable mutations after activation.
        let mutations = CmuxNextCompat.Atomic<Int>(0)
        withObservationTracking {
            _ = SidebarTunables.workspacesAsTabs.value(in: store)
            _ = SidebarTunables.groupByStatus.value(in: store)
            _ = SidebarTunables.rowTitle.value(in: store)
        } onChange: {
            mutations.wrappingAdd(1, ordering: .relaxed)
        }
        for _ in 0..<20 { await Task.yield() }
        #expect(mutations.load(ordering: .relaxed) == 0,
                "a late tunable load mutated observers after the first frame")
    }

    @Test func prepareLaunchActivatesSavedTunablesBeforeServicesConstruct() throws {
        let file = FileManager.default.temporaryDirectory
            .appending(path: "prepare-launch-tunables-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let payload = """
        {
          "version": 1,
          "values": {
            "sidebar.workspacesAsTabs": true,
            "sidebar.groupByStatus": true,
            "sidebar.rowTitle": "focusedTab"
          }
        }
        """
        let store = TunableStore()
        let read = TunableStore.LaunchRead(fileURL: file, data: Data(payload.utf8))
        let launch = AppEnvironment.current([:]).launch

        let preparedURL = DebugSettingsService.prepareLaunch(
            launch: launch, preloaded: read, store: store, devTools: true, applyProcessSideEffects: false
        )

        #expect(preparedURL == file)
        #expect(store.isActive)
        #expect(SidebarTunables.workspacesAsTabs.value(in: store) == true)
        #expect(SidebarTunables.groupByStatus.value(in: store) == true)
        #expect(SidebarTunables.rowTitle.value(in: store) == .focusedTab)
    }

    @Test func followTopItemsWritesNavItemsSynchronouslyBeforeFirstFrame() {
        let previousNav = DesignSettings.shared.sidebarSections.nav
        DesignSettings.shared.sidebarSections.nav = [SidebarNavRow(action: "newSurface", title: "New Terminal")]
        defer { DesignSettings.shared.sidebarSections.nav = previousNav }

        let model = SidebarModel()
        let task = model.followTopItems(document: { nil })
        defer { task.cancel() }

        #expect(model.transientTopItems.count == 1,
                "transientTopItems was empty in the sidebar init turn")
        #expect(model.transientTopItems.first?.info.title == "New Terminal")
    }

    @Test func cardFeedWritesStagedUpdateAndNoticeCardsSynchronouslyBeforeFirstFrame() {
        let defaults = UpdateCardHideTests.defaults()
        let stagedUpdater = UpdateCardHideTests.updater(defaults: defaults)
        stagedUpdater.debugStage(version: UpdateCardHideTests.version,
                                 notes: .debugFake(version: UpdateCardHideTests.version, changes: 2))
        let stagedModel = SidebarModel()
        let stagedTask = SidebarCardFeed.start(model: stagedModel, updater: stagedUpdater)
        defer { stagedTask.cancel() }
        #expect(stagedModel.updateCard != nil,
                "staged updateCard was nil in the sidebar init turn")

        let noticeDefaults = UpdateCardHideTests.defaults()
        let idleUpdater = UpdateCardHideTests.updater(defaults: noticeDefaults)
        let noticeModel = SidebarModel()
        let noticeTask = SidebarCardFeed.start(model: noticeModel, updater: idleUpdater,
                                               restoring: { "Restoring workspace…" })
        defer { noticeTask.cancel() }
        #expect(noticeModel.noticeCard != nil,
                "noticeCard was nil in the sidebar init turn")
    }

    @Test func followAvailableUpdateShowsFooterButtonSynchronouslyBeforeFirstFrame() {
        _ = NSApplication.shared
        let (updater, _) = UpdateOneClickInstallTests.make(oneClick: false)
        updater.foundUpdateAsksOnCard = false
        updater.debugIndicatorPhase = .checking
        updater.debugIndicatorPhase = .available(version: "2.0.0")
        let sidebar = SidebarView(model: SidebarModel(), design: DesignSettings())
        let task = SidebarCardFeed.followAvailableUpdate(sidebar, updater: updater)
        defer { task.cancel() }

        #expect(!sidebar.updateAvailableButton.isHidden,
                "updateAvailableButton stayed hidden in the sidebar init turn")
    }

    @Test func priorityFeedShowsBellAndPanelSynchronouslyBeforeFirstFrame() {
        _ = NSApplication.shared
        let store = AgentLaneStore()
        let marks = AgentPriorityMarks(defaults: nil)
        let chats = AgentPriorityChats(marks: marks, stores: [store], checksFailing: { _ in false }) { _, _ in }
        let feed = SidebarPriorityFeed(
            settings: .init(enabled: { true }, shown: { true }),
            hooks: .init(shortcut: { nil }, open: { _ in }, rowAction: { _ in }, toggleShown: {}),
            chats: chats
        )
        let sidebar = SidebarView(model: SidebarModel(), design: DesignSettings())
        let task = feed.start(sidebar)
        defer { task.cancel() }

        #expect(!sidebar.priorityButton.isHidden,
                "priorityButton stayed hidden in the sidebar init turn")
        #expect(!sidebar.priorityPanelView.isHidden,
                "priorityPanelView stayed hidden in the sidebar init turn")
    }

    @Test func priorityFeedClearsStalePanelSynchronouslyWhenRestartedDisabled() {
        _ = NSApplication.shared
        let store = AgentLaneStore()
        let marks = AgentPriorityMarks(defaults: nil)
        let chats = AgentPriorityChats(marks: marks, stores: [store], checksFailing: { _ in false }) { _, _ in }
        let sidebar = SidebarView(model: SidebarModel(), design: DesignSettings())

        let enabledFeed = SidebarPriorityFeed(
            settings: .init(enabled: { true }, shown: { true }),
            hooks: .init(shortcut: { nil }, open: { _ in }, rowAction: { _ in }, toggleShown: {}),
            chats: chats
        )
        let enabledTask = enabledFeed.start(sidebar)
        enabledTask.cancel()
        #expect(!sidebar.priorityButton.isHidden)

        let disabledFeed = SidebarPriorityFeed(
            settings: .init(enabled: { false }, shown: { false }),
            hooks: .init(shortcut: { nil }, open: { _ in }, rowAction: { _ in }, toggleShown: {}),
            chats: chats
        )
        let disabledTask = disabledFeed.start(sidebar)
        defer { disabledTask.cancel() }

        #expect(sidebar.priorityButton.isHidden,
                "restarting priority feed disabled left stale priorityButton visible")
        #expect(sidebar.priorityPanelView.isHidden,
                "restarting priority feed disabled left stale priorityPanelView visible")
    }
}
