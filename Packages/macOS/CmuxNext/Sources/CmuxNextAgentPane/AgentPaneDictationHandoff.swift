import AppKit
import CmuxNextCompat
import CmuxNextDictation
import CmuxNextSettings

/// The composer's mic when `agentPane.dictationSource` names an app the person already dictates
/// with (design/composer-dictation.md): the mic triggers that app's dictation instead of starting
/// cmux's own dictation, and macOS Dictation starts in the composer. The page never names the keys:
/// it says only `dictation.handoff`, and the host resolves the app's own trigger (URL scheme or
/// configured shortcut, overridden by `agentPane.dictationShortcut`), so page script cannot type
/// into another app.
///
/// Leo, 2026-11-07: "you can optionally have it be like, oh, you use Claude's thing, or ChatGPT's
/// thing ... Or, like, maybe you can map the button to that thing, perhaps?"
struct AgentPaneDictationHandoff {
    /// One app the mic can hand off to.
    struct App: Equatable {
        let source: AgentPaneDictationSource
        /// The app's bundle ids, the current one first (ChatGPT's unified app, then ChatGPT Classic).
        let bundleIds: [String]
        /// The chord the app listens for by default when no native trigger or app config applies;
        /// `agentPane.dictationShortcut` replaces all defaults.
        let shortcut: String
    }

    /// Mutable per-pane handoff state shared across struct copies on `@MainActor`.
    @MainActor final class State {
        /// Prevents overlapping HID sequences if the user double-clicks while launching or pacing.
        var inFlight = false
        /// Timestamp of the person's real native context-menu pick of a `dictation-source-*` item,
        /// bound to the exact gesture recorded in ``AgentPaneUserGestures``.
        var menuPickUptime: TimeInterval?
    }

    /// The apps, in the order the mic's menu lists them. Bundle ids and shortcuts are verified
    /// against each app's macOS bundle and docs (design/composer-dictation.md).
    static let apps: [App] = [
        App(source: .chatgpt, bundleIds: ["com.openai.codex", "com.openai.chat"], shortcut: "opt+space"),
        App(source: .claude, bundleIds: ["com.anthropic.claudefordesktop"], shortcut: "opt+space"),
        App(source: .gemini, bundleIds: ["com.google.GeminiMacOS"], shortcut: "opt+space"),
        App(source: .wisprFlow, bundleIds: ["com.electron.wispr-flow", "com.wispr.flowapp"], shortcut: "fn+space"),
        App(source: .superwhisper, bundleIds: ["com.superduper.superwhisper", "com.superduper.superwhisper-setapp"], shortcut: "opt+space"),
    ]

    static let superwhisperRecordURLString = "superwhisper://record"
    static func app(_ source: AgentPaneDictationSource) -> App? { apps.first { $0.source == source } }

    /// Where an app is installed (tests pass their own).
    var installedURL: (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
    /// Ensures the target app is running in the background without activating or hiding visible
    /// windows. Returns `(ok: true, coldLaunch: true)` when launching a closed app took long enough
    /// to need a brief hotkey-registration settle.
    var ensureAppRunning: @MainActor (URL) async -> (ok: Bool, coldLaunch: Bool) = { appURL in
        let started = ProcessInfo.processInfo.systemUptime
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        let ok = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            _ = NSWorkspace.shared.openApplicationInBackground(at: appURL, configuration: config) { launched in
                done.resume(returning: launched)
            }
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        return (ok, elapsed >= 0.15)
    }
    /// Opens a URL scheme with `appURL` in the background without activating the target app.
    var openURLInBackground: @MainActor (URL, URL) async -> Bool = { url, appURL in
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        return await NSWorkspace.shared.openAwaitingResult([url], withApplicationAt: appURL, configuration: config)
    }
    /// Reads a non-sensitive local shortcut config file off the main actor (tests pass their own).
    var readConfigFile: @Sendable (URL) async -> Data? = { url in await Self.readConfigOffMain(url) }
    /// Home directory and environment for locating app shortcut configs (tests pass their own).
    var homeDirectory: () -> URL = { FileManager.default.homeDirectoryForCurrentUser }
    var environment: () -> [String: String] = { ProcessInfo.processInfo.environment }
    /// One-shot pacing hook backed by ``DemandTimer`` (tests override to no-op).
    var pace: @MainActor (Duration) async -> Void = { duration in await Self.paceWithDemandTimer(duration) }
    /// Whether cmux is still the active app right before synthesizing global keystrokes.
    var isAppActive: @MainActor () -> Bool = { NSApp.isActive }
    /// Focuses the chat composer before starting macOS Dictation from a context menu pick.
    var focusForSystemDictation: @MainActor () -> Void = {}
    /// Whether this app may post key events (Accessibility), asking once when it may not.
    var mayPost: () -> Bool = {
        if CGPreflightPostEventAccess() { return true }
        _ = CGRequestPostEventAccess()
        return false
    }
    /// Posts a resolved keyboard trigger with clean `.privateState` modifier `flagsChanged` framing.
    var postTrigger: @MainActor (Trigger) async -> Bool = { trigger in
        await Self.sendKeyboardTrigger(trigger) { duration in await Self.paceWithDemandTimer(duration) }
    }
    /// Ends cmux's own dictation wherever it runs (another pane's, Home's or a terminal's), keeping
    /// its words: the microphone goes to the app the mic hands off to, never to two listeners at once.
    var stopOwnDictation: () -> Void = {
        DictationMicrophone.shared.stopListening()
        DictationMicrophoneClaims.shared.yield()
    }
    /// macOS Dictation, in the composer that has the keyboard.
    var systemDictation: () -> Void = { _ = NSApp.tryToPerform(AgentPaneDictationKey.action, with: nil) }
    let state = State()

    /// Records a real person native context-menu pick of a `dictation-source-*` row alongside
    /// standard gesture credits, without granting permission-answer click authority (`lastClick`).
    @MainActor
    func recordMenuPick(in gestures: AgentPaneUserGestures) {
        gestures.record(click: false)
        state.menuPickUptime = gestures.uptime
    }

    /// Spends a fresh click on the mic or an unreplaced fresh native context-menu pick of a
    /// dictation source row for one hand-off. Any intervening typing or consumed gesture invalidates
    /// `menuPickUptime`.
    @MainActor
    func consumeHandoffGesture(in gestures: AgentPaneUserGestures) -> Bool {
        if gestures.hasFreshAnswerGesture {
            state.menuPickUptime = nil
            return gestures.consumeAnswerClick()
        }
        guard let pickedAt = state.menuPickUptime else { return false }
        state.menuPickUptime = nil
        guard gestures.isAvailable,
              gestures.uptime - pickedAt <= AgentPaneUserGestures.answerWindow,
              let age = gestures.debugState.ageSeconds,
              abs((gestures.uptime - age) - pickedAt) < 0.001 else {
            return false
        }
        return gestures.consume()
    }

    /// The bundle id and app URL of `app` this Mac has, or nil (single LaunchServices lookup).
    func installedApp(_ app: App) -> (bundleId: String, url: URL)? {
        for bundleId in app.bundleIds {
            if let url = installedURL(bundleId) { return (bundleId, url) }
        }
        return nil
    }

    /// The bundle id of `app` this Mac has, or nil.
    func installed(_ app: App) -> String? { installedApp(app)?.bundleId }

    /// `dictation.sources`: each app source this Mac has, for the mic's menu. Apps the Mac does not
    /// have are left out, so the page learns nothing about them. Whether one runs is not read: cmux
    /// never scans processes (plans/cmux-next/pty-holder.md).
    func sources() -> [[String: Any]] {
        Self.apps.compactMap { app in
            installed(app).map { ["id": app.source.rawValue, "bundleId": $0] }
        }
    }

    /// Why a hand-off did not happen.
    enum Failure: Error, Equatable {
        /// The source is cmux's own: the caller starts cmux's dictation.
        case ownDictation
        /// Automation ran it (`cmux action run`, an agent): only a person's own press types into
        /// another app.
        case notPersons
        case notInstalled
        case noAccessibility
        case badShortcut
        case notConfigured
        case postFailed
    }

    /// Sends the mic press to `setting`'s source: nil when it went, else why not.
    @MainActor
    func handOff(_ setting: AgentPaneComposerSetting) async -> Failure? {
        switch setting.dictationSource {
        case .cmux: return .ownDictation
        case .macos:
            focusForSystemDictation()
            stopOwnDictation()
            systemDictation()
            return nil
        default: break
        }
        guard !state.inFlight else { return nil }
        state.inFlight = true
        defer { state.inFlight = false }
        guard let app = Self.app(setting.dictationSource) else { return .ownDictation }
        guard let found = installedApp(app) else { return .notInstalled }
        let trigger: Trigger
        switch await resolveTrigger(for: app, bundleId: found.bundleId, customShortcut: setting.dictationShortcut) {
        case .trigger(let value): trigger = value
        case .badShortcut: return .badShortcut
        case .notConfigured: return .notConfigured
        }
        if case .url(let url) = trigger {
            stopOwnDictation()
            return await openURLInBackground(url, found.url) ? nil : .postFailed
        }
        guard mayPost() else { return .noAccessibility }
        stopOwnDictation()
        let launch = await ensureAppRunning(found.url)
        guard launch.ok else { return .postFailed }
        await pace(launch.coldLaunch ? .milliseconds(600) : .milliseconds(40))
        guard isAppActive() else { return .postFailed }
        return await postTrigger(trigger) ? nil : .postFailed
    }

    /// The page's reply to `dictation.handoff`: success, or the failure's code (the page words it).
    @MainActor
    func reply(_ setting: AgentPaneComposerSetting) async -> [String: Any] {
        guard let failure = await handOff(setting) else { return AgentPaneReply.success() }
        let code = Self.code(failure)
        return AgentPaneReply.failure(code: code, message: code)
    }

    /// The code the page words a failure by (dictationSources.ts `handoffFailure`).
    static func code(_ failure: Failure) -> String {
        switch failure {
        case .ownDictation: "dictation.own"
        case .notPersons: "dictation.person_only"
        case .notInstalled: "dictation.app_not_installed"
        case .noAccessibility: "dictation.accessibility"
        case .badShortcut: "dictation.bad_shortcut"
        case .notConfigured: "dictation.not_configured"
        case .postFailed: "dictation.post_failed"
        }
    }
}
