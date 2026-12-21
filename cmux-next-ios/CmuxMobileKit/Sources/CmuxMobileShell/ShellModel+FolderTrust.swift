#if os(iOS)
import CmuxMobileAgentChat
import CmuxMobileModel
import SwiftUI
import UIKit

/// The Mac's folder trust question for a chat start it refused (``FolderTrustAsk``: New Task, a
/// started chat's pick of another agent, a new chat tab on an older Mac), asked here as the Mac's pane asks it: "Trust
/// this folder?", or for a folder the person marked Don't Trust the Mac's receipt, each with Trust
/// Folder and Not Now (T45, Aziz: "Everything should be allowed by default"). For a user's home
/// folder "Start in this home folder?" comes first, as the Mac's pane asks before its trust
/// question: Use Home Folder shows the trust question, Don't Start is Not Now.
@MainActor
final class PendingFolderTrust {
    let ask: FolderTrustAsk
    let macName: String
    /// The starts waiting on the answer.
    private var waiters: [CheckedContinuation<FolderTrustAnswer, Never>] = []
    private(set) var answered: FolderTrustAnswer?
    /// The person chose to start in the home folder (Use Home Folder): the trust question is next.
    private(set) var homeChosen = false

    init(ask: FolderTrustAsk, macName: String) {
        self.ask = ask
        self.macName = macName
    }

    /// Never left unanswered: a question dropped without one is Not Now, so no start waits forever.
    isolated deinit {
        for waiter in waiters { waiter.resume(returning: .notNow) }
    }

    /// "Start in this home folder?" is the question up (a home folder's, before Use Home Folder).
    var asksHome: Bool { ask.home && !homeChosen }

    var title: String {
        if asksHome { return AgentStartCopy.homeFolderTitle }
        return ask.marked ? AgentStartCopy.markedTitle(ask.folderName) : AgentStartCopy.trustTitle
    }
    /// The folder and its Mac, then what starting there, or Trust Folder, allows.
    var message: String {
        let body = asksHome ? AgentStartCopy.homeBody : ask.marked ? AgentStartCopy.markedBody : AgentStartCopy.trustBody
        return "\(AgentStartCopy.folderOnMac(ask.folder, mac: macName))\n\n\(body)"
    }

    /// Use Home Folder: the trust question comes next.
    func chooseHome() {
        guard answered == nil else { return }
        homeChosen = true
    }

    func wait(_ continuation: CheckedContinuation<FolderTrustAnswer, Never>) {
        if let answered { continuation.resume(returning: answered) } else { waiters.append(continuation) }
    }

    /// The answer, for every start waiting on it; only the first one counts. Trust Folder for a home
    /// folder counts only after the person chose to start there (it records their choice).
    func answer(_ answer: FolderTrustAnswer) {
        guard answered == nil, answer != .trust || !asksHome else { return }
        answered = answer
        let all = waiters
        waiters = []
        for waiter in all { waiter.resume(returning: answer) }
    }
}

extension ShellModel {
    /// Asks the person `ask`. One question shows at a time: another one waits its turn, and the
    /// starts for a question already asked wait on its answer.
    func askFolderTrust(_ ask: FolderTrustAsk) async -> FolderTrustAnswer {
        let asked = ([folderTrust].compactMap(\.self) + folderTrustQueue)
            .first { $0.ask.macID == ask.macID && $0.ask.folder == ask.folder }
        let pending = asked ?? PendingFolderTrust(
            ask: ask, macName: store.teams.flatMap(\.macs).first { $0.id == ask.macID }?.name ?? AgentStartCopy.macFallbackName)
        return await withCheckedContinuation { continuation in
            pending.wait(continuation)
            guard asked == nil else { return }
            if folderTrust == nil { folderTrust = pending } else { folderTrustQueue.append(pending) }
        }
    }

    /// The person's answer to `pending`, Trust Folder or Not Now.
    func answerFolderTrust(_ pending: PendingFolderTrust, trust: Bool) {
        answerFolderTrust(pending, trust ? .trust : .notNow)
    }

    /// The answer to `pending`; the question goes, and the next one shows once it has (a fresh
    /// alert, never the old one's content changed in place). Trust Folder while "Start in this home
    /// folder?" is up changes nothing: the person hasn't chosen the home folder.
    func answerFolderTrust(_ pending: PendingFolderTrust, _ answer: FolderTrustAnswer) {
        if answer == .trust, pending.asksHome { return }
        pending.answer(answer)
        folderTrustQueue.removeAll { $0 === pending }
        guard folderTrust === pending else { return }
        folderTrust = nil
        guard !folderTrustQueue.isEmpty else { return }
        Task { @MainActor [weak self] in
            guard let self, self.folderTrust == nil, !self.folderTrustQueue.isEmpty else { return }
            self.folderTrust = self.folderTrustQueue.removeFirst()
        }
    }

    /// "Start in this home folder?": Use Home Folder (`start`) shows the trust question next, in a
    /// fresh alert; Don't Start is Not Now.
    func answerFolderTrustHome(_ pending: PendingFolderTrust, start: Bool) {
        guard start else {
            answerFolderTrust(pending, .notNow)
            return
        }
        guard folderTrust === pending, pending.asksHome else { return }
        pending.chooseHome()
        folderTrustStep &+= 1
    }

    /// The question up and its step, which the question's window follows.
    var folderTrustShown: FolderTrustShown {
        FolderTrustShown(question: folderTrust.map { ObjectIdentifier($0) }, step: folderTrustStep)
    }
}

/// The question up (``ShellModel/folderTrust``) and how far it went (``ShellModel/folderTrustStep``).
struct FolderTrustShown: Hashable {
    let question: ObjectIdentifier?
    let step: Int
}

/// Shows the shell's folder trust question.
struct FolderTrustAlert: ViewModifier {
    let shell: ShellModel
    @State private var host = FolderTrustWindow()

    func body(content: Content) -> some View {
        content
            .background(SceneReader { host.found($0, shell) })
            .onChange(of: shell.folderTrustShown, initial: true) { _, _ in host.update(shell) }
    }
}

/// Where the question's window goes: the shell's window scene, its windows and the one with the
/// keyboard (a stand-in in tests, which have no scene).
@MainActor
protocol FolderTrustScene: AnyObject {
    var windows: [UIWindow] { get }
    var keyWindow: UIWindow? { get }
    /// A new window in this scene, hidden.
    func makeWindow() -> UIWindow
}

extension UIWindowScene: FolderTrustScene {
    func makeWindow() -> UIWindow { UIWindow(windowScene: self) }
}

/// The question's own window, above the app's (as the app lock's is): a sheet or cover of the app,
/// one still closing too (New Task's after Start), can't keep the alert from showing, so the
/// person always gets the question and the start always gets its answer.
@MainActor
final class FolderTrustWindow {
    weak var scene: (any FolderTrustScene)?
    /// Whether the shell's view has been in a window (``found(_:_:)``). The view's first update
    /// comes before that: a question already up then waits for the scene, never "not asked" at
    /// once (T45 review of #75803 at f0457a8a).
    private var placed = false
    private var window: UIWindow?
    /// The question ``window`` shows, and its step (``ShellModel/folderTrustStep``).
    private weak var showing: PendingFolderTrust?
    private var showingStep = 0

    /// The shell's view is in a window of `scene` (``SceneReader``): a question that waited for it
    /// shows now; one already showing stays as it is.
    func found(_ scene: any FolderTrustScene, _ shell: ShellModel) {
        self.scene = scene
        placed = true
        if shell.folderTrust != nil { update(shell) }
    }

    func update(_ shell: ShellModel) {
        guard let pending = shell.folderTrust else {
            hide()
            return
        }
        // Showing already: kept as it is, whichever came first, the view's window or its first
        // update. A second window would close the first one's alert, which answers it Not Now.
        // A question moved on to its next step (Use Home Folder) shows it in a fresh window.
        if showing === pending, showingStep == shell.folderTrustStep, window != nil { return }
        guard let scene else {
            // Not in a window yet: the question shows once it is (``found(_:_:)``).
            guard placed else { return }
            // Its scene went, nowhere to ask: the start's refusal says why it didn't happen, never
            // "when it asks".
            shell.answerFolderTrust(pending, .notAsked)
            return
        }
        // A fresh window for each question and step: its alert is presented as the window appears.
        hide()
        let window = make(scene, shell)
        showing = pending
        showingStep = shell.folderTrustStep
        // The app's own look (its Appearance setting and tint), not the system's.
        if let app = appWindow(scene) {
            window.overrideUserInterfaceStyle = app.overrideUserInterfaceStyle
            window.tintColor = app.tintColor
        }
        window.isHidden = false
        // Locked: the app lock's window keeps the keyboard (a hardware keyboard's Return or Escape
        // never reaches the question under it); the question gets it when the lock goes.
        if ShellKeyWindow.mayTake(at: window.windowLevel, from: scene.keyWindow) { window.makeKey() }
    }

    private func appWindow(_ scene: any FolderTrustScene) -> UIWindow? {
        scene.windows.first { $0 !== window && $0.windowLevel == .normal && !$0.isHidden }
    }

    private func hide() {
        guard let window else { return }
        // The keyboard goes back only if the question had it (never taken from the app lock).
        let hadKeyboard = window.isKeyWindow
        window.isHidden = true
        self.window = nil
        showing = nil
        if hadKeyboard, let scene { ShellKeyWindow.next(in: scene.windows, leaving: window)?.makeKey() }
    }

    private func make(_ scene: any FolderTrustScene, _ shell: ShellModel) -> UIWindow {
        let window = scene.makeWindow()
        // Above the app's window and its presentations, below the app lock's (.alert + 1).
        window.windowLevel = .alert
        window.backgroundColor = .clear
        let host = UIHostingController(rootView: FolderTrustQuestion(shell: shell, step: shell.folderTrustStep))
        host.view.backgroundColor = .clear
        window.rootViewController = host
        self.window = window
        return window
    }
}

/// Which of the shell's own windows holds the keyboard (a hardware keyboard's Return and Escape go
/// to the key window): the app's (`.normal`), the folder trust question's (`.alert`) and the app
/// lock's (`.alert + 1`).
@MainActor
enum ShellKeyWindow {
    /// Whether a window at `level` may take the keyboard from `key`, the scene's key window now:
    /// never from a window above it (the app lock, locked), which keeps it until it goes.
    static func mayTake(at level: UIWindow.Level, from key: UIWindow?) -> Bool {
        guard let key, !key.isHidden else { return true }
        return key.windowLevel <= level
    }

    /// The window that gets the keyboard when `leaving` goes: the highest still showing of the
    /// app's and the question's, never a system window (the keyboard's own).
    static func next(in windows: [UIWindow], leaving: UIWindow) -> UIWindow? {
        windows.filter { $0 !== leaving && !$0.isHidden && ($0.windowLevel == .normal || $0.windowLevel == .alert) }
            .max { $0.windowLevel < $1.windowLevel }
    }
}

/// The alert itself, in ``FolderTrustWindow``: one step of the question up (`step`,
/// ``ShellModel/folderTrustStep``), "Start in this home folder?" or the trust question.
private struct FolderTrustQuestion: View {
    let shell: ShellModel
    let step: Int
    /// The question this alert was made for: a later one up meanwhile is never answered by this
    /// alert closing.
    let question: ObjectIdentifier?

    init(shell: ShellModel, step: Int) {
        self.shell = shell
        self.step = step
        question = shell.folderTrust.map { ObjectIdentifier($0) }
    }

    /// This alert's question and step are still the ones up: Use Home Folder moved it on to a
    /// fresh one, and a question answered meanwhile lets the next one show in its own.
    private var current: Bool { shell.folderTrustShown == FolderTrustShown(question: question, step: step) && question != nil }

    var body: some View {
        Color.clear
            .ignoresSafeArea()
            .alert(shell.folderTrust?.title ?? AgentStartCopy.trustTitle, isPresented: Binding(
                get: { current },
                set: { shown in
                    guard !shown, current, let pending = shell.folderTrust else { return }
                    // A button's own answer runs first; Not Now is for an alert closed any other
                    // way, never for one Use Home Folder closed to show the trust question.
                    Task { @MainActor in
                        guard current else { return }
                        shell.answerFolderTrust(pending, trust: false)
                    }
                }
            ), presenting: shell.folderTrust) { pending in
                if pending.asksHome {
                    Button(AgentStartCopy.useHome) { shell.answerFolderTrustHome(pending, start: true) }
                        .accessibilityIdentifier("folderTrust.useHome")
                    Button(AgentStartCopy.dontStart, role: .cancel) { shell.answerFolderTrustHome(pending, start: false) }
                        .accessibilityIdentifier("folderTrust.dontStart")
                } else {
                    Button(AgentStartCopy.trustFolder) { shell.answerFolderTrust(pending, trust: true) }
                        .accessibilityIdentifier("folderTrust.trust")
                    Button(AgentStartCopy.notNow, role: .cancel) { shell.answerFolderTrust(pending, trust: false) }
                        .accessibilityIdentifier("folderTrust.notNow")
                }
            } message: { pending in
                Text(pending.message)
            }
    }
}
#endif
