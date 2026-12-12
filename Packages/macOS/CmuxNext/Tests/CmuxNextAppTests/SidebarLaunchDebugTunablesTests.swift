import AppKit
import CmuxNextAgentActivity
@testable import CmuxNextAgentLanes
@testable import CmuxNextApp
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
@testable import CmuxNextUpdater
import Foundation
import Testing

/// On an update and restart (`LaunchShell` does not cover the window with a cached screenshot),
/// sidebar startup feeds must settle synchronously before the first frame commits rather than
/// mutating on a later async `Task` turn and thrashing the sidebar layout.
@MainActor
@Suite(.serialized, .closesItsWindows)
struct SidebarLaunchDebugTunablesTests {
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
