import CmuxNextCompat
import CryptoKit
import Darwin
import Foundation

/// Argument vectors for every process cmux starts to reach an SSH machine.
///
/// Transport choice: the bundled cmux-tui's own SSH carrier. `cmux-tui
/// remote connect ssh://host` runs the user's `/usr/bin/ssh -T host
/// ~/.local/bin/cmux-tui remote-link --stdio --session NAME` and carries
/// framed, resumable links over that one stdio stream (carrier
/// authentication: the SSH account is the identity). Locally it exposes a
/// Unix socket that speaks the same v12 protocol as the local daemon, so
/// the app attaches to it exactly like a Cloud machine's link. This beats
/// `ssh -L` Unix-socket forwarding: no remote socket path to guess, no
/// `StreamLocalBindUnlink`/stale-socket races, no `AllowStreamLocalForwarding`
/// requirement on the server, and the link resumes reliable sequence
/// numbers across short drops instead of resetting every attachment.
/// The link is the only layer that redials (cmuxterm-hq#7766): it stays up
/// under its own budget while the app holds it, so no attempt cap is passed.
///
/// Every ssh gets ``enforcedOptions``: no prompts (the app has no TTY, so a
/// prompt would hang or fail obscurely), and no agent, X11 or port
/// forwarding back to this Mac (a remote machine must not reach local
/// resources through the link). Everything else stays the user's: their
/// `~/.ssh/config`, known_hosts and host key policy (never relaxed), agent,
/// ProxyJump and ControlMaster. cmux never handles a password.
public struct SSHCommandLine: Sendable {
    public static let systemSSH = "/usr/bin/ssh"

    /// Added to every ssh the app runs. `-o` on the command line wins over
    /// the config file only for these keys.
    public static let enforcedOptions: [String] = [
        "-oBatchMode=yes",
        "-oConnectTimeout=15",
        "-oForwardAgent=no",
        "-oForwardX11=no",
        "-oClearAllForwardings=yes",
        "-oPermitLocalCommand=no",
    ]

    public var sshBinary: String

    public init(sshBinary: String = SSHCommandLine.systemSSH) {
        self.sshBinary = sshBinary
    }

    /// `ssh … host 'sh -s'`: the caller writes a POSIX script to stdin, so
    /// the user's login shell (bash, zsh, fish) only ever sees `sh -s`.
    public func script(_ host: SSHHost) -> [String] {
        script(host.destination)
    }

    /// Returns the ControlMaster socket created by interactive `cmux ssh` in the user's terminal
    /// when it exists and is owned by the current user, so BatchMode links reuse password/2FA auth.
    public static func existingControlPath(for destination: SSHDestination) -> String? {
        let uid = geteuid()
        var hasher = SHA256()
        SSHDestinationScanner.shared.hashCanonicalLowercased(of: destination, into: &hasher)
        let hash = HexEncoding.lowercase(hasher.finalize().prefix(6))
        let fmt = RemoteFormattingScanner.shared
        let dir = fmt.appendPathComponent(NSTemporaryDirectory(), "sshctl-\(uid)")
        let path = fmt.appendPathComponent(dir, "\(hash).sock")
        var dirStat = stat()
        guard lstat(dir, &dirStat) == 0, (dirStat.st_mode & S_IFMT) == S_IFDIR, dirStat.st_uid == uid else { return nil }
        var sockStat = stat()
        guard lstat(path, &sockStat) == 0, (sockStat.st_mode & S_IFMT) == S_IFSOCK, sockStat.st_uid == uid else { return nil }
        return path
    }

    private static func options(for destination: SSHDestination) -> [String] {
        guard let controlPath = existingControlPath(for: destination) else { return enforcedOptions }
        return enforcedOptions + ["-oControlPath=\(controlPath)", "-oControlMaster=auto"]
    }

    /// ``script(_:)`` for a destination with no saved machine (an acpmux peer's).
    public func script(_ destination: SSHDestination) -> [String] {
        var argv = [sshBinary, "-T"] + Self.options(for: destination)
        if let port = destination.port { argv += ["-p", String(port)] }
        argv += ["--", destination.sshArgument, "sh -s"]
        return argv
    }

    /// `ssh -tt … host <command>`: the command on a pty of its own, which only the caller's
    /// process reads and types into (`cmux cloud deliver-secrets`'s receiver, SSHMachineSecrets).
    public func pty(_ destination: SSHDestination, _ command: String) -> [String] {
        var argv = [sshBinary, "-tt"] + Self.options(for: destination)
        if let port = destination.port { argv += ["-p", String(port)] }
        argv += ["--", destination.sshArgument, command]
        return argv
    }

    /// `ssh … host <command>` for a remote command line that every login
    /// shell reads the same (plain words, redirection, `&&`).
    public func command(_ host: SSHHost, _ command: String) -> [String] {
        var argv = [sshBinary, "-T"] + Self.options(for: host.destination)
        if let port = host.destination.port { argv += ["-p", String(port)] }
        argv += ["--", host.destination.sshArgument, command]
        return argv
    }

    /// Arguments for the bundled `cmux-tui` (the executable is the caller's).
    /// `--no-install`: cmux-tui's own npm bootstrap never runs; the app
    /// installs the pinned build after the user confirms (RemoteInstallPlan).
    public func link(_ host: SSHHost, clientStateDir: String, localSocket: String) -> [String] {
        var args = [
            "remote", "connect", host.destination.route,
            "--session", host.session,
            "--headless", "--json", "--exit-with-parent",
            "--lanes", "single",
            "--no-install",
            "--ssh-binary", sshBinary,
            "--remote-binary", host.remoteBinary,
            "--state-dir", clientStateDir,
            "--local-socket", localSocket,
            "--connect-timeout-seconds", "30",
        ]
        if let stateDir = host.remoteStateDir { args += ["--remote-state-dir", stateDir] }
        if let socket = host.remoteMuxSocket { args += ["--remote-mux-socket", socket] }
        for option in Self.options(for: host.destination) { args += ["--ssh-arg", option] }
        return args
    }
}
