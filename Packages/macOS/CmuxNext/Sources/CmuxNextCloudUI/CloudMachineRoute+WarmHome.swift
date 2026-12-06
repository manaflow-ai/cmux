import CmuxNextCloud
public import CmuxNextDaemon
import Foundation

extension CloudMachineRoute {
    /// The machine-side command that makes the reserved folder of the machine's first home chat and warms an agent in it
    /// (`cmux-tui acp --json warm-home --wait`, acpmux `hub/pool/reserved.rs`), run as the work user as ``report()``'s is.
    /// Prints `{"accepted":true,"state":"ready",...}` once the agent is up; prints nothing when the machine's cmux-tui
    /// predates the verb.
    static let warmHomeCommand = "c=/home/cmux/.cmux/bin/cmux-tui; [ -x \"$c\" ] || c=cmux-tui; "
        + "if [ \"$(id -u)\" = 0 ] && id cmux >/dev/null 2>&1; then "
        + "set -- setpriv --reuid=cmux --regid=cmux --init-groups env HOME=/home/cmux USER=cmux LOGNAME=cmux; "
        + "else set --; fi; \"$@\" \"$c\" acp --json warm-home --wait 2>/dev/null; true"

    private struct WarmHomeRequest: Encodable {
        var acpmuxHome: String?
        var claudeAuth: String?
    }
    private struct WarmHomeReply: Decodable { var command: String }

    /// Appends `claudeAuth`'s flag (with an old-VM fallback) if a pinned FFI predates `claudeAuth`
    /// or the FFI call fell back to ``warmHomeCommand``.
    public nonisolated static func applyingClaudeAuth(_ command: String, claudeAuth: AgentSessionAttachClient.ClaudeAuth?) -> String {
        let flag: String? = switch claudeAuth {
        case .team: "--claude-team-route"
        case .own: "--claude-machine-login"
        case nil: nil
        }
        guard let flag,
              let warmStart = command.range(of: "\"$@\" \"$c\" acp --json warm-home --wait"),
              let redirect = command.range(of: " 2>/dev/null; true", range: warmStart.upperBound..<command.endIndex)
        else { return command }
        let base = command[warmStart.lowerBound..<redirect.lowerBound]
        guard !base.contains(flag) else { return command }
        return String(command[..<warmStart.lowerBound]) + base + " \(flag) 2>/dev/null; rc=$?; [ \"$rc\" = 2 ] && " + base + " 2>/dev/null; true"
    }

    /// Warms the first home chat of a spare machine ahead of its claim (leo: "a cmux Cloud chat's create-to-first-text p50
    /// <= 3000 ms"): whether its agent is ready in the folder that chat will take. Never starts the machine.
    /// `acpmuxHome` is this Mac's acpmux home: Rust (`cloud_warm_home`, cmux-cloud-start-core `spare_shapes`) reads the
    /// person's recent harnesses and models there and the command warms a spare of each beside the default
    /// (ask-30d56720f6; off with `ACPMUX_SPARE_PERSONAL=0`).
    /// `claudeAuth` keys Claude entries by the explicit auth choice (`.team` or `.own`) a home chat's `session/new` sends.
    public func warmHome(acpmuxHome: String? = nil, claudeAuth: AgentSessionAttachClient.ClaudeAuth? = nil) async -> Bool {
        let auth: String? = switch claudeAuth {
        case .team: "team"
        case .own: "own"
        case nil: nil
        }
        let raw = CloudStartCore().call("cloud_warm_home", WarmHomeRequest(acpmuxHome: acpmuxHome, claudeAuth: auth), as: WarmHomeReply.self)?
            .command ?? Self.warmHomeCommand
        let command = Self.applyingClaudeAuth(raw, claudeAuth: claudeAuth)
        guard let stdout = try? await plain(command, Self.timeoutMs).stdout else { return false }
        return Self.warmHomeReady(stdout)
    }

    /// Whether `stdout` is the warm-home answer of an agent that is ready.
    nonisolated static func warmHomeReady(_ stdout: String) -> Bool {
        guard let data = stdout.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
              let answer = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return answer["accepted"] as? Bool == true && answer["state"] as? String == "ready"
    }
}
