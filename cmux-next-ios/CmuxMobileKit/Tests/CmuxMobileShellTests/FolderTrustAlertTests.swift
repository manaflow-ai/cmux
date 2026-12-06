#if os(iOS)
import CmuxMobileAgentChat
import CmuxMobileAuth
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
@testable import CmuxMobileShell

/// T45 fix-forward: the Mac's folder trust question for a start it refused (New Task, New Agent
/// Chat With…, a new chat tab) is an alert over the shell, as the Mac's pane asks it: "Trust this
/// folder?", or the Mac's receipt for a folder the person marked Don't Trust, with Trust Folder
/// and Not Now. The answer goes back to the start (``WorkspaceCreator/askingTrust(_:)``).
@MainActor @Suite(.serialized) struct FolderTrustAlertTests {
    func makeShell() -> ShellModel {
        let auth = CmuxMobileAuthModel.live(environment: ["CMUX_MOBILE_MOCK_AUTH": "1"], bundleIdentifier: "dev.cmux.mobile.tests",
                                            devTag: nil, devBuild: false)
        let defaults = UserDefaults(suiteName: "FolderTrustAlertTests-\(UUID().uuidString)")!
        return ShellModel(store: .mock(), auth: auth, settings: SettingsStore(defaults: defaults), sidebar: SidebarModel(),
                          lastOpen: LastOpenMemory(load: { nil }, save: { _ in }))
    }

    func asking(_ shell: ShellModel, _ ask: FolderTrustAsk) async throws -> (Task<Bool?, Never>, PendingFolderTrust) {
        let answer = Task { await shell.creator.askTrust?(ask) }
        for _ in 0..<500 where shell.folderTrust == nil { await Task.yield() }
        return (answer, try #require(shell.folderTrust))
    }

    let marked = FolderTrustAsk(macID: "mac-studio", folder: "/Users/me/app", agent: "Claude Code", marked: true)
    let pending = FolderTrustAsk(macID: "mac-studio", folder: "/Users/me/web", agent: "Codex", marked: false)

    /// The shell asks every start's trust question; Trust Folder answers yes and the alert goes.
    @Test func trustFolderAnswersTheStart() async throws {
        let shell = makeShell()
        let (answer, question) = try await asking(shell, marked)
        #expect(question.title == AgentStartCopy.markedTitle("app"))
        #expect(question.message.contains("/Users/me/app") && question.message.contains("Aziz's Mac Studio"))
        #expect(question.message.contains(AgentStartCopy.markedBody))
        #expect(shell.terminalTabs.shellCovered, "a terminal under the alert gives up the keyboard")
        shell.answerFolderTrust(question, trust: true)
        #expect(await answer.value == true)
        #expect(shell.folderTrust == nil)
    }

    /// A folder nobody answered for: "Trust this folder?"; Not Now answers no.
    @Test func notNowAnswersNo() async throws {
        let shell = makeShell()
        let (answer, question) = try await asking(shell, pending)
        #expect(question.title == AgentStartCopy.trustTitle)
        #expect(question.message.contains(AgentStartCopy.trustBody))
        shell.answerFolderTrust(question, trust: false)
        #expect(await answer.value == false)
        #expect(shell.folderTrust == nil)
    }

    /// One question at a time: another start's while one is up gets no at once (its refusal
    /// shows); the first stays up, and only its first answer counts.
    @Test func oneQuestionAtATime() async throws {
        let shell = makeShell()
        let (answer, question) = try await asking(shell, marked)
        #expect(await shell.askFolderTrust(pending) == false)
        #expect(shell.folderTrust === question)
        shell.answerFolderTrust(question, trust: true)
        question.answer(false)
        #expect(await answer.value == true)
    }
}
#endif
