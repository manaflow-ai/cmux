import CmuxMobileAuth
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
@testable import CmuxMobileShell

#if os(iOS)
/// The root tab bar stays while a finger is down on it (``ShellModel/tabBarPressed``), so the
/// shell never hides it under a press: iOS 26 left the pressed item drawn 1.16x, clipped by its
/// pill, when the bar hid under the finger (Aziz, 2026-12-06). It hides once the finger lifts.
@MainActor @Suite(.serialized) struct TabBarPressTests {
    func makeShell() -> ShellModel {
        let auth = CmuxMobileAuthModel.live(environment: ["CMUX_MOBILE_MOCK_AUTH": "1"], bundleIdentifier: "dev.cmux.mobile.tests",
                                            devTag: nil, devBuild: false)
        let defaults = UserDefaults(suiteName: "TabBarPressTests-\(UUID().uuidString)")!
        return ShellModel(store: .mock(), auth: auth, settings: SettingsStore(defaults: defaults), sidebar: SidebarModel(),
                          lastOpen: LastOpenMemory(load: { nil }, save: { _ in }), feedEnabled: false)
    }

    @Test func aPageOpenedUnderAPressKeepsTheBarUntilTheLift() throws {
        let shell = makeShell()
        shell.tab = .workspaces
        shell.tabBarPressed = true
        shell.workspacesPath = [try #require(shell.store.workspaces.first)]
        #expect(shell.showsTabBar(on: .workspaces, layout: .phone))
        shell.tabBarPressed = false
        #expect(!shell.showsTabBar(on: .workspaces, layout: .phone))
    }

    @Test func withNoPressThePageHidesTheBarAsBefore() throws {
        let shell = makeShell()
        shell.tab = .workspaces
        #expect(shell.showsTabBar(on: .workspaces, layout: .phone))
        shell.workspacesPath = [try #require(shell.store.workspaces.first)]
        #expect(!shell.showsTabBar(on: .workspaces, layout: .phone))
        shell.workspacesPath = []
        #expect(shell.showsTabBar(on: .workspaces, layout: .phone))
    }
}
#endif
