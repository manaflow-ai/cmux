#if os(iOS)
import CmuxMobileAuth
import CmuxMobileChief
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
@testable import CmuxMobileShell

/// I37 (Aziz, 2026-12-03, on the Message Chief sheet: "remove it"): Send Message… on a workspace
/// or a tab, and the Message Chief shortcut, open the Chief tab (its root is the main Chief's
/// conversation) with the message in its own message box and the keyboard up, as the Mac's Home
/// message box gets the link chip. No sheet, nothing pushed over the root, and nothing is sent
/// until the person sends it there.
@MainActor @Suite(.serialized) struct MessageChiefNoSheetTests {
    func makeShell() -> ShellModel {
        let auth = CmuxMobileAuthModel.live(environment: ["CMUX_MOBILE_MOCK_AUTH": "1"], bundleIdentifier: "dev.cmux.mobile.tests",
                                            devTag: nil, devBuild: false)
        let defaults = UserDefaults(suiteName: "MessageChiefNoSheetTests-\(UUID().uuidString)")!
        return ShellModel(store: .mock(), auth: auth, settings: SettingsStore(defaults: defaults), sidebar: SidebarModel(),
                          lastOpen: LastOpenMemory(load: { nil }, save: { _ in }))
    }

    @Test func sendMessageAboutAWorkspaceOpensTheChiefWithItsLink() {
        let shell = makeShell()
        shell.tab = .workspaces
        let subject = ChiefMessageAbout(title: "api [prod]", link: "cmux://workspace/ws_01ABC", macID: "mac-1")
        _ = ChiefSources.shared.mac.takeCarriedComposer()
        shell.messageChief(about: subject)
        #expect(shell.tab == .chief)
        #expect(shell.chiefPath.isEmpty)
        let carried = ChiefSources.shared.mac.takeCarriedComposer()
        #expect(carried?.text == "[api (prod)](cmux://workspace/ws_01ABC) ")
        #expect(carried?.focused == true)
    }

    @Test func theMessageChiefShortcutOpensTheChiefWithItsText() {
        let shell = makeShell()
        shell.tab = .settings
        _ = ChiefSources.shared.mac.takeCarriedComposer()
        shell.messageChief(text: "Ship the build")
        #expect(shell.tab == .chief)
        #expect(shell.chiefPath.isEmpty)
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
