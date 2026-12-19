import AppKit
import Carbon.HIToolbox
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

    /// How cmux triggers a third-party dictation app.
    enum Trigger: Equatable, Sendable {
        /// Open an app URL scheme without activating/stealing focus from cmux (e.g. `superwhisper://record`).
        case url(URL)
        /// Standard modifier + key chord (e.g. `opt+space`, `fn+space`, `ctrl+shift+d`).
        case chord(keyCode: CGKeyCode, modifiers: AgentPaneDictationShortcut.Modifiers)
        /// Single bare modifier tap (e.g. `fn`, `right_option`, `capslock`).
        case bareModifier(keyCode: CGKeyCode, flag: CGEventFlags)
        /// Double-tap modifier (e.g. Claude's `double-tap-option`, `double-tap-capslock`, ChatGPT's `DoubleOption`).
        case doubleTapModifier(keyCode: CGKeyCode, flag: CGEventFlags)
    }

    /// Resolution outcome for an app's trigger.
    enum TriggerResolution: Equatable, Sendable {
        case trigger(Trigger)
        case badShortcut
        case notConfigured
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
    /// Whether an app with `bundleId` is currently running (checked only on explicit user handoff,
    /// never during `dictation.sources` discovery).
    var isRunning: (String) -> Bool = { !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty }
    /// Launches an installed app in the background without stealing focus from cmux.
    var launchInBackground: @MainActor (URL) async -> Bool = { url in
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.hides = true
        return (try? await NSWorkspace.shared.openApplication(at: url, configuration: config)) != nil
    }
    /// Opens a URL scheme in the background without activating the target app (e.g. `superwhisper://record`).
    var openURLInBackground: @MainActor (URL) async -> Bool = { url in
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        return (try? await NSWorkspace.shared.open(url, configuration: config)) != nil
    }
    /// Reads a non-sensitive local shortcut config file (tests pass their own).
    var readConfigFile: (URL) -> Data? = { try? Data(contentsOf: $0) }
    /// Home directory and environment for locating app shortcut configs (tests pass their own).
    var homeDirectory: () -> URL = { FileManager.default.homeDirectoryForCurrentUser }
    var environment: () -> [String: String] = { ProcessInfo.processInfo.environment }
    /// Async sleep hook (tests override to no-op for instant deterministic execution).
    var sleep: @Sendable (Duration) async -> Void = { duration in try? await Task.sleep(for: duration) }
    /// Whether this app may post key events (Accessibility), asking once when it may not.
    var mayPost: () -> Bool = {
        if CGPreflightPostEventAccess() { return true }
        _ = CGRequestPostEventAccess()
        return false
    }
    /// Posts a resolved keyboard trigger (chord, bare modifier, or double-tap modifier) with clean
    /// `.privateState` modifier `flagsChanged` framing and dwell timing so both Carbon
    /// `RegisterEventHotKey` (Electron `globalShortcut`) and `CGEventTap` / `NSEvent` monitors receive it.
    var postTrigger: @MainActor (Trigger) async -> Bool = { trigger in
        await Self.sendKeyboardTrigger(trigger) { duration in try? await Task.sleep(for: duration) }
    }
    /// Ends cmux's own dictation wherever it runs (another pane's, Home's or a terminal's), keeping
    /// its words: the microphone goes to the app the mic hands off to, never to two listeners at once.
    var stopOwnDictation: () -> Void = {
        DictationMicrophone.shared.stopListening()
        DictationMicrophoneClaims.shared.yield()
    }
    /// macOS Dictation, in the composer that has the keyboard.
    var systemDictation: () -> Void = { _ = NSApp.tryToPerform(AgentPaneDictationKey.action, with: nil) }

    /// The bundle id of `app` this Mac has, or nil.
    func installed(_ app: App) -> String? { app.bundleIds.first { installedURL($0) != nil } }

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
            stopOwnDictation()
            systemDictation()
            return nil
        default: break
        }
        guard let app = Self.app(setting.dictationSource) else { return .ownDictation }
        guard let bundleId = installed(app), let appURL = installedURL(bundleId) else { return .notInstalled }
        let resolved = resolveTrigger(for: app, customShortcut: setting.dictationShortcut)
        let trigger: Trigger
        switch resolved {
        case .trigger(let value): trigger = value
        case .badShortcut: return .badShortcut
        case .notConfigured: return .notConfigured
        }
        if case .url(let url) = trigger {
            stopOwnDictation()
            return await openURLInBackground(url) ? nil : .postFailed
        }
        guard mayPost() else { return .noAccessibility }
        stopOwnDictation()
        if !isRunning(bundleId) {
            guard await launchInBackground(appURL) else { return .postFailed }
            // Wait briefly for the launched app to finish registering its global hotkey listener.
            for _ in 0..<10 {
                await sleep(.milliseconds(150))
                if isRunning(bundleId) { break }
            }
            await sleep(.milliseconds(600))
        } else {
            // Let the click or native context menu dismissal finish before synthesizing keys.
            await sleep(.milliseconds(40))
        }
        return await postTrigger(trigger) ? nil : .postFailed
    }

    /// Resolves how to trigger `app`, honoring `agentPane.dictationShortcut` first, then each app's
    /// native URL scheme or configured shortcut, then its real macOS default.
    func resolveTrigger(for app: App, customShortcut: String) -> TriggerResolution {
        if !customShortcut.isEmpty {
            guard let chord = AgentPaneDictationShortcut(customShortcut),
                  let keyCode = Self.keyCode(chord.key) else { return .badShortcut }
            return .trigger(.chord(keyCode: keyCode, modifiers: chord.modifiers))
        }
        switch app.source {
        case .superwhisper:
            guard let url = URL(string: Self.superwhisperRecordURLString) else { return .badShortcut }
            return .trigger(.url(url))
        case .chatgpt:
            return resolveChatGPTTrigger()
        case .claude:
            return resolveClaudeTrigger()
        case .wisprFlow, .gemini:
            guard let chord = AgentPaneDictationShortcut(app.shortcut),
                  let keyCode = Self.keyCode(chord.key) else { return .badShortcut }
            return .trigger(.chord(keyCode: keyCode, modifiers: chord.modifiers))
        case .cmux, .macos:
            return .badShortcut
        }
    }

    /// Reads ChatGPT's non-sensitive shortcut config (`keybindings.json`, then `.codex-global-state.json`
    /// for `globalDictation*` keys only): prefers Global Dictation (which pastes straight into cmux),
    /// then Quick Chat (`openAvatarOverlay`), then ChatGPT's default `opt+space`.
    private func resolveChatGPTTrigger() -> TriggerResolution {
        let codexHome: URL = {
            if let env = environment()["CODEX_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines), !env.isEmpty {
                return URL(fileURLWithPath: env)
            }
            return homeDirectory().appendingPathComponent(".codex", isDirectory: true)
        }()
        var avatarBinding: (present: Bool, key: String?) = (false, nil)
        if let data = readConfigFile(codexHome.appendingPathComponent("keybindings.json")),
           let entries = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] {
            var singleTap: String?
            var legacyToggle: String?
            var hold: String?
            for entry in entries {
                guard let command = entry["command"] as? String else { continue }
                let key = entry["key"] as? String
                switch command {
                case "globalDictationSingleTap": singleTap = key
                case "globalDictationToggle": legacyToggle = key
                case "globalDictationHold": hold = key
                case "openAvatarOverlay": avatarBinding = (true, key)
                default: break
                }
            }
            for candidate in [singleTap, legacyToggle, hold].compactMap({ $0 }) {
                if let trigger = Self.parseExternalShortcut(candidate) { return .trigger(trigger) }
            }
        }
        if let data = readConfigFile(codexHome.appendingPathComponent(".codex-global-state.json")),
           let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            for key in ["globalDictationToggleHotkey", "globalDictationHotkey"] {
                if let candidate = root[key] as? String {
                    // ChatGPT ignores legacy "Fn" in globalState unless explicitly bound in keybindings.json.
                    if key == "globalDictationHotkey" && candidate.lowercased() == "fn" { continue }
                    if let trigger = Self.parseExternalShortcut(candidate) {
                        return .trigger(trigger)
                    }
                }
            }
        }
        if avatarBinding.present {
            guard let key = avatarBinding.key, !key.isEmpty else { return .notConfigured }
            if let trigger = Self.parseExternalShortcut(key) { return .trigger(trigger) }
        }
        return .trigger(.chord(keyCode: CGKeyCode(kVK_Space), modifiers: .option))
    }

    /// Reads Claude Desktop's non-sensitive shortcut preferences (`preferences.quickEntryDictationShortcut`
    /// and `preferences.quickEntryShortcut` in `~/Library/Application Support/Claude/config.json`):
    /// prefers Quick Entry Voice Dictation when enabled, else Quick Entry (built-in default: double-tap Option).
    private func resolveClaudeTrigger() -> TriggerResolution {
        let configURL = homeDirectory()
            .appendingPathComponent("Library/Application Support/Claude/config.json")
        guard let data = readConfigFile(configURL),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let prefs = root["preferences"] as? [String: Any] else {
            return .trigger(.doubleTapModifier(keyCode: CGKeyCode(kVK_Option), flag: .maskAlternate))
        }
        if let voice = prefs["quickEntryDictationShortcut"] {
            if let trigger = Self.parseClaudePreference(voice) { return .trigger(trigger) }
        }
        if let quickEntry = prefs["quickEntryShortcut"] {
            if let text = quickEntry as? String, text.lowercased() == "off" {
                return .notConfigured
            }
            if let trigger = Self.parseClaudePreference(quickEntry) { return .trigger(trigger) }
        }
        return .trigger(.doubleTapModifier(keyCode: CGKeyCode(kVK_Option), flag: .maskAlternate))
    }

    private static func parseClaudePreference(_ value: Any) -> Trigger? {
        if let text = value as? String {
            switch text.lowercased() {
            case "off", "": return nil
            case "capslock": return .bareModifier(keyCode: CGKeyCode(kVK_CapsLock), flag: .maskAlphaShift)
            case "double-tap-capslock": return .doubleTapModifier(keyCode: CGKeyCode(kVK_CapsLock), flag: .maskAlphaShift)
            case "double-tap-option": return .doubleTapModifier(keyCode: CGKeyCode(kVK_Option), flag: .maskAlternate)
            default: return parseExternalShortcut(text)
            }
        }
        if let dict = value as? [String: Any], let accelerator = dict["accelerator"] as? String {
            return parseExternalShortcut(accelerator)
        }
        return nil
    }

    /// Parses shortcuts written by third-party desktop apps (Electron accelerators such as
    /// `Alt+Space`, `CmdOrCtrl+Shift+D`, `Control+Shift+D`, plus macOS bare/double modifiers such
    /// as `Fn`, `RightOption`, `DoubleOption`, `DoubleCommand`, `CapsLock`).
    static func parseExternalShortcut(_ raw: String) -> Trigger? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let compact = trimmed.lowercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
        switch compact {
        case "fn", "globe", "function":
            return .bareModifier(keyCode: CGKeyCode(kVK_Function), flag: .maskSecondaryFn)
        case "option", "alt", "leftoption", "leftalt":
            return .bareModifier(keyCode: CGKeyCode(kVK_Option), flag: .maskAlternate)
        case "rightoption", "rightalt":
            return .bareModifier(keyCode: CGKeyCode(kVK_RightOption), flag: .maskAlternate)
        case "command", "cmd", "leftcommand", "leftcmd":
            return .bareModifier(keyCode: CGKeyCode(kVK_Command), flag: .maskCommand)
        case "rightcommand", "rightcmd":
            return .bareModifier(keyCode: CGKeyCode(kVK_RightCommand), flag: .maskCommand)
        case "control", "ctrl", "leftcontrol", "leftctrl":
            return .bareModifier(keyCode: CGKeyCode(kVK_Control), flag: .maskControl)
        case "rightcontrol", "rightctrl":
            return .bareModifier(keyCode: CGKeyCode(kVK_RightControl), flag: .maskControl)
        case "capslock":
            return .bareModifier(keyCode: CGKeyCode(kVK_CapsLock), flag: .maskAlphaShift)
        case "doubleoption", "doubletapoption", "doublealt":
            return .doubleTapModifier(keyCode: CGKeyCode(kVK_Option), flag: .maskAlternate)
        case "doublecommand", "doubletapcommand", "doublecmd":
            return .doubleTapModifier(keyCode: CGKeyCode(kVK_Command), flag: .maskCommand)
        case "doublecapslock", "doubletapcapslock":
            return .doubleTapModifier(keyCode: CGKeyCode(kVK_CapsLock), flag: .maskAlphaShift)
        default:
            break
        }
        // Normalize Electron accelerator aliases (`CommandOrControl`, `CmdOrCtrl`, `Super`, `Meta`)
        // into `AgentPaneDictationShortcut` tokens.
        let normalizedParts = trimmed
            .split(separator: "+", omittingEmptySubsequences: false)
            .map { token -> String in
                switch token.trimmingCharacters(in: .whitespaces).lowercased() {
                case "commandorcontrol", "cmdorctrl", "super", "meta": return "cmd"
                case "return", "enter": return "return"
                default: return token.trimmingCharacters(in: .whitespaces).lowercased()
                }
            }
        let normalized = normalizedParts.joined(separator: "+")
        guard let chord = AgentPaneDictationShortcut(normalized),
              let keyCode = Self.keyCode(chord.key) else { return nil }
        return .chord(keyCode: keyCode, modifiers: chord.modifiers)
    }

    static func flags(_ modifiers: AgentPaneDictationShortcut.Modifiers) -> CGEventFlags {
        var flags = CGEventFlags()
        if modifiers.contains(.command) { flags.insert(.maskCommand) }
        if modifiers.contains(.control) { flags.insert(.maskControl) }
        if modifiers.contains(.option) { flags.insert(.maskAlternate) }
        if modifiers.contains(.shift) { flags.insert(.maskShift) }
        if modifiers.contains(.function) { flags.insert(.maskSecondaryFn) }
        return flags
    }

    /// Synthesizes a keyboard trigger at `.cghidEventTap` using an isolated `.privateState` source
    /// and explicit `flagsChanged` framing so Carbon hotkeys and `CGEventTap` monitors both fire.
    static func sendKeyboardTrigger(
        _ trigger: Trigger,
        sleep: @Sendable (Duration) async -> Void,
    ) async -> Bool {
        let source = CGEventSource(stateID: .privateState)
        switch trigger {
        case .url:
            return false
        case .chord(let keyCode, let modifiers):
            let modSequence: [(AgentPaneDictationShortcut.Modifiers, CGKeyCode, CGEventFlags)] = [
                (.command, CGKeyCode(kVK_Command), .maskCommand),
                (.control, CGKeyCode(kVK_Control), .maskControl),
                (.option, CGKeyCode(kVK_Option), .maskAlternate),
                (.shift, CGKeyCode(kVK_Shift), .maskShift),
                (.function, CGKeyCode(kVK_Function), .maskSecondaryFn),
            ].filter { modifiers.contains($0.0) }
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
                return false
            }
            var held = CGEventFlags()
            for (_, modKey, flag) in modSequence {
                held.insert(flag)
                if let modDown = CGEvent(keyboardEventSource: source, virtualKey: modKey, keyDown: true) {
                    modDown.type = .flagsChanged
                    modDown.flags = held
                    modDown.post(tap: .cghidEventTap)
                }
            }
            await sleep(.milliseconds(15))
            down.flags = held
            up.flags = held
            down.post(tap: .cghidEventTap)
            await sleep(.milliseconds(25))
            up.post(tap: .cghidEventTap)
            await sleep(.milliseconds(10))
            for (_, modKey, flag) in modSequence.reversed() {
                held.remove(flag)
                if let modUp = CGEvent(keyboardEventSource: source, virtualKey: modKey, keyDown: false) {
                    modUp.type = .flagsChanged
                    modUp.flags = held
                    modUp.post(tap: .cghidEventTap)
                }
            }
            return true
        case .bareModifier(let keyCode, let flag):
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
                return false
            }
            down.type = .flagsChanged
            down.flags = flag
            up.type = .flagsChanged
            up.flags = []
            down.post(tap: .cghidEventTap)
            await sleep(.milliseconds(30))
            up.post(tap: .cghidEventTap)
            return true
        case .doubleTapModifier(let keyCode, let flag):
            for tap in 0..<2 {
                guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
                      let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
                    return false
                }
                down.type = .flagsChanged
                down.flags = flag
                up.type = .flagsChanged
                up.flags = []
                down.post(tap: .cghidEventTap)
                await sleep(.milliseconds(25))
                up.post(tap: .cghidEventTap)
                if tap == 0 { await sleep(.milliseconds(65)) }
            }
            return true
        }
    }

    /// The virtual key of a key name ``AgentPaneDictationShortcut`` accepts (ANSI positions).
    static func keyCode(_ key: String) -> CGKeyCode? {
        let named: [String: Int] = [
            "space": kVK_Space, "return": kVK_Return, "tab": kVK_Tab,
            "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E, "f": kVK_ANSI_F,
            "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L,
            "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R,
            "s": kVK_ANSI_S, "t": kVK_ANSI_T, "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
            "y": kVK_ANSI_Y, "z": kVK_ANSI_Z,
            "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4,
            "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
            "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4, "f5": kVK_F5, "f6": kVK_F6, "f7": kVK_F7,
            "f8": kVK_F8, "f9": kVK_F9, "f10": kVK_F10, "f11": kVK_F11, "f12": kVK_F12, "f13": kVK_F13,
            "f14": kVK_F14, "f15": kVK_F15, "f16": kVK_F16, "f17": kVK_F17, "f18": kVK_F18, "f19": kVK_F19,
        ]
        return named[key].map { CGKeyCode($0) }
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
