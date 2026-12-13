public import Darwin
import CmuxNextCompat
import Foundation

/// The process behind a control request, as the kernel reports it: never what the request says about itself (its
/// `caller` names a terminal or agent session, which any program can write). A prompt that names who asked, or a
/// method only programs inside cmux may call (`remoteLayer.helpers.reload`), reads this.
public struct ControlCallerProcess: Sendable, Equatable {
    public let pid: pid_t
    /// Started inside this cmux: it descends from the app or a terminal host, and from no helper an any-content pane
    /// started (``ControlPeerAncestry/isInside(_:ancestor:executables:untrusted:)``).
    public let insideCmux: Bool
    /// The program to name: the nearest process up its ancestry that is neither cmux's own (its binaries, such as the
    /// CLI and `cmux mcp serve`, its terminal host, the app) nor a shell. An agent's CLI call reads as the agent
    /// ("claude"); a script's as its interpreter. Nil for a command at a cmux terminal's shell: nothing but shells and
    /// cmux stand between it and cmux.
    public let name: String?

    public init(pid: pid_t, insideCmux: Bool, name: String?) {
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
        let name = ancestry.name(of: pid, skipping: configuration.trustedExecutables, cmux: configuration.trustedAncestor,
                                 hosts: ControlPeerAncestry.terminalHostFolders())
        return ControlCallerProcess(pid: pid, insideCmux: inside, name: name)
    }
}

extension ControlPeerAncestry {
    static let shells: Set<String> = ["sh", "bash", "zsh", "fish", "dash", "ksh", "tcsh", "csh", "login", "env", "nu", "xonsh"]

    /// Where cmux's terminal hosts run from: a copy of the daemon's binary in a per-user folder that names no build
    /// (cmux-tui `host_exe.rs`: `~/Library/Application Support/cmux-tui/host-exe/<sha256>/`, or
    /// `CMUX_TUI_HOST_EXE_DIR`), outside the app bundle, so `trustedExecutables` does not list it.
    static func terminalHostFolders(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> [String] {
        var folders = ["/Library/Application Support/cmux-tui/host-exe/"]
        if let root = environment["CMUX_TUI_HOST_EXE_DIR"], !root.isEmpty { folders.append(root.hasSuffix("/") ? root : root + "/") }
        return folders
    }

    /// The nearest process from `pid` up whose executable is neither in `skipping` nor a shell, by its file name; nil
    /// when the walk reaches cmux (process `cmux`, or an executable in one of the terminal host `hosts` folders) first;
    /// the peer's own name when every one up to launchd is.
    func name(of pid: pid_t, skipping: Set<String>, cmux: pid_t, hosts: [String]) -> String? {
        var current = pid
        var first: String?
        for _ in 0..<32 {
            guard current > 1, let process = lookup(current) else { break }
            if current == cmux { return nil }
            if let path = process.executable {
                if hosts.contains(where: { path.contains($0) }) { return nil }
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
