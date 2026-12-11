#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import Darwin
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
///
/// `screen` also builds one workspace screen the same way (`start(screen:)`): what a first open
/// still paid after `page` was the screen around the chat page, its tabs and bars, and most of
/// that was the Swift runtime finding each of its view types' conformances for the first time
/// (244 of 388 samples of a 486 ms frame, the stall stacks 2026-12-11), which only building the
/// views does. Its main-thread steps wait for rest (`atRest`): the Workspaces list has shown its
/// rows and the main thread has been idle, so none runs during launch, a scroll or its coasting.
public enum ChatOpenWarmUp {
    public enum Mode: String, Sendable { case off, symbols, types, page, screen }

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
    /// `screen` makes the workspace screen to build off screen (`screen` mode), from the module that has it.
    @MainActor
    public static func start(more: @escaping @Sendable () -> Int = { 0 }, screen: (@MainActor () -> UIViewController)? = nil,
                             place: (@MainActor () -> Place)? = nil) {
        guard mode != .off, !started else { return }
        started = true
        makeScreen = screen
        currentPlace = place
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
                if ChatWarmTypes.isDeep { report["deepTypes"] = Double(ChatWarmTypes.count) }
                switch mode {
                case .page: pageWhenIdle(turns: false)
                case .screen:
                    let steps: [Step] = [.page(turns: false), .page(turns: true), .screen]
                    atRest(screenTwice ? steps + [Step.screen] : steps)
                default: isDone = true
                }
            }
        }
    }

    /// Makes `type`'s body type: its metadata, the metadata of every type inside it, and the
    /// conformances those ask for. The runtime keeps each for the life of the process, so the
    /// main thread's first use finds them. Safe on any thread; nothing of the view runs.
    public static func touch<V: View>(_ type: V.Type) -> Int {
        // `devswitch.chat.openWarmTypes` `deep`: every type inside it too, and what SwiftUI asks of each.
        if ChatWarmTypes.isDeep, ChatWarmTypes.walk(V.self) < 0 { return 0 }
        // The value is used, so the lookup is not dropped as dead code.
        return ObjectIdentifier(V.Body.self).hashValue == 0 ? 0 : 1
    }

    /// What is on screen when a main-thread step could run (`start(place:)`, from the shell).
    public enum Place: Sendable {
        /// The Workspaces list: the launch is over when its rows have shown.
        case list
        /// Another root screen (Chief, Settings): the launch is over when the shell has shown.
        case other
        /// A workspace's screen is open: nothing runs under it.
        case workspace
    }
    @MainActor private static var currentPlace: (@MainActor () -> Place)?
    /// `CMUX_MOBILE_OPEN_WARM_TWICE=1` (the open bench): the screen step runs twice, so the second
    /// says what building the screen costs once nothing is used for the first time.
    private static let screenTwice = ProcessInfo.processInfo.environment["CMUX_MOBILE_OPEN_WARM_TWICE"] == "1"

    /// The app's memory footprint (`phys_footprint`, what jetsam counts), in MB.
    public static var footprintMB: Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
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

    // MARK: `screen`: each main-thread step once the app rests

    private enum Step { case page(turns: Bool), screen }
    @MainActor private static var makeScreen: (@MainActor () -> UIViewController)?
    /// How often rest is checked, how much of that time the main thread may have used, and how
    /// many checks in a row must pass before a step runs (three quarters of a second of rest).
    private static let restCheck = 0.25, restBusy = 0.10, restChecks = 3

    /// Runs `steps` one at a time, each after the app has rested: the Workspaces list has shown
    /// its rows (the launch is over; after 10 s without one, whatever screen is up), the app is
    /// active, the run loop is in its default mode (a finger on a list, and the list coasting
    /// after it, keep it in the tracking mode), and the main thread used under a tenth of its time
    /// for `restChecks` checks in a row. A step is one turn of the run loop; the next waits for
    /// rest again. Gives up after two minutes without rest.
    @MainActor
    private static func atRest(_ steps: [Step], quiet: Int = 0, tries: Int = 0) {
        guard let step = steps.first, tries < 480 else {
            if report["footStartMB"] != nil { report["footEndMB"] = footprintMB }
            isDone = true
            return
        }
        let cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID), at = CACurrentMediaTime()
        DispatchQueue.main.asyncAfter(deadline: .now() + restCheck) {
            RunLoop.main.perform(inModes: [.default]) {
                MainActor.assumeIsolated {
                    let used = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpu) / 1e9
                    let marks = LaunchMarks.shared
                    // A chat was opened before the steps were done (a launch that restores into a
                    // chat, a fast tap): its own open made everything the steps would have, and a
                    // step now would be a stall in the chat in use.
                    if marks.has("chat_composer_ready") {
                        report["skippedSteps"] = Double(steps.count)
                        isDone = true
                        return
                    }
                    let place = currentPlace?() ?? .list
                    // Under an open workspace nothing runs; the steps wait for the list to be back.
                    if place == .workspace { return atRest(steps, quiet: 0, tries: tries + 1) }
                    // The launch is over: the list has shown its rows, or, on a root screen that is
                    // not the list (the app opens on Chief), the shell has shown. 10 s without either: whatever is up.
                    let listed = marks.has("workspaces_list_frame") || (place == .other && marks.has("shell_frame")) || tries >= 40
                    if report["gate"] == nil, listed {
                        // 1: the list's rows; 2: the shell, on another root screen; 3: the 10 s fallback.
                        var gate = 3.0
                        if marks.has("workspaces_list_frame") { gate = 1 } else if place == .other, marks.has("shell_frame") { gate = 2 }
                        report["gate"] = gate
                    }
                    let resting = listed && used < restBusy * (CACurrentMediaTime() - at)
                        && UIApplication.shared.applicationState == .active
                    let rested = resting ? quiet + 1 : 0
                    guard rested >= restChecks else { return atRest(steps, quiet: rested, tries: tries + 1) }
                    if report["footStartMB"] == nil { report["footStartMB"] = footprintMB }
                    let ran: Bool
                    switch step {
                    case .page(let turns): ran = page(turns: turns)
                    case .screen: ran = screen()
                    }
                    if ran, report["restWaitMs"] == nil {
                        report["restWaitMs"] = Date().timeIntervalSince(LaunchMarks.processStart) * 1000
                    }
                    atRest(ran ? Array(steps.dropFirst()) : steps, tries: tries + 1)
                }
            }
        }
    }

    /// One workspace screen (`makeScreen`) built and laid out off screen, as `page` does a chat
    /// page. True when there is none to build; false when the app is not active.
    @MainActor
    private static func screen() -> Bool {
        guard let makeScreen else { return true }
        guard UIApplication.shared.applicationState == .active else { return false }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) else { return false }
        let key = scene.windows.first(where: \.isKeyWindow)
        let size = key?.bounds.size ?? scene.screen.bounds.size
        guard size.width >= 1, size.height >= 1 else { return false }
        let began = CACurrentMediaTime()
        let cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let host = makeScreen()
        // The window's own insets, as the pushed screen has them: a tabs screen with no safe area
        // at all waits for its window (`devswitch.tabs.pageInsets` `placed`) and builds nothing.
        host.additionalSafeAreaInsets = key?.safeAreaInsets ?? .zero
        host.view.isUserInteractionEnabled = false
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
        let again = report["screenCpuMs"] == nil ? "" : "2"
        report["screen\(again)CpuMs"] = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpu) / 1e6
        report["screen\(again)WallMs"] = (CACurrentMediaTime() - began) * 1000
        return true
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
        // A chat face out of sight (`chatFaceHidden`): its composer is not the launch's first one (`LaunchMarks`).
        let host = UIHostingController(rootView: VStack(spacing: 0) {
            AgentChatTranscript(store: store, surface: surface)
            AgentChatBottomStack(store: store, surface: surface)
        }.environment(\.chatFaceHidden, true))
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
