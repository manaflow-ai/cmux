import Foundation

/// The workspace a pane's new chat belongs to. acpmux records a chat's workspace only when it is
/// created (`_meta.acpmux.workspaceId` on `session/new`), then reads it for the workspace's
/// sub-session limit (`_acpmux/subsession/limits {workspaceId}`) and, in per-workspace display
/// mode, for the chat's computer use display. The page never names it: the params rule (P1)
/// refuses the key from the page, and the host writes its own value over anything there.
nonisolated extension AcpmuxPathPolicy {
    /// The `_meta.acpmux` key acpmux reads the workspace from (`session_env::workspace_id`).
    static let workspaceIDKey = "workspaceId"

    /// The `_meta.acpmux` key acpmux reads the terminal agent an adopt ends from (`adopt.rs` `from_meta`).
    static let endsTerminalKey = "endsTerminal"

    /// Puts the terminal agent the app named for this pane's adopt (`seed`: Switch to Chat on a terminal) into
    /// the `session/new` that adopts that conversation, beside `adopt`, over any value already there. acpmux
    /// sends that process the terminate signal, so the page never names it: a value from the page goes, here
    /// and inside `adopt`. A start that adopts nothing or another conversation (one the person opened in the
    /// pane later), a start on a peer, and a pane the app named no process for get none.
    /// Whether `acpmux` changed.
    static func stampEndsTerminal(_ acpmux: inout [String: Any]?, of seed: AgentPaneAdopt?) -> Bool {
        guard var fields = acpmux else { return false }
        var changed = fields.removeValue(forKey: endsTerminalKey) != nil
        var adopt = fields["adopt"] as? [String: Any]
        if adopt?.removeValue(forKey: endsTerminalKey) != nil { (fields["adopt"], changed) = (adopt, true) }
        if let seed, let ends = seed.endsTerminal, let adopt, adopt["harness"] as? String == seed.harness,
           adopt["agentSessionId"] as? String == seed.agentSessionId, !startsOnPeer(acpmux) {
            (fields[endsTerminalKey], changed) = (ends.params, true)
        }
        if changed { acpmux = fields }
        return changed
    }

    /// Puts the pane's workspace into a local `session/new`'s `_meta.acpmux`, over any value
    /// already there. A start on a peer (a non-empty `peer`, as acpmux reads it) and a pane with
    /// no workspace key get none, and lose any value already there: a peer's workspaces are not
    /// this Mac's. Whether `acpmux` changed.
    static func stampWorkspace(_ acpmux: inout [String: Any]?, id: String?) -> Bool {
        let peer = startsOnPeer(acpmux)
        let removed = acpmux?.removeValue(forKey: workspaceIDKey) != nil
        guard !peer, let key = id.flatMap(workspaceKey) else { return removed }
        var fields = acpmux ?? [:]
        fields[workspaceIDKey] = key
        acpmux = fields
        return true
    }

    /// `id` as acpmux stores a workspace (`session_env::is_workspace_id`, kept lowercase): a
    /// dashed UUID of ASCII hex digits, lowercased; nil for any other key (a `handle:` stand-in, a
    /// legacy key), which acpmux would refuse (`workspace.value_refused`).
    static func workspaceKey(_ id: String) -> String? {
        let groups = id.utf8.split(separator: UInt8(ascii: "-"), omittingEmptySubsequences: false)
        let hex: (UInt8) -> Bool = { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x46) || ($0 >= 0x61 && $0 <= 0x66) }
        guard groups.count == 5, zip(groups, [8, 4, 4, 4, 12]).allSatisfy({ $0.count == $1 && $0.allSatisfy(hex) }) else { return nil }
        return id.lowercased()
    }
}
