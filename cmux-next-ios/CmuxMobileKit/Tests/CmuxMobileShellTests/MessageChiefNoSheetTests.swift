#if os(iOS)
import CmuxMobileAuth
import CmuxMobileChief
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
@testable import CmuxMobileShell

/// I37 (Aziz, 2026-12-03, on the Message Chief sheet: "remove it"): Mention in Chief… (then Send
/// Message…) on a workspace or a tab, and the Message Chief shortcut, open the Chief tab (its root is the main Chief's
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

    /// No Chief screen is up in these tests, whatever another suite left in a window: one that is
    /// would take the text into its own field (``ChiefSession/openComposer(with:)``), and its stack
    /// defers the shell's moves to the next frame (`NavigationTransitions.afterTransitions`).
    func clearScreens() {
        ChiefSources.shared.mac.unsentTextSink = nil
        _ = ChiefSources.shared.mac.takeCarriedComposer()
    }

    /// The move to the Chief tab, at most 5 s.
    func settled(_ shell: ShellModel) async {
        for _ in 0..<100 where shell.tab != .chief { try? await Task.sleep(for: .milliseconds(50)) }
    }

    @Test func sendMessageAboutAWorkspaceOpensTheChiefWithItsLink() async {
        let shell = makeShell()
        shell.tab = .workspaces
        let subject = ChiefMessageAbout(title: "api [prod]", link: "cmux://workspace/ws_01ABC", macID: "mac-1")
        clearScreens()
        shell.messageChief(about: subject)
        await settled(shell)
        #expect(shell.tab == .chief)
        #expect(shell.chiefPath.isEmpty)
        let carried = ChiefSources.shared.mac.takeCarriedComposer()
        #expect(carried?.text == "[api (prod)](cmux://workspace/ws_01ABC) ")
        #expect(carried?.focused == true)
    }

    @Test func theMessageChiefShortcutOpensTheChiefWithItsText() async {
        let shell = makeShell()
        shell.tab = .settings
        clearScreens()
        shell.messageChief(text: "Ship the build")
        await settled(shell)
        #expect(shell.tab == .chief)
        #expect(shell.chiefPath.isEmpty)
        let carried = ChiefSources.shared.mac.takeCarriedComposer()
        #expect(carried?.text == "Ship the build")
        #expect(carried?.focused == true)
    }

    /// An empty shortcut still opens the Chief with the keyboard up, and an empty box.
    @Test func anEmptyShortcutOpensAnEmptyMessageBox() async {
        let shell = makeShell()
        clearScreens()
        shell.messageChief(text: "")
        await settled(shell)
        let carried = ChiefSources.shared.mac.takeCarriedComposer()
        #expect(carried?.text == nil)
        #expect(carried?.focused == true)
    }
}
#endif
