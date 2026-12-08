import AppKit
import CmuxHomeCore
import CmuxSettings
import Foundation
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

/// Chief Home is a line in workspace Focus Back/Forward history like any
/// workspace: opening it records an entry, Back leaves it and Forward returns.
/// Leo, 2026-12-07: "the chief does not appear in the forward/back history of
/// workspaces. when you click into it, there is no additional history line that
/// you can go back and forth to."
@MainActor
@Suite("Chief Home in focus history", .serialized)
struct ChiefHomeFocusHistoryTests {
    private struct ChiefEnabledOverride {
        let key = ChiefCatalogSection().enabled.userDefaultsKey
        let original: Any?

        init(_ enabled: Bool) {
            original = UserDefaults.standard.object(forKey: key)
            ChiefSettings.setEnabled(enabled)
        }

        func restore() {
            if let original {
                UserDefaults.standard.set(original, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
    }

    private func settle() {
        FocusSurfaceBroadcaster.shared.flush()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    /// Opening Home from a workspace (shortcut, menu, palette, sidebar row all
    /// call `open()`) leaves a history line in both directions.
    @Test func openingHomeRecordsAHistoryLine() throws {
        let setting = ChiefEnabledOverride(true)
        defer { setting.restore() }
        let manager = TabManager()
        let work = try #require(manager.selectedWorkspace)
        _ = try #require(ChiefHomeNavigation.ensureHome(in: manager))
        manager.selectWorkspace(work)
        settle()

        let sidebar = SidebarSelectionState()
        ChiefHomeNavigation(sidebarSelectionState: sidebar, tabManager: manager).open()
        settle()
        #expect(manager.selectedWorkspace?.isChiefHome == true)

        #expect(manager.canNavigateBack)
        manager.navigateBack()
        settle()
        #expect(manager.selectedTabId == work.id)

        #expect(manager.canNavigateForward)
        manager.navigateForward()
        settle()
        #expect(manager.selectedWorkspace?.isChiefHome == true)
    }

    /// Home created on first open (no Home yet) is recorded too.
    @Test func firstOpenCreatesHomeAndRecordsIt() throws {
        let setting = ChiefEnabledOverride(true)
        defer { setting.restore() }
        let manager = TabManager()
        let work = try #require(manager.selectedWorkspace)
        settle()

        ChiefHomeNavigation(sidebarSelectionState: SidebarSelectionState(), tabManager: manager).open()
        settle()
        #expect(manager.selectedWorkspace?.isChiefHome == true)
        #expect(manager.canNavigateBack)
        manager.navigateBack()
        settle()
        #expect(manager.selectedTabId == work.id)
    }

    /// Home shows in the Back menu, so the history line is visible.
    @Test func homeAppearsInTheBackMenu() throws {
        let setting = ChiefEnabledOverride(true)
        defer { setting.restore() }
        let manager = TabManager()
        let work = try #require(manager.selectedWorkspace)
        let home = try #require(ChiefHomeNavigation.ensureHome(in: manager))
        manager.selectWorkspace(work)
        settle()
        ChiefHomeNavigation(sidebarSelectionState: SidebarSelectionState(), tabManager: manager).open()
        settle()
        manager.selectWorkspace(work)
        settle()

        let back = manager.focusHistoryMenuSnapshot(direction: .back, maxItemCount: 10)
        #expect(back.items.contains { $0.entry.workspaceId == home.id })
    }
}
