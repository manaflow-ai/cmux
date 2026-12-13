public import Darwin
import CmuxNextCompat

/// The process behind a control request, as the kernel reports it: never what the request says about itself (its
/// `caller` names a terminal or agent session, which any program can write). A prompt that names who asked, or a
/// method only programs inside cmux may call (`remoteLayer.helpers.reload`), reads this.
public struct ControlCallerProcess: Sendable, Equatable {
    public let pid: pid_t
    /// Started inside this cmux: it descends from the app or a terminal host, and from no helper an any-content pane
    /// started (``ControlPeerAncestry/isInside(_:ancestor:executables:untrusted:)``).
    public let insideCmux: Bool
    /// The program to name: the nearest process up its ancestry that is neither cmux's own binary (the CLI, `cmux mcp
    /// serve`) nor a shell. An agent's CLI call reads as the agent ("claude"); a script's as its interpreter.
    public let name: String

    public init(pid: pid_t, insideCmux: Bool, name: String) {
        self.pid = pid
        self.insideCmux = insideCmux
        self.name = name
    }
}

/// Each open control connection's peer pid, by connection (``ControlSocketServer/peers``).
final class ControlConnectionPeers: Sendable {
    private let pids = Mutex<[ControlConnectionID: pid_t]>([:])

    func insert(_ id: ControlConnectionID, pid: pid_t?) {
        guard let pid else { return }
        pids.withLock { $0[id] = pid }
    }

    func remove(_ id: ControlConnectionID) {
        _ = pids.withLock { $0.removeValue(forKey: id) }
    }

    func pid(_ id: ControlConnectionID) -> pid_t? { pids.withLock { $0[id] } }
}

extension ControlSocketServer {
    /// The process that sent requests on `connection`, while it is open; nil for an in-process call or one gone.
    public func callerProcess(_ connection: ControlConnectionID) -> ControlCallerProcess? {
        guard let pid = peers.pid(connection) else { return nil }
        let configuration = configuration
        let ancestry = ControlPeerAncestry.system
        let inside = ancestry.isInside(pid, ancestor: configuration.trustedAncestor, executables: configuration.trustedExecutables,
                                       untrusted: configuration.untrustedProcesses())
        return ControlCallerProcess(pid: pid, insideCmux: inside, name: ancestry.name(of: pid, skipping: configuration.trustedExecutables))
    }
}

extension ControlPeerAncestry {
    static let shells: Set<String> = ["sh", "bash", "zsh", "fish", "dash", "ksh", "tcsh", "csh", "login", "env", "nu", "xonsh"]

    /// The nearest process from `pid` up whose executable is neither in `skipping` nor a shell, by its file name; the
    /// peer's own name when every one is.
    func name(of pid: pid_t, skipping: Set<String>) -> String {
        var current = pid
        var first: String?
        for _ in 0..<32 {
            guard current > 1, let process = lookup(current) else { break }
            if let path = process.executable {
                let file = String(path.split(separator: "/").last ?? Substring(path))
                if first == nil { first = file }
                if !skipping.contains(path), !Self.shells.contains(file.lowercased()) { return file }
            }
            guard process.parent != current, process.parent > 0 else { break }
            current = process.parent
        }
        return first ?? "pid \(pid)"
    }

    /// Whether `pid` is one of `pids` or descends from one.
    func descends(_ pid: pid_t, fromAny pids: Set<pid_t>) -> Bool {
        guard !pids.isEmpty else { return false }
        var current = pid
        for _ in 0..<128 {
            if pids.contains(current) { return true }
            guard current > 1, let process = lookup(current), process.parent != current, process.parent > 0 else { return false }
            current = process.parent
        }
        return false
    }
}
