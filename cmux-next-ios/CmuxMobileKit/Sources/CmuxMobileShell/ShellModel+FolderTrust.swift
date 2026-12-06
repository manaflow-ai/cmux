#if os(iOS)
import CmuxMobileAgentChat
import CmuxMobileModel
import SwiftUI
import UIKit

/// The Mac's folder trust question for a chat start it refused (``FolderTrustAsk``: New Task, New
/// Agent Chat With…, a new chat tab on an older Mac), asked here as the Mac's pane asks it: "Trust
/// this folder?", or for a folder the person marked Don't Trust the Mac's receipt, each with Trust
/// Folder and Not Now (T45, Aziz: "Everything should be allowed by default").
@MainActor
final class PendingFolderTrust {
    let ask: FolderTrustAsk
    let macName: String
    /// The starts waiting on the answer.
    private var waiters: [CheckedContinuation<Bool, Never>] = []
    private(set) var answered: Bool?

    init(ask: FolderTrustAsk, macName: String) {
        self.ask = ask
        self.macName = macName
    }

    /// Never left unanswered: a question dropped without one is Not Now, so no start waits forever.
    isolated deinit {
        for waiter in waiters { waiter.resume(returning: false) }
    }

    var title: String { ask.marked ? AgentStartCopy.markedTitle(ask.folderName) : AgentStartCopy.trustTitle }
    /// The folder and its Mac, then what Trust Folder allows.
    var message: String { "\(ask.folder) (\(macName))\n\n\(ask.marked ? AgentStartCopy.markedBody : AgentStartCopy.trustBody)" }

    func wait(_ continuation: CheckedContinuation<Bool, Never>) {
        if let answered { continuation.resume(returning: answered) } else { waiters.append(continuation) }
    }

    /// The person's answer, for every start waiting on it; only the first one counts.
    func answer(_ trust: Bool) {
        guard answered == nil else { return }
        answered = trust
        let all = waiters
        waiters = []
        for waiter in all { waiter.resume(returning: trust) }
    }
}

extension ShellModel {
    /// Asks the person `ask`; true for Trust Folder. One question shows at a time: another one
    /// waits its turn, and the starts for a question already asked wait on its answer.
    func askFolderTrust(_ ask: FolderTrustAsk) async -> Bool {
        let asked = ([folderTrust].compactMap(\.self) + folderTrustQueue)
            .first { $0.ask.macID == ask.macID && $0.ask.folder == ask.folder }
        let pending = asked ?? PendingFolderTrust(
            ask: ask, macName: store.teams.flatMap(\.macs).first { $0.id == ask.macID }?.name ?? "Mac")
        return await withCheckedContinuation { continuation in
            pending.wait(continuation)
            guard asked == nil else { return }
            if folderTrust == nil { folderTrust = pending } else { folderTrustQueue.append(pending) }
        }
    }

    /// The answer to `pending`, Trust Folder or Not Now; the question goes, and the next one shows
    /// once it has (a fresh alert, never the old one's content changed in place).
    func answerFolderTrust(_ pending: PendingFolderTrust, trust: Bool) {
        pending.answer(trust)
        folderTrustQueue.removeAll { $0 === pending }
        guard folderTrust === pending else { return }
        folderTrust = nil
        guard !folderTrustQueue.isEmpty else { return }
        Task { @MainActor [weak self] in
            guard let self, self.folderTrust == nil, !self.folderTrustQueue.isEmpty else { return }
            self.folderTrust = self.folderTrustQueue.removeFirst()
        }
    }
}

/// Shows the shell's folder trust question.
struct FolderTrustAlert: ViewModifier {
    let shell: ShellModel
    @State private var host = FolderTrustWindow()

    func body(content: Content) -> some View {
        content
            .background(SceneReader { host.scene = $0 })
            .onChange(of: shell.folderTrust.map { ObjectIdentifier($0) }, initial: true) { _, _ in host.update(shell) }
    }
}

/// The question's own window, above the app's (as the app lock's is): a sheet or cover of the app,
/// one still closing too (New Task's after Start), can't keep the alert from showing, so the
/// person always gets the question and the start always gets its answer.
@MainActor
final class FolderTrustWindow {
    weak var scene: UIWindowScene?
    private var window: UIWindow?

    func update(_ shell: ShellModel) {
        guard let pending = shell.folderTrust else {
            hide()
            return
        }
        guard let scene else {
            // Nowhere to ask: Not Now, and the refusal shows.
            shell.answerFolderTrust(pending, trust: false)
            return
        }
        // A fresh window for each question: its alert is presented as the window appears.
        hide()
        let window = make(scene, shell)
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

    private func appWindow(_ scene: UIWindowScene) -> UIWindow? {
        scene.windows.first { $0 !== window && $0.windowLevel == .normal && !$0.isHidden }
    }

    private func hide() {
        guard let window else { return }
        // The keyboard goes back only if the question had it (never taken from the app lock).
        let hadKeyboard = window.isKeyWindow
        window.isHidden = true
        self.window = nil
        if hadKeyboard, let scene { ShellKeyWindow.next(in: scene.windows, leaving: window)?.makeKey() }
    }

    private func make(_ scene: UIWindowScene, _ shell: ShellModel) -> UIWindow {
        let window = UIWindow(windowScene: scene)
        // Above the app's window and its presentations, below the app lock's (.alert + 1).
        window.windowLevel = .alert
        window.backgroundColor = .clear
        let host = UIHostingController(rootView: FolderTrustQuestion(shell: shell))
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

/// The alert itself, in ``FolderTrustWindow``.
private struct FolderTrustQuestion: View {
    let shell: ShellModel

    var body: some View {
        Color.clear
            .ignoresSafeArea()
            .alert(shell.folderTrust?.title ?? AgentStartCopy.trustTitle, isPresented: Binding(
                get: { shell.folderTrust != nil },
                set: { shown in
                    guard !shown, let pending = shell.folderTrust else { return }
                    // A button's own answer runs first; Not Now is for an alert closed any other way.
                    Task { @MainActor in shell.answerFolderTrust(pending, trust: false) }
                }
            ), presenting: shell.folderTrust) { pending in
                Button(AgentStartCopy.trustFolder) { shell.answerFolderTrust(pending, trust: true) }
                    .accessibilityIdentifier("folderTrust.trust")
                Button(AgentStartCopy.notNow, role: .cancel) { shell.answerFolderTrust(pending, trust: false) }
                    .accessibilityIdentifier("folderTrust.notNow")
            } message: { pending in
                Text(pending.message)
            }
    }
}
#endif
