import Foundation

/// Why an ssh run failed, from its exit status and stderr. OpenSSH exits 255
/// for its own errors and prints them on stderr; the remote command's
/// status passes through otherwise. The message is the line the user needs
/// (OpenSSH's own wording), never a guess.
public enum SSHFailure: Error, Hashable, Sendable {
    case authFailed(String)
    case hostKeyUntrusted(String)
    case unreachable(String)
    case remoteFailed(String)
    /// The machine's cmux-tui session is owned by another daemon (a Chief brain or the
    /// machine's own app holds it): every retry of the same session fails the same way.
    case sessionInUse(String)

    public enum Kind: Sendable { case authFailed, hostKeyUntrusted, unreachable, remoteFailed, sessionInUse }

    public var kind: Kind {
        switch self {
        case .authFailed: .authFailed
        case .hostKeyUntrusted: .hostKeyUntrusted
        case .unreachable: .unreachable
        case .remoteFailed: .remoteFailed
        case .sessionInUse: .sessionInUse
        }
    }

    public var message: String {
        switch self {
        case .authFailed(let text), .hostKeyUntrusted(let text), .unreachable(let text), .remoteFailed(let text),
             .sessionInUse(let text): text
        }
    }

    public static func classify(status: Int32, stderr: String) -> SSHFailure? {
        guard status != 0 else { return nil }
        let lines = stderr.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        func line(_ needles: [String]) -> String? {
            lines.first { line in needles.contains { line.localizedCaseInsensitiveContains($0) } }
        }
        if line(hostKeyNeedles) != nil {
            return .hostKeyUntrusted(line(["Host key verification failed", "IDENTIFICATION HAS CHANGED"]) ?? lines.last ?? "")
        }
        if let denied = line(authNeedles) { return .authFailed(denied) }
        if let network = line(networkNeedles) { return .unreachable(network) }
        return .remoteFailed(lines.last ?? "ssh exited \(status)")
    }

    /// A daemon's error, then the link's output when it adds to it.
    public static func failureText(_ error: String, output: String?) -> String {
        guard let output = output?.trimmingCharacters(in: .whitespacesAndNewlines), !output.isEmpty, !error.contains(output) else { return error }
        return error + "\n" + output
    }

    /// The most lines a link's remote failure keeps.
    static let linkCauseLines = 8

    /// A failed link (`cmux-tui remote connect`): ssh's own failures as
    /// `classify` names them; otherwise the last distinct stderr lines, so
    /// the machine's cmux-tui error that ssh relayed (a daemon that cannot
    /// open its state) stays next to the client's last line (cx-zdh8).
    public static func classifyLink(stderr: String) -> SSHFailure? {
        guard let failure = classify(status: 255, stderr: stderr) else { return nil }
        guard case .remoteFailed = failure else { return failure }
        return remoteFailure(stderr.split(whereSeparator: \.isNewline).map(String.init)) ?? failure
    }

    /// Why the machine's own cmux-tui ended a dial that ssh reached and signed in to
    /// (``remoteCommandFailed(_:)``), from the stderr of a link that keeps redialing: what the last
    /// dials said, never an earlier one's, and never ssh's own words (a refused connection from
    /// while the machine still booted). `reason` when the machine said nothing.
    public static func classifyRemoteCommand(stderr: String, reason: String) -> SSHFailure {
        let lines = stderr.split(whereSeparator: \.isNewline).map(String.init)
        // The link names a failed dial at most every few seconds: the last may not be named yet, and others may lie between.
        let named = lines.indices.filter { lines[$0].hasSuffix("; redialing") }
        let last = lines[(named.dropLast().last.map { $0 + 1 } ?? 0)...]
        let said = last.filter { line in !line.hasPrefix("remote connect: ") && !sshOwnPrefixes.contains { line.hasPrefix($0) } }
        // The machine's cmux-tui says why it ends last: a session in use before that was an earlier dial's.
        let current = said.lastIndex(where: namesSessionInUse).map { $0 == said.indices.last ? said[$0...] : said[($0 + 1)...] } ?? said[...]
        return remoteFailure(Array(current)) ?? .remoteFailed(reason)
    }

    private static func namesSessionInUse(_ line: String) -> Bool {
        sessionInUseNeedles.contains { line.localizedCaseInsensitiveContains($0) }
    }

    /// The machine's own error in `output`: a session in use, else its last distinct lines; nil when it is empty.
    private static func remoteFailure(_ output: [String]) -> SSHFailure? {
        var seen = Set<String>()
        let lines = output.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && seen.insert($0).inserted }
        guard !lines.isEmpty else { return nil }
        if let inUse = lines.first(where: namesSessionInUse) {
            return .sessionInUse(inUse.hasPrefix("cmux-tui: ") ? String(inUse.dropFirst("cmux-tui: ".count)) : inUse)
        }
        return .remoteFailed(lines.suffix(linkCauseLines).joined(separator: "\n"))
    }

    /// A redial reason that says ssh reached and signed in to the machine and the remote command then
    /// failed (`the ssh link ended (ssh exit 1)`, cmux-remote `provider/ssh.rs`). 255 is ssh's own
    /// failure, 126 and 127 a missing cmux-tui.
    public static func remoteCommandFailed(_ reason: String) -> Bool {
        guard let mark = reason.range(of: "the ssh link ended (ssh exit ", options: .backwards) else { return false }
        guard let status = Int32(reason[mark.upperBound...].prefix { $0.isNumber }) else { return false }
        return ![0, 126, 127, 255].contains(status)
    }

    /// cmux-tui's words for a session another daemon owns (`remote_cli.rs` `exit_cause`).
    static let sessionInUseNeedles = ["in use by another cmux daemon", "already owned by another daemon"]
    /// How ssh's own connection errors start.
    static let sshOwnPrefixes = ["ssh: ", "kex_exchange_identification", "Connection closed by", "Connection reset by"]
    static let hostKeyNeedles = ["Host key verification failed", "REMOTE HOST IDENTIFICATION HAS CHANGED", "host key is known for",
                                 "No matching host key type", "Host key for", "has changed and you have requested strict checking"]
    static let authNeedles = ["Permission denied", "Too many authentication failures", "Authentication failed",
                              "no mutual signature algorithm", "sign_and_send_pubkey"]
    static let networkNeedles = ["Could not resolve hostname", "Connection refused", "timed out", "No route to host",
                                 "Network is unreachable", "Connection closed by", "Connection reset", "kex_exchange_identification",
                                 "Host is down", "Name or service not known", "Temporary failure in name resolution",
                                 "Broken pipe"]
}
