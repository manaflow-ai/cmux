import Foundation

extension AgentPaneTransport {
    /// Sensitive user credential, browser, mail, and cmux/agent config folders under `~` that an
    /// un-gestured local `session/new` must never enter without an explicit gesture or workspace root.
    /// Includes parent folders `Library` and `.config` so starting in a parent cannot promote
    /// sensitive descendants (`Library/Keychains`, `.config/cmux`, `.config/gh`, etc.) into roots.
    nonisolated static let sensitiveHomeSubfolders: [String] = [
        "Library", ".config",
        ".ssh", ".gnupg", ".aws", ".kube", ".azure", ".docker",
        ".acpmux", ".cmux", ".claude", ".codex",
    ]

    /// Mode / config values that always keep the harness asking (safe downgrades or read-only modes),
    /// lowercased. Muse Code's `onRequest`, `promptUnmatched` and `denyUnmatched` ask or refuse
    /// (its `allowAll` does not, and stays gated): without them a pick of Deny unmatched hit the
    /// gesture rule and came back "Click the choice again to apply it." (cmux#83981).
    private nonisolated static let safeAskingModes: Set<String> = [
        "plan", "default", "read-only", "readonly", "ask", "normal",
        "onrequest", "promptunmatched", "denyunmatched",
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
        // Account folders, answered from memory on the main actor (#79960).
        guard let home, let canonicalHome = AcpmuxPathPolicy.stableCanonical(home) else { return false }
        for relative in sensitiveHomeSubfolders {
            let blocked = canonicalHome + "/" + relative
            if AcpmuxPathPolicy.contains(root: blocked, path: canonicalPath) { return true }
            if let canonicalBlocked = AcpmuxPathPolicy.stableCanonical(blocked),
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

    /// Scoped start-folder authorization for a single frame without widening `addedRoots`.
    nonisolated enum ExtraStartRoot: Sendable, Equatable {
        /// Canonical folder strictly under `~` (excluding sensitive home subfolders).
        case underHome(String)
        /// Broad folder above `~` (such as `/`) explicitly confirmed via "Trust folder"; matched
        /// by exact canonical equality only, never subtree `contains`.
        case confirmedExact(String)
    }

    /// Local start and composer-preflight methods allowed for canonical folders strictly under `~`
    /// without a single-use gesture credit (cmux#74853) and without widening `addedRoots`.
    private nonisolated static let localStartMethods: Set<String> = [
        "session/new", "session/fork", "_acpmux/harnesses", "_acpmux/start_mode", "_acpmux/session/auth", "_acpmux/prewarm",
    ]

    /// Returns the canonical primary `cwd` when a local `session/new` or composer preflight may
    /// target it without a prior pane root or single-use gesture credit (cmux#74853): strictly
    /// under `~`, never `~` or above, never a folder outside `~`, never `_acpmux/harness_enable`,
    /// and NEVER an extra folder such as `additionalDirectories`.
    /// When `refusedPath` is supplied, also requires `canonicalCwd == refusedPath`.
    /// Runs its canonicalization off the main actor.
    @concurrent nonisolated static func localStartFreeCwd(
        rawCwd: String?,
        refusedPath: String? = nil,
        facts: Facts,
        remoteWire: Bool,
        home: String?
    ) async -> String? {
        guard !remoteWire, let method = facts.method, localStartMethods.contains(method), !facts.harnessEnable,
              let rawCwd, let canonicalCwd = AcpmuxPathPolicy.canonical(rawCwd),
              isStrictlyUnderHome(canonicalCwd, home: home) else {
            return nil
        }
        if let refusedPath, canonicalCwd != refusedPath { return nil }
        return canonicalCwd
    }

    /// Methods that a broad folder above `~` (such as `/`) explicitly confirmed via "Trust folder"
    /// (`confirmedStartFolders`, or an already-attached pane-scoped session's own folder) may target
    /// at its exact canonical `cwd`, without widening `addedRoots` for arbitrary file-open or preview reads.
    private nonisolated static let confirmedStartMethods: Set<String> = [
        "session/new", "session/fork", "acp.trust.get", "acp.trust.set",
        "_acpmux/harnesses", "_acpmux/start_mode", "_acpmux/session/auth", "_acpmux/prewarm",
    ]

    /// Returns the canonical `cwd` when the user explicitly confirmed this broad folder (such as `/`)
    /// via the "Trust folder" prompt (`workspace.useFolder` with `confirm: true` + gesture) or when
    /// an already-attached session of this pane lives at that exact folder.
    /// On `session/new` / `session/fork`, requires no `additionalDirectories`.
    @concurrent nonisolated static func confirmedStartCwd(
        rawCwd: String?,
        refusedPath: String? = nil,
        facts: Facts,
        remoteWire: Bool,
        hasAdditionalDirectories: Bool,
        confirmedStartFolders: Set<String>
    ) async -> String? {
        guard !remoteWire, !confirmedStartFolders.isEmpty, !facts.harnessEnable,
              let method = facts.method, confirmedStartMethods.contains(method),
              (method != "session/new" && method != "session/fork") || !hasAdditionalDirectories,
              let rawCwd, let canonicalCwd = AcpmuxPathPolicy.canonical(rawCwd),
              confirmedStartFolders.contains(canonicalCwd) else {
            return nil
        }
        if let refusedPath, canonicalCwd != refusedPath { return nil }
        return canonicalCwd
    }

    /// Records a broad folder above `~` (such as `/`) that the person explicitly confirmed via
    /// "Trust folder", authorizing `session/new` / trust / harness listing at that exact `cwd`
    /// without widening `addedRoots` for arbitrary file-open or preview reads across the disk.
    func grantConfirmedStartFolder(_ folder: String, carryGesture: Bool = true) {
        confirmedStartFolders.insert(folder)
        if carryGesture, socket != nil { pickCredit.give(connection: current, at: gestures.uptime) }
    }

    /// Resolves either an un-gestured subfolder under `~` (`localStartMethods`) or a broad folder
    /// above `~` explicitly confirmed via "Trust folder" (`confirmedStartFolders`).
    func extraStartRoot(for box: FrameBox, refusedPath: String?, facts: Facts) async -> ExtraStartRoot? {
        let rawCwd = box.param("cwd") ?? (facts.method == "_acpmux/session/auth"
            ? box.withParam("target") { ($0 as? [String: Any])?["cwd"] as? String }
            : nil)
        if let free = await Self.localStartFreeCwd(rawCwd: rawCwd, refusedPath: refusedPath, facts: facts,
                                                   remoteWire: remoteWire, home: homeFolder) {
            return .underHome(free)
        }
        let hasExtraDirs = box.withParam("additionalDirectories") { ($0 as? [Any])?.isEmpty == false }
        var confirmed = confirmedStartFolders
        for sessionFolder in sessions.allFolders() { confirmed.insert(sessionFolder) }
        if let match = await Self.confirmedStartCwd(rawCwd: rawCwd, refusedPath: refusedPath, facts: facts,
                                                    remoteWire: remoteWire, hasAdditionalDirectories: hasExtraDirs,
                                                    confirmedStartFolders: confirmed) {
            return .confirmedExact(match)
        }
        return nil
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
