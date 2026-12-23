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
///
/// Each test's shell opens Chief sessions of its own: the shared ones (``ChiefSources/shared``) are
/// every suite's in this process, where a Chief screen another suite had in a window took the
/// message box, or a Cloud Chief made ready became the one written to (2026-12-15, CI: nothing carried).
@MainActor @Suite(.serialized) struct MessageChiefNoSheetTests {
    let sources: ChiefSources

    init() {
        sources = ChiefSources(mac: ChiefSession(backend: ChiefOfflineBackend()), cloud: ChiefSession(backend: ChiefOfflineBackend()),
                               selection: UserDefaults(suiteName: "MessageChiefNoSheetTests-chief-\(UUID().uuidString)")!)
    }

    func makeShell() -> ShellModel {
        let auth = CmuxMobileAuthModel.live(environment: ["CMUX_MOBILE_MOCK_AUTH": "1"], bundleIdentifier: "dev.cmux.mobile.tests",
                                            devTag: nil, devBuild: false)
        let defaults = UserDefaults(suiteName: "MessageChiefNoSheetTests-\(UUID().uuidString)")!
        return ShellModel(store: .mock(), auth: auth, settings: SettingsStore(defaults: defaults), sidebar: SidebarModel(),
                          lastOpen: LastOpenMemory(load: { nil }, save: { _ in }), chiefSources: sources)
    }

    /// Waits, at most 20 s, for the shell's queued moves to run and the move to the Chief tab. Since #74912 a move
    /// waits for the next display frame whenever a navigation stack is on screen anywhere in the process
    /// (`NavigationTransitions.shared`, `afterTransitions`), and another suite of this test process can have one in a
    /// window (WorkspacesNavBarAfterRouteTests, WorkspaceOverPageTests): a whole-kit run then read the tab before the
    /// move ran. Alone, with no stack on screen, the moves run at once and this returns at once.
    func settled(_ shell: ShellModel) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while shell.navigator.running || !shell.navigator.queue.isEmpty || shell.tab != .chief, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10)) // test: polls the shell's move queue, which runs on display frames
        }
    }

    @Test func sendMessageAboutAWorkspaceOpensTheChiefWithItsLink() async {
        let shell = makeShell()
        shell.tab = .workspaces
        let subject = ChiefMessageAbout(title: "api [prod]", link: "cmux://workspace/ws_01ABC", macID: "mac-1")
        shell.messageChief(about: subject)
        await settled(shell)
        #expect(shell.tab == .chief)
        #expect(shell.chiefPath.isEmpty)
        let carried = sources.primary.takeCarriedComposer()
        #expect(carried?.text == "[api (prod)](cmux://workspace/ws_01ABC) ")
        #expect(carried?.focused == true)
    }

    @Test func theMessageChiefShortcutOpensTheChiefWithItsText() async {
        let shell = makeShell()
        shell.tab = .settings
        shell.messageChief(text: "Ship the build")
        await settled(shell)
        #expect(shell.tab == .chief)
        #expect(shell.chiefPath.isEmpty)
        let carried = sources.primary.takeCarriedComposer()
        #expect(carried?.text == "Ship the build")
        #expect(carried?.focused == true)
    }

    /// An empty shortcut still opens the Chief with the keyboard up, and an empty box.
    @Test func anEmptyShortcutOpensAnEmptyMessageBox() async {
        let shell = makeShell()
        shell.messageChief(text: "")
        await settled(shell)
        let carried = sources.primary.takeCarriedComposer()
        #expect(carried?.text == nil)
        #expect(carried?.focused == true)
    }
}
#endif
