import Carbon.HIToolbox
import CmuxNextCompat
import CmuxNextSettings
import CmuxNextWakeups
import CoreGraphics
import Foundation

/// Trigger resolution, non-sensitive app shortcut config parsing, and reliable HID event synthesis
/// for ``AgentPaneDictationHandoff``.
extension AgentPaneDictationHandoff {
    /// How cmux triggers a third-party dictation app.
    enum Trigger: Equatable, Sendable {
        /// Open an app URL scheme without activating/stealing focus from cmux (e.g. `superwhisper://record`).
        case url(URL)
        /// Standard modifier + key chord (e.g. `opt+space`, `fn+space`, `ctrl+shift+d`).
        case chord(keyCode: CGKeyCode, modifiers: AgentPaneDictationShortcut.Modifiers)
        /// Single momentary bare modifier tap (e.g. `fn`, `right_option`, `right_command`).
        case bareModifier(keyCode: CGKeyCode, flag: CGEventFlags)
        /// Double-tap momentary modifier (e.g. Claude's `double-tap-option`, ChatGPT's `DoubleOption`).
        case doubleTapModifier(keyCode: CGKeyCode, flag: CGEventFlags)
        /// Single latching Caps Lock transition (e.g. Claude's `capslock` dictation mode).
        case capsLockToggle
        /// Double Caps Lock transition (ON then OFF within 600ms; Claude's `double-tap-capslock`).
        case capsLockDoubleTap
    }

    /// Resolution outcome for an app's trigger.
    enum TriggerResolution: Equatable, Sendable {
        case trigger(Trigger)
        case badShortcut
        case notConfigured
    }

    /// Maximum size read from third-party shortcut JSON configs (5 MiB).
    nonisolated static let maxConfigBytes = 5 * 1024 * 1024

    /// IOKit device-dependent left/right modifier masks (so `CGEventTap` monitors that distinguish
    /// `RightOption` from `LeftOption` recognize synthesized bare-modifier triggers).
    nonisolated static let leftControlDeviceMask: UInt64 = 0x0000_0001
    nonisolated static let leftShiftDeviceMask: UInt64 = 0x0000_0002
    nonisolated static let leftCommandDeviceMask: UInt64 = 0x0000_0008
    nonisolated static let rightCommandDeviceMask: UInt64 = 0x0000_0010
    nonisolated static let leftOptionDeviceMask: UInt64 = 0x0000_0020
    nonisolated static let rightOptionDeviceMask: UInt64 = 0x0000_0040
    nonisolated static let rightControlDeviceMask: UInt64 = 0x0000_2000

    /// Reads a local regular config file off the main actor using the checked blocking seam,
    /// bounded to ``maxConfigBytes``.
    @concurrent
    static func readConfigOffMain(_ url: URL) async -> Data? {
        guard let values = try? url.blockingResourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true,
              let size = values.fileSize,
              size <= maxConfigBytes else { return nil }
        return try? Data(blockingContentsOf: url)
    }

    /// One-shot pacing delay tracked by ``DemandTimer`` (never an untracked sleep or poll), with
    /// explicit lifetime pinning so the timer is never deallocated before firing.
    @MainActor
    static func paceWithDemandTimer(_ duration: Duration) async {
        let timer = DemandTimer(owner: "agent-pane.dictation-handoff")
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            timer.schedule(after: duration, reason: "dictation-handoff-pace") {
                done.resume()
            }
        }
        withExtendedLifetime(timer) {}
    }

    /// Resolves how to trigger `app`, honoring `agentPane.dictationShortcut` first, then each app's
    /// native URL scheme or configured shortcut, then its real macOS default.
    @MainActor
    func resolveTrigger(for app: App, bundleId: String, customShortcut: String) async -> TriggerResolution {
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
            guard bundleId == "com.openai.codex" else {
                return .trigger(.chord(keyCode: CGKeyCode(kVK_Space), modifiers: .option))
            }
            return await Self.resolveChatGPTTrigger(
                home: homeDirectory(),
                environment: environment(),
                readConfigFile: readConfigFile,
            )
        case .claude:
            return await Self.resolveClaudeTrigger(
                home: homeDirectory(),
                readConfigFile: readConfigFile,
            )
        case .wisprFlow, .gemini:
            guard let chord = AgentPaneDictationShortcut(app.shortcut),
                  let keyCode = Self.keyCode(chord.key) else { return .badShortcut }
            return .trigger(.chord(keyCode: keyCode, modifiers: chord.modifiers))
        case .cmux, .macos:
            return .badShortcut
        }
    }

    /// Reads and parses ChatGPT's non-sensitive shortcut config completely off the main actor
    /// (`keybindings.json`, then `globalDictationToggleHotkey` in `.codex-global-state.json`):
    /// prefers single-tap Global Dictation (which pastes straight into cmux; push-to-talk
    /// `globalDictationHold` is skipped because a one-shot click cannot hold a key), then Quick
    /// Chat (`openAvatarOverlay`), then ChatGPT's default `opt+space`.
    @concurrent
    static func resolveChatGPTTrigger(
        home: URL,
        environment: [String: String],
        readConfigFile: @Sendable (URL) async -> Data?,
    ) async -> TriggerResolution {
        let codexHome: URL = {
            if let env = environment["CODEX_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines), !env.isEmpty {
                return URL(fileURLWithPath: env, isDirectory: true)
            }
            return home.appendingPathComponent(".codex", isDirectory: true)
        }()
        var avatarBinding: (present: Bool, key: String?) = (false, nil)
        let keybindingsURL = codexHome.appendingPathComponent("keybindings.json", isDirectory: false)
        if let data = await readConfigFile(keybindingsURL),
           let entries = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] {
            var singleTap: String?
            var legacyToggle: String?
            for entry in entries {
                guard let command = entry["command"] as? String else { continue }
                let key = entry["key"] as? String
                switch command {
                case "globalDictationSingleTap": singleTap = key
                case "globalDictationToggle": legacyToggle = key
                case "openAvatarOverlay": avatarBinding = (true, key)
                default: break
                }
            }
            for candidate in [singleTap, legacyToggle].compactMap({ $0 }) {
                if let trigger = Self.parseExternalShortcut(candidate) { return .trigger(trigger) }
            }
        }
        let globalStateURL = codexHome.appendingPathComponent(".codex-global-state.json", isDirectory: false)
        if let data = await readConfigFile(globalStateURL),
           let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let candidate = root["globalDictationToggleHotkey"] as? String,
           let trigger = Self.parseExternalShortcut(candidate) {
            return .trigger(trigger)
        }
        if avatarBinding.present {
            guard let key = avatarBinding.key, !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .notConfigured
            }
            guard let trigger = Self.parseExternalShortcut(key) else { return .badShortcut }
            return .trigger(trigger)
        }
        return .trigger(.chord(keyCode: CGKeyCode(kVK_Space), modifiers: .option))
    }

    /// Reads and parses Claude Desktop's non-sensitive shortcut preferences completely off the main
    /// actor (`preferences.quickEntryDictationShortcut` and `preferences.quickEntryShortcut` in
    /// `~/Library/Application Support/Claude/config.json`): prefers Quick Entry Voice Dictation
    /// when enabled, else Quick Entry (built-in default: double-tap Option).
    @concurrent
    static func resolveClaudeTrigger(
        home: URL,
        readConfigFile: @Sendable (URL) async -> Data?,
    ) async -> TriggerResolution {
        let configURL = home
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("Claude", isDirectory: true)
            .appendingPathComponent("config.json", isDirectory: false)
        guard let data = await readConfigFile(configURL),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let prefs = root["preferences"] as? [String: Any] else {
            return .trigger(.doubleTapModifier(
                keyCode: CGKeyCode(kVK_Option),
                flag: Self.flagWithDeviceMask(.maskAlternate, Self.leftOptionDeviceMask),
            ))
        }
        if let voice = prefs["quickEntryDictationShortcut"] {
            if case .trigger(let trigger) = Self.parseClaudePreference(voice) {
                return .trigger(trigger)
            }
        }
        if let quickEntry = prefs["quickEntryShortcut"] {
            switch Self.parseClaudePreference(quickEntry) {
            case .trigger(let trigger): return .trigger(trigger)
            case .disabled: return .notConfigured
            case .invalid: return .badShortcut
            }
        }
        return .trigger(.doubleTapModifier(
            keyCode: CGKeyCode(kVK_Option),
            flag: Self.flagWithDeviceMask(.maskAlternate, Self.leftOptionDeviceMask),
        ))
    }

    private enum ClaudePrefOutcome {
        case trigger(Trigger)
        case disabled
        case invalid
    }

    nonisolated private static func parseClaudePreference(_ value: Any) -> ClaudePrefOutcome {
        if let text = value as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            switch trimmed.lowercased() {
            case "off", "": return .disabled
            case "capslock": return .trigger(.capsLockToggle)
            case "double-tap-capslock": return .trigger(.capsLockDoubleTap)
            case "double-tap-option":
                return .trigger(.doubleTapModifier(
                    keyCode: CGKeyCode(kVK_Option),
                    flag: flagWithDeviceMask(.maskAlternate, leftOptionDeviceMask),
                ))
            default:
                return parseExternalShortcut(trimmed).map { .trigger($0) } ?? .invalid
            }
        }
        if let dict = value as? [String: Any], let accelerator = dict["accelerator"] as? String {
            let trimmed = accelerator.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return .disabled }
            return parseExternalShortcut(trimmed).map { .trigger($0) } ?? .invalid
        }
        return .invalid
    }

    nonisolated static func flagWithDeviceMask(_ mask: CGEventFlags, _ deviceBit: UInt64) -> CGEventFlags {
        CGEventFlags(rawValue: mask.rawValue | deviceBit)
    }

    /// Parses shortcuts written by third-party desktop apps (Electron accelerators such as
    /// `Alt+Space`, `CmdOrCtrl+Shift+D`, `Control+Shift+D`, `Globe+Space`, plus macOS bare/double
    /// modifiers such as `Fn`, `RightOption`, `DoubleOption`, `DoubleCommand`, `CapsLock`).
    nonisolated static func parseExternalShortcut(_ raw: String) -> Trigger? {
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
            return .bareModifier(keyCode: CGKeyCode(kVK_Option), flag: flagWithDeviceMask(.maskAlternate, leftOptionDeviceMask))
        case "rightoption", "rightalt":
            return .bareModifier(keyCode: CGKeyCode(kVK_RightOption), flag: flagWithDeviceMask(.maskAlternate, rightOptionDeviceMask))
        case "command", "cmd", "leftcommand", "leftcmd":
            return .bareModifier(keyCode: CGKeyCode(kVK_Command), flag: flagWithDeviceMask(.maskCommand, leftCommandDeviceMask))
        case "rightcommand", "rightcmd":
            return .bareModifier(keyCode: CGKeyCode(kVK_RightCommand), flag: flagWithDeviceMask(.maskCommand, rightCommandDeviceMask))
        case "control", "ctrl", "leftcontrol", "leftctrl":
            return .bareModifier(keyCode: CGKeyCode(kVK_Control), flag: flagWithDeviceMask(.maskControl, leftControlDeviceMask))
        case "rightcontrol", "rightctrl":
            return .bareModifier(keyCode: CGKeyCode(kVK_RightControl), flag: flagWithDeviceMask(.maskControl, rightControlDeviceMask))
        case "capslock":
            return .capsLockToggle
        case "doubleoption", "doubletapoption", "doublealt":
            return .doubleTapModifier(keyCode: CGKeyCode(kVK_Option), flag: flagWithDeviceMask(.maskAlternate, leftOptionDeviceMask))
        case "doublecommand", "doubletapcommand", "doublecmd":
            return .doubleTapModifier(keyCode: CGKeyCode(kVK_Command), flag: flagWithDeviceMask(.maskCommand, leftCommandDeviceMask))
        case "doublecapslock", "doubletapcapslock":
            return .capsLockDoubleTap
        default:
            break
        }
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

    nonisolated static func flags(_ modifiers: AgentPaneDictationShortcut.Modifiers) -> CGEventFlags {
        var flags = CGEventFlags()
        if modifiers.contains(.command) { flags.insert(.maskCommand) }
        if modifiers.contains(.control) { flags.insert(.maskControl) }
        if modifiers.contains(.option) { flags.insert(.maskAlternate) }
        if modifiers.contains(.shift) { flags.insert(.maskShift) }
        if modifiers.contains(.function) { flags.insert(.maskSecondaryFn) }
        return flags
    }
}
