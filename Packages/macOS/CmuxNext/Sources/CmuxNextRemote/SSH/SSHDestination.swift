import Foundation

/// Where to reach a machine over SSH: what the user typed in "Connect to
/// Machine…" or `cmux remote connect`, as `[user@]host[:port]`,
/// `ssh://[user@]host[:port]` or `[user@][v6]:port`. The host may be an
/// alias from the user's `~/.ssh/config`; OpenSSH resolves it, cmux never
/// does. Nothing that could reach ssh as an option or a shell word passes.
public struct SSHDestination: Hashable, Sendable, CustomStringConvertible {
    public let user: String?
    public let host: String
    public let port: Int?

    /// The same host name (any case), user and port; a part left out matches only one left out too.
    public func namesSameMachine(as other: SSHDestination) -> Bool {
        port == other.port && user == other.user && RemoteUTF8Scanner.shared.equalsASCIICaseInsensitive(host, other.host)
    }

    init(validatedUser: String?, host: String, port: Int?) {
        self.user = validatedUser
        self.host = host
        self.port = port
    }

    public init(parsing text: String) throws(SSHDestinationError) {
        let parsed = try SSHDestinationScanner.shared.parse(text)
        self.user = parsed.user
        self.host = parsed.host
        self.port = parsed.port
    }

    /// The destination argument for `ssh` (IPv6 bare, as OpenSSH wants it).
    public var sshArgument: String { user.map { "\($0)@\(host)" } ?? host }

    /// The `ssh://` route `cmux-tui remote connect` takes.
    public var route: String {
        let hostPart = host.utf8.contains(0x3A) ? "[\(host)]" : host
        let userPart = user.map { "\($0)@" } ?? ""
        return "ssh://\(userPart)\(hostPart)" + (port.map { ":\($0)" } ?? "")
    }

    /// Canonical text form (what `init(parsing:)` reads back).
    public var description: String {
        let hostPart = port != nil && host.utf8.contains(0x3A) ? "[\(host)]" : host
        return (user.map { "\($0)@" } ?? "") + hostPart + (port.map { ":\($0)" } ?? "")
    }

    /// Short name for the sidebar: the first label of a DNS name, else the
    /// host as given (an alias or an IP address).
    public var displayName: String {
        SSHDestinationScanner.shared.displayName(host: host)
    }

    static func isUser(_ name: String) -> Bool {
        RemoteUTF8Scanner.shared.isSSHUser(name)
    }

    static func isHost(_ host: String) -> Bool {
        RemoteUTF8Scanner.shared.isSSHHost(host)
    }
}

public enum SSHDestinationError: Error, Equatable, Sendable {
    case empty
    /// Starts with `-`: ssh would read it as an option.
    case optionLike
    case invalidUser
    case invalidHost
    case invalidPort
    /// `user:password@host`: cmux never takes or stores passwords.
    case password
    /// `ssh://host/path`: a route has no path.
    case path
}

/// A cmux-tui session name on the remote machine (`--session`).
public struct RemoteSessionName {
    public init() {}
    public static let defaultName = "main"

    public struct Invalid: Error, Equatable, Sendable {
        public let name: String
    }

    /// `nil` or blank means `main`.
    public static func validate(_ name: String?) throws(Invalid) -> String {
        guard let name else { return defaultName }
        let scanner = RemoteUTF8Scanner.shared
        let trimmed = scanner.trimASCIIWhitespacesAndNewlines(name)
        guard !trimmed.isEmpty else { return defaultName }
        guard scanner.isRemoteSessionName(trimmed) else { throw Invalid(name: trimmed) }
        return trimmed
    }
}
