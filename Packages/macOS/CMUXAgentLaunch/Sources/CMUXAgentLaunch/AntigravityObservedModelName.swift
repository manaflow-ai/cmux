import Foundation

/// Re-applies the hook-observed Antigravity model to a rebuilt resume argv.
///
/// Antigravity keeps the selected model in one global setting
/// (`~/.gemini/antigravity-cli/settings.json`), not per conversation, so
/// launch-argument preservation alone cannot recover the model a tab was
/// actually using: every restored conversation falls back to the single global
/// default. cmux observes the live model from Antigravity hook payloads
/// (`modelName`); the restore builders feed the last-known value back as
/// `--model <model>` so each resumed conversation keeps its own model.
/// https://github.com/manaflow-ai/cmux/issues/69923
extension AgentResumeArgv {
    /// Returns `argv` with `--model <observedModelName>` inserted directly after
    /// the `--conversation <id>` pair when the rebuilt argv does not already
    /// carry an explicit `--model`. A model preserved from the original launch
    /// always wins, so the two are never emitted together.
    ///
    /// The observed value is persisted on disk and rendered into a shell
    /// command, so empty values, control characters, and over-long names are
    /// ignored rather than emitted.
    public static func antigravityArgvApplyingObservedModelName(
        _ argv: [String]?,
        observedModelName: String?
    ) -> [String]? {
        guard let argv else { return nil }
        guard let model = restorableObservedModelName(observedModelName) else {
            return argv
        }
        let tail = Array(argv.dropFirst())
        guard tail.first == "--conversation",
              !AgentLaunchSanitizer.antigravityLaunchHasOption("--model", args: tail) else {
            return argv
        }
        return Array(argv.prefix(3)) + ["--model", model] + Array(argv.dropFirst(3))
    }

    /// Normalizes a hook-observed model name for re-emission, or `nil` when the
    /// value cannot be a real model name.
    static func restorableObservedModelName(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed.utf8.count <= 128,
              trimmed.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
            return nil
        }
        return trimmed
    }
}

extension AgentLaunchSanitizer {
    /// Whether `option` appears as a real option token in an antigravity argv.
    ///
    /// Mirror of ``claudeLaunchHasOption(_:args:)`` with the antigravity policy's
    /// option widths, so a flag-shaped value inside another option's value
    /// (e.g. `--prompt "--model"`) is never promoted to an option.
    static func antigravityLaunchHasOption(_ option: String, args: [String]) -> Bool {
        let policy = antigravityPolicy
        var index = 0
        while index < args.count {
            let arg = args[index]
            if arg == "--" { return false }
            if !arg.hasPrefix("-") || arg == "-" {
                index += 1
                continue
            }
            if arg == option || arg.hasPrefix(option + "=") { return true }
            index += max(optionWidth(args, index: index, policy: policy), 1)
        }
        return false
    }
}
