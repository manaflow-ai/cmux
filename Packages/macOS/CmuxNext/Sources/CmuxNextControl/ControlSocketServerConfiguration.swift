public import Foundation
import Darwin

/// What a ``ControlSocketServer`` serves: its path, who it admits and its limits
/// (`ControlSocketServer.Configuration`; a type of its own so the server's file stays within its line budget).
public struct ControlSocketServerConfiguration: Sendable {
    public var path: String
    public var accessMode: ControlAccessMode
    /// Tightens and validates an existing parent as cmux's canonical state directory.
    public var protectStateDirectory: Bool
    /// Process whose descendants `.cmuxOnly` admits (default: this app).
    public var trustedAncestor: pid_t
    /// Executables whose processes' descendants `.cmuxOnly` also admits:
    /// the bundled `bin/cmux`, which runs the daemon and the terminal
    /// hosts that survive app and daemon restarts (real paths).
    public var trustedExecutables: Set<String>
    /// Processes the app started that `.cmuxOnly` refuses with all they start (the remote-layer helpers): asked
    /// on each check, so a pid the system hands out again after one exits is not refused.
    public var untrustedProcesses: @Sendable () -> Set<pid_t>
    /// What the person let each of those helpers use: one with a level is admitted as that helper, in both modes,
    /// and each of its requests passes ``ControlHelperPolicy``; one with none stays refused.
    public var helpers: ControlHelperAdmission
    /// Longest accepted request line.
    public var maxLineBytes: Int
    /// Parsed request lines that may wait per connection before reading pauses.
    public var maxQueuedLinesPerConnection: Int
    /// Unsent response bytes per connection before the client is dropped. One reply
    /// longer than this is answered with a `response_too_large` error instead.
    public var maxOutboxBytesPerConnection: Int
    /// A symlink to `path` kept at the socket's old name, for tools that
    /// still use it; made only where nothing is, removed on stop.
    public var compatibilityLink: String?

    public init(
        path: String,
        accessMode: ControlAccessMode,
        protectStateDirectory: Bool = false,
        trustedAncestor: pid_t = getpid(),
        trustedExecutables: Set<String> = [],
        untrustedProcesses: @escaping @Sendable () -> Set<pid_t> = { [] },
        helpers: ControlHelperAdmission? = nil,
        maxLineBytes: Int = 4 << 20,
        maxQueuedLinesPerConnection: Int = 64,
        maxOutboxBytesPerConnection: Int = 8 << 20,
        compatibilityLink: String? = nil
    ) {
        self.path = path
        self.accessMode = accessMode
        self.protectStateDirectory = protectStateDirectory
        self.trustedAncestor = trustedAncestor
        self.trustedExecutables = trustedExecutables
        self.helpers = helpers ?? ControlHelperAdmission(running: untrustedProcesses)
        self.untrustedProcesses = helpers?.running ?? untrustedProcesses
        self.maxLineBytes = maxLineBytes
        self.maxQueuedLinesPerConnection = maxQueuedLinesPerConnection
        self.maxOutboxBytesPerConnection = maxOutboxBytesPerConnection
        self.compatibilityLink = compatibilityLink
    }
}
