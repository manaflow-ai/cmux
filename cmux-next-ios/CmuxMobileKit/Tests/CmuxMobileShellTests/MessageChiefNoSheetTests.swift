#if os(iOS)
import CmuxMobileAuth
import CmuxMobileChief
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
@testable import CmuxMobileShell

/// I37 (Aziz, 2026-12-03, on the Message Chief sheet: "remove it"): Send Message… on a workspace
/// or a tab, and the Message Chief shortcut, open Home's Chief with the message in its own message
/// box and the keyboard up, as the Mac's Home message box gets the link chip. No sheet, and
/// nothing is sent until the person sends it there.
@MainActor @Suite(.serialized) struct MessageChiefNoSheetTests {
    func makeShell() -> ShellModel {
        let auth = CmuxMobileAuthModel.live(environment: ["CMUX_MOBILE_MOCK_AUTH": "1"], bundleIdentifier: "dev.cmux.mobile.tests",
                                            devTag: nil, devBuild: false)
        let defaults = UserDefaults(suiteName: "MessageChiefNoSheetTests-\(UUID().uuidString)")!
        return ShellModel(store: .mock(), auth: auth, settings: SettingsStore(defaults: defaults), sidebar: SidebarModel(),
                          lastOpen: LastOpenMemory(load: { nil }, save: { _ in }))
    }

    /// Waits for the shell's queued moves to run. Since #74912 a move waits for the next display frame whenever a
    /// navigation stack is on screen anywhere in the process (`NavigationTransitions.shared`, `afterTransitions`), and
    /// another suite of this test process can have one in a window (WorkspacesNavBarAfterRouteTests,
    /// WorkspaceOverPageTests): a whole-kit run then read the tab before the move ran (".workspaces"). Alone, with no
    /// stack on screen, the moves run at once and this returns at once.
    func moved(_ shell: ShellModel) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while shell.navigator.running || !shell.navigator.queue.isEmpty, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10)) // test: polls the shell's move queue, which runs on display frames
        }
    }

    @Test func sendMessageAboutAWorkspaceOpensTheChiefWithItsLink() async {
        let shell = makeShell()
        shell.tab = .workspaces
        let subject = ChiefMessageAbout(title: "api [prod]", link: "cmux://workspace/ws_01ABC", macID: "mac-1")
        _ = ChiefSources.shared.mac.takeCarriedComposer()
        shell.messageChief(about: subject)
        await moved(shell)
        #expect(shell.tab == .home)
        #expect(shell.homePath.count == 1)
        let carried = ChiefSources.shared.mac.takeCarriedComposer()
        #expect(carried?.text == "[api (prod)](cmux://workspace/ws_01ABC) ")
        #expect(carried?.focused == true)
    }

    @Test func theMessageChiefShortcutOpensTheChiefWithItsText() async {
        let shell = makeShell()
        shell.tab = .settings
        _ = ChiefSources.shared.mac.takeCarriedComposer()
        shell.messageChief(text: "Ship the build")
        await moved(shell)
        #expect(shell.tab == .home)
        #expect(shell.homePath.count == 1)
        let carried = ChiefSources.shared.mac.takeCarriedComposer()
        #expect(carried?.text == "Ship the build")
        #expect(carried?.focused == true)
    }

    /// An empty shortcut still opens the Chief with the keyboard up, and an empty box.
    @Test func anEmptyShortcutOpensAnEmptyMessageBox() {
        let shell = makeShell()
        _ = ChiefSources.shared.mac.takeCarriedComposer()
        shell.messageChief(text: "")
        let carried = ChiefSources.shared.mac.takeCarriedComposer()
        #expect(carried?.text == nil)
        #expect(carried?.focused == true)
    }
}
#endif
