public import CmuxNextCloud
import Foundation

/// Move to SSH Machine's text (the App's `SSHChatMove`). Keys live in Resources/Cloud.xcstrings.
public struct SSHChatMoveStrings {
    public init() {}

    /// A refusal code of Rust's `moves::targets::ssh_move` (or daemon auth transfer code), in the person's words.
    public static func refusal(_ code: String) -> String {
        switch code {
        case "not_offered": String(localized: "cloud.sshMove.notOffered", defaultValue: "That chat can't move to that machine now.", table: "Cloud", bundle: .localizedModule)
        case "unknown_peer": String(localized: "cloud.sshMove.unknownPeer", defaultValue: "This Mac's agents don't reach that machine. Add it again in Settings > Devices.",
                                    table: "Cloud", bundle: .localizedModule)
        case "not_started": String(localized: "cloud.sshMove.notStarted", defaultValue: "That chat hasn't started yet.", table: "Cloud", bundle: .localizedModule)
        case "conflicting_options": String(localized: "cloud.sshMove.conflictingOptions", defaultValue: "Those move options conflict. Try again.", table: "Cloud", bundle: .localizedModule)
        case "transfer.signed_out", "transfer.auth":
            String(localized: "cloud.sshMove.signedOut", defaultValue: "Sign in on that machine first, then move this chat again.", table: "Cloud", bundle: .localizedModule)
        case "transfer.carried_login":
            String(localized: "cloud.sshMove.carriedLogin", defaultValue: "Sign in on that machine first. Moved chats use its own sign-in.", table: "Cloud", bundle: .localizedModule)
        case "wake_failed":
            String(localized: "cloud.sshMove.wakeFailedGeneric", defaultValue: "Could not wake that Cloud machine. Try again.", table: "Cloud", bundle: .localizedModule)
        default: failed
        }
    }

    /// What a run that did not move the chat says: the refusal in the person's words, else formatted acpmux failure.
    public static func message(_ outcome: CloudMoveTargetRules.MoveResult, target: String? = nil) -> String {
        switch outcome {
        case .moved: ""
        case .refused(let code): refusal(code)
        case .needsConfirmation(let code, _): refusal(code)
        case .failed(let words): formatFailure(words, target: target)
        }
    }

    /// Formats raw daemon failure text cleanly, replacing internal `transfer.signed_out:` /
    /// `transfer.auth:` / `transfer.carried_login:` prefixes with actionable user copy.
    public static func formatFailure(_ raw: String, target: String? = nil) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return failed }

        if let detail = suffixAfterMarker("transfer.signed_out", in: trimmed) {
            return formatSignedOut(detail, target: target)
        }
        if let detail = suffixAfterMarker("transfer.auth", in: trimmed) {
            return formatAuth(detail, target: target)
        }
        if suffixAfterMarker("transfer.carried_login", in: trimmed) != nil {
            return refusal("transfer.carried_login")
        }
        return trimmed
    }

    private static func suffixAfterMarker(_ marker: String, in text: String) -> String? {
        guard let range = text.range(of: marker) else { return nil }
        var rest = String(text[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        if rest.hasPrefix(":") {
            rest = String(rest.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return rest
    }

    /// Parses `acpmux` `transfer_own_login.rs`:
    /// `<Agent> is not signed in on <machine>: sign in on <machine> first (`<cmd>` there), then move the chat. ...`
    private static func formatSignedOut(_ detail: String, target: String?) -> String {
        let loginCommand = firstBacktickToken(in: detail)
        if let marker = detail.range(of: " is not signed in on ") {
            let agent = displayAgentName(String(detail[..<marker.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines))
            let after = detail[marker.upperBound...]
            let machineEnd = after.firstIndex(of: ":") ?? after.endIndex
            let parsedMachine = String(after[..<machineEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
            let machine = parsedMachine.isEmpty ? (displayMachine(target) ?? destinationMachine) : parsedMachine
            if !agent.isEmpty {
                if let loginCommand {
                    return signedOutCommand(agent: agent, machine: machine, command: loginCommand)
                }
                return signedOutOnMachine(agent: agent, machine: machine)
            }
        }
        return refusal("transfer.signed_out")
    }

    /// Parses `acpmux` `transfer_env_ask.rs`:
    /// `harness "<name>" is <signed out|expired> on this machine (run `<cmd>` on that machine; ...)`
    private static func formatAuth(_ detail: String, target: String?) -> String {
        let loginCommand = firstBacktickToken(in: detail)
        let expired = detail.localizedCaseInsensitiveContains(" is expired")
        let machine = displayMachine(target) ?? destinationMachine
        if let rawHarness = firstQuotedToken(in: detail), !rawHarness.isEmpty {
            let agent = displayAgentName(rawHarness)
            if expired {
                if let loginCommand {
                    return authExpiredCommand(agent: agent, machine: machine, command: loginCommand)
                }
                return authExpired(agent: agent, machine: machine)
            }
            if let loginCommand {
                return signedOutCommand(agent: agent, machine: machine, command: loginCommand)
            }
            return signedOutOnMachine(agent: agent, machine: machine)
        }
        return refusal("transfer.auth")
    }

    private static func displayAgentName(_ raw: String) -> String {
        let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lowered == "claude" || lowered.hasPrefix("claude-") || lowered == "claude code" {
            return "Claude Code"
        }
        if lowered == "codex" || lowered.hasPrefix("codex-") {
            return "Codex"
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func displayMachine(_ target: String?) -> String? {
        guard let target else { return nil }
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.lowercased() != "auto", trimmed.lowercased() != "local" else { return nil }
        return trimmed
    }

    private static func firstBacktickToken(in text: String) -> String? {
        guard let open = text.firstIndex(of: "`") else { return nil }
        let afterOpen = text.index(after: open)
        guard let close = text[afterOpen...].firstIndex(of: "`") else { return nil }
        let token = String(text[afterOpen..<close]).trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    private static func firstQuotedToken(in text: String) -> String? {
        guard let open = text.firstIndex(of: "\"") else { return nil }
        let afterOpen = text.index(after: open)
        guard let close = text[afterOpen...].firstIndex(of: "\"") else { return nil }
        let token = String(text[afterOpen..<close]).trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    private static var destinationMachine: String {
        String(localized: "cloud.sshMove.destinationMachine", defaultValue: "that machine", table: "Cloud", bundle: .localizedModule)
    }

    private static func signedOutOnMachine(agent: String, machine: String) -> String {
        String(format: String(localized: "cloud.sshMove.signedOutOnMachine",
                              defaultValue: "%@ isn't signed in on %@. Sign in there, then move again.",
                              table: "Cloud", bundle: .localizedModule), agent, machine)
    }

    private static func signedOutCommand(agent: String, machine: String, command: String) -> String {
        String(format: String(localized: "cloud.sshMove.signedOutCommand",
                              defaultValue: "%@ isn't signed in on %@. Run `%@` there, then move again.",
                              table: "Cloud", bundle: .localizedModule), agent, machine, command)
    }

    private static func authExpired(agent: String, machine: String) -> String {
        String(format: String(localized: "cloud.sshMove.authExpired",
                              defaultValue: "%@ sign-in expired on %@. Sign in there, then move again.",
                              table: "Cloud", bundle: .localizedModule), agent, machine)
    }

    private static func authExpiredCommand(agent: String, machine: String, command: String) -> String {
        String(format: String(localized: "cloud.sshMove.authExpiredCommand",
                              defaultValue: "%@ sign-in expired on %@. Run `%@` there, then move again.",
                              table: "Cloud", bundle: .localizedModule), agent, machine, command)
    }

    public static func wakeFailed(_ target: String, detail: String? = nil) -> String {
        let trimmed = detail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            return String(format: String(localized: "cloud.sshMove.wakeFailed",
                                         defaultValue: "Could not wake %@. Try again.",
                                         table: "Cloud", bundle: .localizedModule), target)
        }
        return String(format: String(localized: "cloud.sshMove.wakeFailedDetail",
                                     defaultValue: "Could not wake %@: %@",
                                     table: "Cloud", bundle: .localizedModule), target, trimmed)
    }

    public static func waking(_ target: String) -> String {
        String(format: String(localized: "cloud.sshMove.waking",
                              defaultValue: "Waking %@…",
                              table: "Cloud", bundle: .localizedModule), target)
    }

    public static func moving(_ target: String) -> String {
        String(format: String(localized: "cloud.sshMove.moving",
                              defaultValue: "Moving chat to %@…",
                              table: "Cloud", bundle: .localizedModule), target)
    }

    public static func moved(_ target: String) -> String {
        String(format: String(localized: "cloud.sshMove.moved",
                              defaultValue: "Moved chat to %@",
                              table: "Cloud", bundle: .localizedModule), target)
    }

    public static func movingBatch(_ current: Int, of total: Int, to target: String) -> String {
        String(format: String(localized: "cloud.sshMove.movingBatch",
                              defaultValue: "Moving %lld of %lld chats to %@…",
                              table: "Cloud", bundle: .localizedModule), current, total, target)
    }

    public static func movedBatch(_ moved: Int, of total: Int, to target: String) -> String {
        if moved == total {
            return String(format: String(localized: "cloud.sshMove.movedBatchAll",
                                         defaultValue: "Moved %lld chats to %@",
                                         table: "Cloud", bundle: .localizedModule), moved, target)
        }
        return String(format: String(localized: "cloud.sshMove.movedBatchPartial",
                                     defaultValue: "Moved %lld of %lld chats to %@",
                                     table: "Cloud", bundle: .localizedModule), moved, total, target)
    }

    public static var noMovableChats: String {
        String(localized: "cloud.sshMove.noMovableChats", defaultValue: "No started chats to move.", table: "Cloud", bundle: .localizedModule)
    }

    public static var failed: String {
        String(localized: "cloud.sshMove.failed", defaultValue: "The chat did not move.", table: "Cloud", bundle: .localizedModule)
    }
    public static var tabFailed: String {
        String(localized: "cloud.sshMove.tabFailed", defaultValue: "The chat moved, but its tab didn't open here.", table: "Cloud", bundle: .localizedModule)
    }
    public static var personOnly: String {
        String(localized: "cloud.sshMove.personOnly", defaultValue: "Only a person can move a chat to another machine.", table: "Cloud", bundle: .localizedModule)
    }
    public static var moveTitle: String {
        String(localized: "cloud.sshMove.moveTitle", defaultValue: "Move chat", table: "Cloud", bundle: .localizedModule)
    }
    public static var afterTurn: String {
        String(localized: "cloud.sshMove.afterTurn", defaultValue: "Move after this turn", table: "Cloud", bundle: .localizedModule)
    }
    public static var moveNow: String {
        String(localized: "cloud.sshMove.moveNow", defaultValue: "Move now", table: "Cloud", bundle: .localizedModule)
    }
    public static var carryChanges: String {
        String(localized: "cloud.sshMove.carryChanges", defaultValue: "Move with changes", table: "Cloud", bundle: .localizedModule)
    }
    public static var running: String {
        String(localized: "cloud.sshMove.running", defaultValue: "This chat has a running turn.", table: "Cloud", bundle: .localizedModule)
    }
    public static var dirty: String {
        String(localized: "cloud.sshMove.dirty", defaultValue: "Uncommitted changes will move with this chat.", table: "Cloud", bundle: .localizedModule)
    }
}
