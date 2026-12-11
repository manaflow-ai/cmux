#if os(iOS)
import CmuxMobileModel
import QuartzCore
import SwiftUI
import UIKit

/// `devswitch.chat.openWarm`: what the app makes ready after launch so the first chat opened does
/// not pay for it on the main thread in the frame that starts the push.
///
/// Three first uses were found in that frame and the ones after it (2026-12-11, the open bench
/// and the stall recorder's stacks):
/// - each SF Symbol a row draws is looked up in the system's catalog and its document read, on
///   the main thread, when the chat's newest rows are laid out there (`ChatSymbols`);
/// - the Swift runtime makes each view type's metadata and finds its conformances the first time
///   SwiftUI builds the chat page (most of a first open's first frame on a simulator);
/// - SwiftUI's own first use of those types (its graph's attribute types, the fields it reads).
///
/// `symbols` and `types` do the first two off the main thread, at utility priority: the main
/// thread spends nothing. `page` also does the third: one empty chat page and one with a turn,
/// built and laid out in a window off every screen, on the main thread, each in its own turn of
/// the run loop's default mode (never while a finger scrolls a list, whose run loop is in the
/// tracking mode) and only with the app active. Nothing of it is drawn; no live list is touched.
/// That is main-thread time moved from the first open's tap to a moment of rest after launch,
/// not removed: `report` says how much.
public enum ChatOpenWarmUp {
    public enum Mode: String, Sendable { case off, symbols, types, page }

    /// Read once a launch: the warm-up runs once, after it.
    public static let mode = Mode(rawValue: DevSwitch.chatOpenWarm.current()) ?? .off

    /// What the warm-up did, for the open bench: counts, and milliseconds off the main thread
    /// (`symbolsMs`, `typesMs`) and on it (`pageCpuMs`, `pageMaxMs`).
    @MainActor public private(set) static var report: [String: Double] = [:]
    @MainActor private static var started = false
    /// The warm-up the switch asks for is over (at once when `off`): the open bench waits for it,
    /// so a first open is measured after the warm-up, not during it.
    @MainActor public private(set) static var isDone = mode == .off

    /// Starts the warm-up the switch asks for (nothing when `off`). `more` makes the view types
    /// of the modules over this one (the workspace page around the chat), off the main thread.
    @MainActor
    public static func start(more: @escaping @Sendable () -> Int = { 0 }) {
        guard mode != .off, !started else { return }
        started = true
        let mode = mode
        Task.detached(priority: .utility) {
            let began = CACurrentMediaTime()
            let symbols = ChatSymbolList.warm()
            let afterSymbols = CACurrentMediaTime()
            let types = mode == .symbols ? 0 : chatTypes() + more()
            let ended = CACurrentMediaTime()
            await MainActor.run {
                report["symbols"] = Double(symbols)
                report["symbolsMs"] = (afterSymbols - began) * 1000
                report["types"] = Double(types)
                report["typesMs"] = (ended - afterSymbols) * 1000
                if mode == .page { pageWhenIdle(turns: false) } else { isDone = true }
            }
        }
    }

    /// Makes `type`'s body type: its metadata, the metadata of every type inside it, and the
    /// conformances those ask for. The runtime keeps each for the life of the process, so the
    /// main thread's first use finds them. Safe on any thread; nothing of the view runs.
    public static func touch<V: View>(_ type: V.Type) -> Int {
        // The value is used, so the lookup is not dropped as dead code.
        ObjectIdentifier(V.Body.self).hashValue == 0 ? 0 : 1
    }

    /// The chat page's views and the rows a chat most often shows.
    private static func chatTypes() -> Int {
        var made = 0
        made += touch(AgentChatTranscript.self)
        made += touch(AgentChatBottomStack.self)
        made += touch(ChatComposer.self)
        made += touch(QueuedPromptsView.self)
        made += touch(AgentChatEmptyState.self)
        made += touch(AgentChatLoadingState.self)
        made += touch(AgentChatJumpButton.self)
        made += touch(AgentChatPageNotice.self)
        made += touch(ChatRowView.self)
        made += touch(MarkdownBlockRow.self)
        made += touch(StreamingMarkdown.self)
        made += touch(UserBubble.self)
        made += touch(AnswerActionRow.self)
        made += touch(ToolRowView.self)
        made += touch(ToolGroupView.self)
        made += touch(ThoughtRow.self)
        made += touch(DiffSnippet.self)
        made += touch(EditedFilesCard.self)
        made += touch(WorkedLine.self)
        made += touch(NoticeLine.self)
        made += touch(WorkingLabel.self)
        made += touch(PromptMenuButtons.self)
        made += touch(ChatPolishMenuButtons.self)
        made += touch(ChatTurnBar.self)
        made += touch(AgentParityMenuItems.self)
        return made
    }

    // MARK: The page, on the main thread at rest

    @MainActor
    private static func pageWhenIdle(turns: Bool, tries: Int = 0) {
        // The default mode only: while a finger scrolls, the run loop is in its tracking mode and this waits.
        RunLoop.main.perform(inModes: [.default]) {
            MainActor.assumeIsolated {
                if page(turns: turns) {
                    if turns { isDone = true } else { pageWhenIdle(turns: true) }
                } else if tries < 80 {
                    // The app is not active yet (the launch is still going, or it went to the back): later.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        MainActor.assumeIsolated { pageWhenIdle(turns: turns, tries: tries + 1) }
                    }
                } else {
                    isDone = true
                }
            }
        }
    }

    /// One chat page built and laid out off screen: empty with the composer's field (a chat
    /// whose history has not come), or with a turn and the composer's capsule (a chat reopened).
    /// False when the app is not active (nothing was built).
    @MainActor
    private static func page(turns: Bool) -> Bool {
        guard UIApplication.shared.applicationState == .active else { return false }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) else { return false }
        let size = scene.windows.first(where: \.isKeyWindow)?.bounds.size ?? scene.screen.bounds.size
        guard size.width >= 1, size.height >= 1 else { return false }
        let began = CACurrentMediaTime()
        let cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let summary = AgentSessionSummary(id: "open-warm-up", name: "", harness: "", agentName: "Agent", cwd: "", workspaceTitle: "",
                                          macName: "")
        let store = AgentChatStore(source: DisconnectedAgentSource(summary: summary))
        if turns {
            let now = Date()
            store.receive(.userMessage(text: "Warm-up", promptId: "open-warm-up-prompt", turnId: "open-warm-up-turn", attachments: [], at: now))
            store.receive(.turnStarted(turnId: "open-warm-up-turn", at: now))
            store.receive(.update(.agentMessageChunk(text: "Warm-up.", messageId: nil)))
            store.receive(.turnResult(turnId: "open-warm-up-turn", status: .completed, errorText: nil, at: now))
        }
        let surface = AgentChatSurface()
        let host = UIHostingController(rootView: VStack(spacing: 0) {
            AgentChatTranscript(store: store, surface: surface)
            AgentChatBottomStack(store: store, surface: surface)
        })
        host.safeAreaRegions = []
        host.view.isUserInteractionEnabled = false
        // Under every window the app shows and off every screen, shown only for this layout:
        // hidden again before the run loop's commit, so none of it is drawn.
        let window = UIWindow(windowScene: scene)
        window.windowLevel = UIWindow.Level(rawValue: -10_000)
        window.isUserInteractionEnabled = false
        window.accessibilityElementsHidden = true
        window.backgroundColor = .clear
        window.frame = CGRect(x: -size.width - 64, y: 0, width: size.width, height: size.height)
        window.rootViewController = host
        window.isHidden = false
        window.layoutIfNeeded()
        host.view.layoutIfNeeded()
        window.isHidden = true
        window.rootViewController = nil
        let spent = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpu) / 1e6
        report["pages", default: 0] += 1
        report["pageCpuMs", default: 0] += spent
        report["pageMaxMs"] = max(report["pageMaxMs"] ?? 0, spent)
        report["pageWallMs", default: 0] += (CACurrentMediaTime() - began) * 1000
        report[turns ? "pageTurnCpuMs" : "pageEmptyCpuMs"] = spent
        return true
    }
}
#endif
