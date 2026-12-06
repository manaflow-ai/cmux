#if os(iOS)
import CmuxMobileAgentChat
import CmuxMobileAuth
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileShell

/// T45 fix-forward: the Mac's folder trust question for a start it refused (New Task, New Agent
/// Chat With…, a new chat tab) is an alert over the shell, as the Mac's pane asks it: "Trust this
/// folder?", or the Mac's receipt for a folder the person marked Don't Trust, with Trust Folder
/// and Not Now. The answer goes back to every start waiting on it; a question never shown or
/// dropped is Not Now, so no start waits forever.
@MainActor @Suite(.serialized) struct FolderTrustAlertTests {
    func makeShell() -> ShellModel {
        let auth = CmuxMobileAuthModel.live(environment: ["CMUX_MOBILE_MOCK_AUTH": "1"], bundleIdentifier: "dev.cmux.mobile.tests",
                                            devTag: nil, devBuild: false)
        let defaults = UserDefaults(suiteName: "FolderTrustAlertTests-\(UUID().uuidString)")!
        return ShellModel(store: .mock(), auth: auth, settings: SettingsStore(defaults: defaults), sidebar: SidebarModel(),
                          lastOpen: LastOpenMemory(load: { nil }, save: { _ in }))
    }

    /// Asks through the creator's hook, as a refused start does; the answer comes from the task.
    func asking(_ shell: ShellModel, _ ask: FolderTrustAsk) -> Task<Bool?, Never> {
        Task { await shell.creator.askTrust?(ask) }
    }

    func shown(_ shell: ShellModel, _ ask: FolderTrustAsk) async throws -> PendingFolderTrust {
        for _ in 0..<1_000 where shell.folderTrust?.ask != ask { await Task.yield() }
        let question = try #require(shell.folderTrust)
        #expect(question.ask == ask)
        return question
    }

    let marked = FolderTrustAsk(macID: "mac-studio", folder: "/Users/me/app", agent: "Claude Code", marked: true)
    let pending = FolderTrustAsk(macID: "mac-studio", folder: "/Users/me/web", agent: "Codex", marked: false)

    /// The shell asks every start's trust question; Trust Folder answers yes and the alert goes.
    @Test func trustFolderAnswersTheStart() async throws {
        let shell = makeShell()
        let answer = asking(shell, marked)
        let question = try await shown(shell, marked)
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
        let answer = asking(shell, pending)
        let question = try await shown(shell, pending)
        #expect(question.title == AgentStartCopy.trustTitle)
        #expect(question.message.contains(AgentStartCopy.trustBody))
        shell.answerFolderTrust(question, trust: false)
        #expect(await answer.value == false)
        #expect(shell.folderTrust == nil)
    }

    /// Review of #75803: two starts for the same Mac and folder (a New Task for two agents) wait on
    /// one question, and both get its answer.
    @Test func startsForTheSameFolderWaitOnOneQuestion() async throws {
        let shell = makeShell()
        let first = asking(shell, pending)
        let question = try await shown(shell, pending)
        let second = asking(shell, FolderTrustAsk(macID: pending.macID, folder: pending.folder, agent: "Claude Code", marked: false))
        for _ in 0..<200 { await Task.yield() }
        #expect(shell.folderTrust === question)
        #expect(shell.folderTrustQueue.isEmpty, "no second question for the same folder")
        shell.answerFolderTrust(question, trust: true)
        #expect(await first.value == true)
        #expect(await second.value == true)
    }

    /// Review of #75803: another folder's question waits its turn (never an instant Not Now) and
    /// shows once the first is answered.
    @Test func anotherFolderWaitsItsTurn() async throws {
        let shell = makeShell()
        let first = asking(shell, marked)
        let question = try await shown(shell, marked)
        let second = asking(shell, pending)
        for _ in 0..<1_000 where shell.folderTrustQueue.isEmpty { await Task.yield() }
        #expect(shell.folderTrust === question)
        #expect(shell.folderTrustQueue.map(\.ask) == [pending])
        shell.answerFolderTrust(question, trust: true)
        #expect(await first.value == true)
        let next = try await shown(shell, pending)
        shell.answerFolderTrust(next, trust: false)
        #expect(await second.value == false)
        #expect(shell.folderTrust == nil && shell.folderTrustQueue.isEmpty)
    }

    /// Review of #75803: a question dropped or replaced without an answer is Not Now; the start
    /// waiting on it goes on (its refusal shows) instead of waiting forever.
    @Test func aQuestionDroppedOrReplacedIsNotNow() async throws {
        let shell = makeShell()
        let dropped = asking(shell, marked)
        _ = try await shown(shell, marked)
        shell.folderTrust = nil
        #expect(await dropped.value == false)

        let replaced = asking(shell, pending)
        _ = try await shown(shell, pending)
        shell.folderTrust = PendingFolderTrust(ask: marked, macName: "Mac")
        #expect(await replaced.value == false)
    }

    /// No window to ask in (the shell's view isn't on screen): Not Now at once, never a wait.
    @Test func withNowhereToAskTheAnswerIsNotNow() async throws {
        let shell = makeShell()
        let answer = asking(shell, pending)
        _ = try await shown(shell, pending)
        FolderTrustWindow().update(shell)
        #expect(await answer.value == false)
        #expect(shell.folderTrust == nil)
    }

    /// Only the first answer counts.
    @Test func onlyTheFirstAnswerCounts() async throws {
        let question = PendingFolderTrust(ask: pending, macName: "Mac")
        question.answer(true)
        question.answer(false)
        #expect(await withCheckedContinuation { question.wait($0) } == true)
    }

    func window(_ level: UIWindow.Level, shown: Bool = true) -> UIWindow {
        let window = UIWindow(frame: .zero)
        window.windowLevel = level
        window.isHidden = !shown
        return window
    }

    /// Review of #75803 at 9ea9e3e8: a question that comes while the app is locked never takes the
    /// keyboard from the lock's window (a hardware keyboard's Return or Escape would answer the
    /// question hidden under it); over the app's own window it takes it.
    @Test func aQuestionNeverTakesTheKeyboardFromTheAppLock() {
        let question = UIWindow.Level.alert
        #expect(!ShellKeyWindow.mayTake(at: question, from: window(.alert + 1)), "locked: the lock keeps it")
        #expect(ShellKeyWindow.mayTake(at: question, from: window(.alert + 1, shown: false)), "a lock that went")
        #expect(ShellKeyWindow.mayTake(at: question, from: window(.normal)), "the app's window")
        #expect(ShellKeyWindow.mayTake(at: question, from: window(.alert)), "the question before it")
        #expect(ShellKeyWindow.mayTake(at: question, from: nil))
    }

    /// When the lock or the question goes, the keyboard goes to the question still up, else to the
    /// app's window; never to a system window (the keyboard's own sits far above both).
    @Test func theKeyboardGoesToTheQuestionStillUpElseTheApp() {
        let app = window(.normal), question = window(.alert), lock = window(.alert + 1)
        let keyboard = window(UIWindow.Level(rawValue: 10_000_000))
        #expect(ShellKeyWindow.next(in: [app, question, lock, keyboard], leaving: lock) === question, "unlocked: the question")
        #expect(ShellKeyWindow.next(in: [app, question, lock, keyboard], leaving: question) === app, "answered: the app")
        question.isHidden = true
        #expect(ShellKeyWindow.next(in: [app, question, lock, keyboard], leaving: lock) === app, "no question: the app")
    }
}
#endif
