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
    func asking(_ shell: ShellModel, _ ask: FolderTrustAsk) -> Task<FolderTrustAnswer?, Never> {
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
    let home = FolderTrustAsk(macID: "mac-studio", folder: "/Users/me", agent: "Claude Code", marked: false, home: true)

    /// The shell asks every start's trust question; Trust Folder answers yes and the alert goes.
    @Test func trustFolderAnswersTheStart() async throws {
        let shell = makeShell()
        let answer = asking(shell, marked)
        let question = try await shown(shell, marked)
        #expect(question.title == AgentStartCopy.markedTitle("app"))
        #expect(question.message == AgentStartCopy.folderOnMac("/Users/me/app", mac: "Aziz's Mac Studio") + "\n\n"
                    + AgentStartCopy.markedBody, "the folder and its Mac in the person's language")
        #expect(shell.terminalTabs.shellCovered, "a terminal under the alert gives up the keyboard")
        shell.answerFolderTrust(question, trust: true)
        #expect(await answer.value == .trust)
        #expect(shell.folderTrust == nil)
    }

    /// A Mac the phone doesn't know by name is still named, in the person's language.
    @Test func aMacWithoutANameIsNamedInThePersonsLanguage() async throws {
        let shell = makeShell()
        let unknown = FolderTrustAsk(macID: "not-in-the-store", folder: "/Users/me/web", agent: "Codex", marked: false)
        let answer = asking(shell, unknown)
        let question = try await shown(shell, unknown)
        #expect(question.message.hasPrefix(AgentStartCopy.folderOnMac("/Users/me/web", mac: AgentStartCopy.macFallbackName)))
        shell.answerFolderTrust(question, trust: false)
        #expect(await answer.value == .notNow)
    }

    /// A folder nobody answered for: "Trust this folder?"; Not Now answers no.
    @Test func notNowAnswersNo() async throws {
        let shell = makeShell()
        let answer = asking(shell, pending)
        let question = try await shown(shell, pending)
        #expect(question.title == AgentStartCopy.trustTitle)
        #expect(question.message.contains(AgentStartCopy.trustBody))
        shell.answerFolderTrust(question, trust: false)
        #expect(await answer.value == .notNow)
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
        #expect(await first.value == .trust)
        #expect(await second.value == .trust)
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
        #expect(await first.value == .trust)
        let next = try await shown(shell, pending)
        shell.answerFolderTrust(next, trust: false)
        #expect(await second.value == .notNow)
        #expect(shell.folderTrust == nil && shell.folderTrustQueue.isEmpty)
    }

    /// Review of #75803: a question dropped or replaced without an answer is Not Now; the start
    /// waiting on it goes on (its refusal shows) instead of waiting forever.
    @Test func aQuestionDroppedOrReplacedIsNotNow() async throws {
        let shell = makeShell()
        let dropped = asking(shell, marked)
        _ = try await shown(shell, marked)
        shell.folderTrust = nil
        #expect(await dropped.value == .notNow)

        let replaced = asking(shell, pending)
        _ = try await shown(shell, pending)
        shell.folderTrust = PendingFolderTrust(ask: marked, macName: "Mac")
        #expect(await replaced.value == .notNow)
    }

    /// No window to ask in (the shell's scene went): answered at once, never a wait, as not asked.
    /// Review of #75803 at bb223349: it was Not Now, and the start's refusal said "Choose Trust
    /// Folder when it asks" about a question that never showed (``FolderTrustAskTests``).
    @Test func withNowhereToAskTheStartHearsItWasNotAsked() async throws {
        let shell = makeShell()
        let host = FolderTrustWindow()
        do {
            // The shell's view was in this scene, which then went (the host holds it weakly).
            let scene = StandInScene(locked: false)
            host.found(scene, shell)
        }
        #expect(host.scene == nil)
        let answer = asking(shell, pending)
        _ = try await shown(shell, pending)
        host.update(shell)
        #expect(await answer.value == .notAsked)
        #expect(shell.folderTrust == nil)
    }

    /// Review of #75803 at f0457a8a: a question already up when the shell's view appears (its
    /// first update comes before it is in a window) waits for the view's scene and shows there,
    /// never answered "not asked" at once; the start gets the person's own answer.
    @Test func aQuestionUpBeforeTheViewHasItsSceneWaitsForIt() async throws {
        let shell = makeShell()
        let host = FolderTrustWindow()
        let asked = asking(shell, pending)
        let question = try await shown(shell, pending)
        host.update(shell)
        for _ in 0..<200 { await Task.yield() }
        #expect(question.answered == nil, "not answered before the view had its scene")
        #expect(shell.folderTrust === question)
        let scene = StandInScene(locked: false)
        host.found(scene, shell)
        let window = try #require(scene.made.first, "it shows once the view is in its scene")
        #expect(!window.isHidden && window.windowLevel == .alert)
        host.found(scene, shell)
        #expect(scene.made.count == 1, "the view moving again keeps the question as it shows")
        shell.answerFolderTrust(question, .trust)
        host.update(shell)
        #expect(window.isHidden)
        #expect(await asked.value == .trust)
        withExtendedLifetime(scene) {}
    }

    /// Review of #75803 at 498ba4fc: the view can be in its window before its first update (the
    /// shell rebuilt inside a window that is up): the question it showed then stays as it is
    /// through that update. A second window for it would close the first one's alert, and that
    /// alert's dismissal answers it Not Now.
    @Test func aQuestionShownAsTheViewLandsStaysThroughItsFirstUpdate() async throws {
        let shell = makeShell()
        let host = FolderTrustWindow()
        let asked = asking(shell, pending)
        let question = try await shown(shell, pending)
        let scene = StandInScene(locked: false)
        host.found(scene, shell)
        let window = try #require(scene.made.first, "it shows as the view lands")
        host.update(shell)
        #expect(scene.made.count == 1, "no second window for the same question")
        #expect(!window.isHidden)
        #expect(question.answered == nil)
        shell.answerFolderTrust(question, .trust)
        host.update(shell)
        #expect(window.isHidden)
        #expect(await asked.value == .trust)
        withExtendedLifetime(scene) {}
    }

    /// Review of #75803 at fe8c383a: a home folder's question is the Mac's pane's: "Start in this
    /// home folder?" first, with Use Home Folder and Don't Start. Trust Folder counts only after
    /// Use Home Folder, which shows the trust question in a fresh window (closing the first one's
    /// alert answers nothing); its Trust Folder answers yes. Before, the phone refused the home
    /// folder with no question.
    @Test func aHomeFolderAsksToStartThereFirst() async throws {
        let shell = makeShell()
        let host = FolderTrustWindow()
        let scene = StandInScene(locked: false)
        host.found(scene, shell)
        let answer = asking(shell, home)
        let question = try await shown(shell, home)
        host.update(shell)
        #expect(question.asksHome)
        #expect(question.title == AgentStartCopy.homeFolderTitle)
        #expect(question.message.contains("/Users/me (Aziz's Mac Studio)") && question.message.contains(AgentStartCopy.homeBody))
        let first = try #require(scene.made.first, "the home question shows in its own window")
        shell.answerFolderTrust(question, .trust)
        #expect(question.answered == nil && shell.folderTrust === question, "no Trust Folder before the person chose the home folder")
        shell.answerFolderTrustHome(question, start: true)
        #expect(!question.asksHome && question.answered == nil)
        #expect(question.title == AgentStartCopy.trustTitle)
        #expect(question.message.contains(AgentStartCopy.trustBody))
        host.update(shell)
        #expect(scene.made.count == 2, "the trust question shows in a fresh window")
        #expect(first.isHidden && !scene.made[1].isHidden)
        for _ in 0..<200 { await Task.yield() }
        #expect(question.answered == nil, "the home question's alert closing answered nothing")
        host.update(shell)
        #expect(scene.made.count == 2, "the trust question stays as it shows")
        shell.answerFolderTrust(question, .trust)
        #expect(await answer.value == .trust)
        host.update(shell)
        #expect(scene.made[1].isHidden)
        withExtendedLifetime(scene) {}
    }

    /// Don't Start on "Start in this home folder?" is Not Now: the start's refusal shows, nothing
    /// is recorded.
    @Test func dontStartIsNotNow() async throws {
        let shell = makeShell()
        let answer = asking(shell, home)
        let question = try await shown(shell, home)
        shell.answerFolderTrustHome(question, start: false)
        #expect(await answer.value == .notNow)
        #expect(shell.folderTrust == nil)
        // Use Home Folder after the question went changes nothing.
        shell.answerFolderTrustHome(question, start: true)
        #expect(question.asksHome && question.answered == .notNow)
    }

    /// Only the first answer counts.
    @Test func onlyTheFirstAnswerCounts() async throws {
        let question = PendingFolderTrust(ask: pending, macName: "Mac")
        question.answer(.trust)
        question.answer(.notNow)
        #expect(await withCheckedContinuation { question.wait($0) } == .trust)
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

    /// A window that counts each time it is made the key window (a test has no scene to give it
    /// the keyboard in, so only the count).
    final class KeyWindowProbe: UIWindow {
        var madeKey = 0
        override func makeKey() { madeKey += 1 }
    }

    /// The shell's scene as the question's window sees it: the app's window, the app lock's
    /// (`.alert + 1`, the key window while locked) and the windows the question made.
    @MainActor final class StandInScene: FolderTrustScene {
        let app = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let lock = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        var made: [KeyWindowProbe] = []

        init(locked: Bool) {
            app.isHidden = false
            lock.windowLevel = .alert + 1
            lock.isHidden = !locked
        }

        var windows: [UIWindow] { [app, lock] + made }
        var keyWindow: UIWindow? { lock.isHidden ? app : lock }
        func makeWindow() -> UIWindow {
            let window = KeyWindowProbe(frame: app.frame)
            made.append(window)
            return window
        }
    }

    /// A question shown through its own window (``FolderTrustWindow/update(_:)``) in `scene`, then
    /// answered `answer`: how many times its window was made the key window while it showed, and
    /// the answer the start got.
    func showAndAnswer(in scene: StandInScene, _ answer: FolderTrustAnswer) async throws -> (madeKey: Int, answer: FolderTrustAnswer?) {
        let shell = makeShell()
        let host = FolderTrustWindow()
        host.scene = scene
        let asked = asking(shell, pending)
        let question = try await shown(shell, pending)
        host.update(shell)
        let window = try #require(scene.made.first, "the question shows in its own window")
        #expect(!window.isHidden && window.windowLevel == .alert)
        let madeKey = window.madeKey
        shell.answerFolderTrust(question, answer)
        host.update(shell)
        #expect(window.isHidden, "answered: its window goes")
        return (madeKey, await asked.value)
    }

    /// Review of #75803 at bb223349: the question's own window, shown while the app lock's window
    /// holds the keyboard, never takes it (a hardware keyboard's Return or Escape would answer the
    /// question hidden under the lock); over the app's own window it takes it.
    @Test func theQuestionsWindowLeavesTheKeyboardWithTheAppLock() async throws {
        let lockedScene = StandInScene(locked: true)
        let locked = try await showAndAnswer(in: lockedScene, .notNow)
        #expect(locked.madeKey == 0, "locked: the app lock's window keeps the keyboard")
        #expect(locked.answer == .notNow)
        let openScene = StandInScene(locked: false)
        let open = try await showAndAnswer(in: openScene, .trust)
        #expect(open.madeKey == 1, "over the app's own window the question takes the keyboard")
        #expect(open.answer == .trust)
        withExtendedLifetime((lockedScene, openScene)) {}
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
