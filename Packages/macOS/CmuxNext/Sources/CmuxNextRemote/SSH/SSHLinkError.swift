/// Why ``SSHMachineLink/socketPath()`` did not return a socket.
public enum SSHLinkError: Error, Sendable, CustomStringConvertible {
    /// The machine waits for the user; see `status`.
    case blocked(SSHConnectionMachine.Status)
    case ssh(SSHFailure)
    case needsInstall(InstallNeed)
    case linkFailed(String)
    case stopped

    /// Retrying on a timer cannot help; the next try waits for an event.
    public var waitsForUser: Bool {
        switch self {
        case .blocked, .needsInstall, .stopped: true
        case .ssh(let failure): failure.kind == .authFailed || failure.kind == .hostKeyUntrusted || failure.kind == .sessionInUse
        case .linkFailed: false
        }
    }

    public var description: String {
        switch self {
        case .blocked(let status): "waiting: \(status)"
        case .ssh(let failure): failure.message
        case .needsInstall(let need): "cmux-tui needs an install: \(need)"
        case .linkFailed(let text): text
        case .stopped: "disconnected"
        }
    }
}
