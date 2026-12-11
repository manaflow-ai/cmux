public import CmuxNextActions
public import CmuxNextDaemon
import CmuxNextWindowRules
import Foundation

/// `space.setDefaults` arguments: `cwd` (an absolute directory; on this Mac `~` and `~user` are
/// expanded here) and `env` (a JSON object of strings). A named argument replaces its field and an
/// empty one clears it; a field the run does not name keeps the space's value. The rule is Rust's
/// (cmux-window-rules `workspaces::defaults_patch`), which also refuses a value that is not text
/// or a relative `cwd`. Set Space Folder… takes its `folder` by the same rule.
public enum RoomDefaultsArguments {
    /// Whether the run names `cwd` or `env`, even empty.
    public static func names(_ invocation: ActionInvocation) -> Bool {
        invocation["cwd"] != nil || invocation["env"] != nil
    }

    /// The fields a run names, parsed: nil leaves a field as the space has it. Nonisolated: the
    /// defaults run applies it off the main actor, to the defaults the daemon holds.
    public nonisolated struct Patch: Sendable, Equatable {
        /// `.some(nil)` clears the directory.
        public var cwd: String??
        public var env: [String: String]?

        /// Clear Space Terminal Defaults…: both fields cleared.
        public static let clear = Patch(cwd: .some(nil), env: [:])

        /// `current` with the named fields replaced.
        public func applied(to current: ProfileDefaults?) -> ProfileDefaults {
            var defaults = current ?? ProfileDefaults()
            if let cwd { defaults.cwd = cwd }
            if let env { defaults.env = env }
            return defaults
        }
    }

    /// The run's named fields; throws on a value that is not text or a relative `cwd`. `onThisMac`
    /// false: the space runs on another computer, so `~` is that computer's and is never expanded
    /// with this Mac's home; the folder must be a full path there.
    public static func patch(_ invocation: ActionInvocation, onThisMac: Bool = true) throws -> Patch {
        try patch(cwd: invocation["cwd"].map { $0.stringValue }, env: invocation["env"].map { $0.stringValue }, onThisMac: onThisMac)
    }

    /// Set Space Folder…'s `folder`: only the directory, the environment as the space has it.
    public static func folder(_ invocation: ActionInvocation, onThisMac: Bool) throws -> Patch {
        try patch(cwd: invocation["folder"].map { $0.stringValue }, env: nil, onThisMac: onThisMac)
    }

    private static func patch(cwd text: String??, env: String??, onThisMac: Bool) throws -> Patch {
        let trimmed = text.map { $0.map { $0.trimmingCharacters(in: .whitespaces) } }
        if !onThisMac, case .some(.some(let path)) = trimmed, !path.isEmpty, !path.hasPrefix("/") {
            throw ActionFailure.invalidTarget(RefusalStrings.spaceFolderMustBeFullPath)
        }
        // Expanding `~` and `~user` is a lookup of the user's home: Foundation's, as before.
        let cwd = onThisMac ? trimmed.map { $0.map { ($0 as NSString).expandingTildeInPath } } : trimmed
        switch WindowRules().spaceDefaults(cwd: cwd, env: env) {
        case .success(let patch)?:
            let cwd: String?? = switch patch.cwd {
            case nil: nil
            case .clear?: .some(nil)
            case .set(let path)?: .some(path)
            }
            return Patch(cwd: cwd, env: patch.env)
        case .failure(.defaultsMustBeText)?, nil: throw ActionFailure.invalidTarget(RefusalStrings.spaceDefaultsMustBeText)
        case .failure(.cwdMustBeAbsolute)?: throw ActionFailure.invalidTarget(RefusalStrings.spaceCwdMustBeAbsolute)
        case .failure(.envMustBeObject)?: throw ActionFailure.invalidTarget(RefusalStrings.spaceEnvMustBeObject)
        }
    }
}
