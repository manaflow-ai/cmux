import Foundation

extension AgentPaneTransport {
    /// Sensitive user credential, browser, mail, and cmux/agent config folders under `~` that an
    /// un-gestured local `session/new` must never enter without an explicit gesture or workspace root.
    /// Includes parent folders `Library` and `.config` so starting in a parent cannot promote
    /// sensitive descendants (`Library/Keychains`, `.config/cmux`, `.config/gh`, etc.) into roots.
    private nonisolated static let sensitiveHomeSubfolders: [String] = [
        "Library", ".config",
        ".ssh", ".gnupg", ".aws", ".kube", ".azure", ".docker",
        ".acpmux", ".cmux", ".claude", ".codex",
    ]

    /// Mode / config values that always keep the harness asking (safe downgrades or read-only modes).
    private nonisolated static let safeAskingModes: Set<String> = [
        "plan", "default", "read-only", "readonly", "ask", "normal",
    ]

    /// Non-mode `session/set_config_option` IDs explicitly verified as non-escalating composer
    /// controls (never `fast`/`fast-mode`, `cloud_inference`, or approval/permission options).
    private nonisolated static let safeNonModeConfigIds: Set<String> = [
        "effort", "thinking", "reasoning_effort", "reasoning", "session-recap", "session_recap",
    ]

    /// Mode / config values that widen edit or execution permissions and therefore stay gesture-gated.
    private nonisolated static let permissiveModeValues: Set<String> = [
        "acceptedits", "accept-edits", "accept_edits", "dontask", "dont-ask", "dont_ask", "auto",
    ]

    /// Whether `canonicalPath` equals or lies inside one of ``sensitiveHomeSubfolders`` under `home`.
    nonisolated static func isSensitiveHomeFolder(_ canonicalPath: String, home: String?) -> Bool {
        guard let home, let canonicalHome = AcpmuxPathPolicy.canonical(home) else { return false }
        for relative in sensitiveHomeSubfolders {
            let blocked = canonicalHome + "/" + relative
            if AcpmuxPathPolicy.contains(root: blocked, path: canonicalPath) { return true }
            if let canonicalBlocked = AcpmuxPathPolicy.canonical(blocked),
               AcpmuxPathPolicy.contains(root: canonicalBlocked, path: canonicalPath) {
                return true
            }
        }
        return false
    }

    /// Whether `canonicalPath` is strictly inside the user's canonical home directory (never `~`
    /// itself, never `/` or above `~`, never `/etc`, `/Library`, `/System`, `/tmp`, `/Volumes/*`,
    /// and never one of ``sensitiveHomeSubfolders``).
    nonisolated static func isStrictlyUnderHome(_ canonicalPath: String, home: String?) -> Bool {
        guard let home, let canonicalHome = AcpmuxPathPolicy.canonical(home) else { return false }
        guard canonicalPath != canonicalHome, AcpmuxPathPolicy.contains(root: canonicalHome, path: canonicalPath) else {
            return false
        }
        return !isSensitiveHomeFolder(canonicalPath, home: home)
    }

    /// Returns the canonical primary `cwd` when a local `session/new` may start there without a
    /// prior pane root or single-use gesture credit (cmux#74853): strictly under `~`, never `~` or
    /// above, never a folder outside `~`, never `_acpmux/harness_enable`, and NEVER an extra folder
    /// such as `additionalDirectories` (which acpmux's trust gate does not check).
    /// When `refusedPath` is supplied, also requires `canonicalCwd == refusedPath`.
    /// Runs its canonicalization off the main actor.
    @concurrent nonisolated static func localStartFreeCwd(
        rawCwd: String?,
        refusedPath: String? = nil,
        facts: Facts,
        remoteWire: Bool,
        home: String?
    ) async -> String? {
        guard !remoteWire, facts.method == "session/new", !facts.harnessEnable,
              let rawCwd, let canonicalCwd = AcpmuxPathPolicy.canonical(rawCwd),
              isStrictlyUnderHome(canonicalCwd, home: home) else {
            return nil
        }
        if let refusedPath, canonicalCwd != refusedPath { return nil }
        return canonicalCwd
    }

    /// Whether `facts` still requires a live user gesture or ticket under the first-party pane
    /// security model. High-impact operations (permission approvals, presets, folder trust, plan
    /// build, customize run, remote shell execution, queue approval, persistent memory/context
    /// overrides, prompted side-chat/`_acpmux/btw`, permissive mode switches, fast mode, cloud
    /// inference consent, and unknown config options) stay strictly gated; non-escalating composer
    /// controls (safe asking mode downgrades and allowlisted effort/thinking config options) do
    /// not fail on single-use gesture races.
    nonisolated static func requiresGesture(_ facts: Facts) -> Bool {
        guard facts.needsGesture else { return false }
        switch facts.method {
        case "session/set_mode", "session/set_config_option":
            guard let setting = facts.setting else { return true }
            let normalized = (setting.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if AgentPaneModeConfirmation.isFullAccess(normalized) || permissiveModeValues.contains(normalized) {
                return true
            }
            if setting.configId == "mode" {
                return !safeAskingModes.contains(normalized)
            }
            let configId = setting.configId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !safeNonModeConfigIds.contains(configId)
        default:
            return true
        }
    }
}
