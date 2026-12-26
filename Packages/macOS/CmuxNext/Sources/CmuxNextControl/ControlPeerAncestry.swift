import Darwin

/// Whether a socket peer was started inside this cmux: it descends from the
/// app, or from a process running a trusted executable (the bundled cmux
/// binary). Terminals descend from the cmux-tui terminal hosts, which are
/// not the app's children and outlive it, so the app pid alone admits none.
struct ControlPeerAncestry: Sendable {
    /// Parent pid and executable path of a process; nil when it is gone.
    var lookup: @Sendable (pid_t) -> (parent: pid_t, executable: String?)?

    static let system = ControlPeerAncestry { pid in
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(clamping: MAXPATHLEN) * 4)
        let length = proc_pidpath(pid, &buffer, UInt32(clamping: buffer.count))
        let path = length > 0 ? String(decoding: buffer.prefix(Int(clamping: length)).map { UInt8(bitPattern: $0) }, as: UTF8.self) : nil
        return (info.kp_eproc.e_ppid, path)
    }

    /// Whether `pid` descends from `ancestor`, or from a process running one of `executables`, and from none of
    /// `untrusted`.
    ///
    /// `untrusted` are processes the app started that are not cmux: the remote-layer helpers, other programs shown
    /// in panes (PROTOCOL.md, "Isolation and safety"). They descend from the app like its own children, so the walk
    /// refuses as soon as it meets one: a helper, and anything it starts. While there are any, a trusted executable
    /// does not end the walk either, since a helper could run cmux's own CLI to start the process that connects.
    /// The app is their parent, so the walk meets them before it reaches the app.
    func isInside(_ pid: pid_t, ancestor: pid_t, executables: Set<String>, untrusted: Set<pid_t> = []) -> Bool {
        var current = pid
        var trustedAbove = false
        for _ in 0..<128 {
            if untrusted.contains(current) { return false }
            if current == ancestor { return true }
            if current <= 1 { return trustedAbove }
            guard let process = lookup(current) else { return trustedAbove }
            // A caller does not become trusted merely by executing the public
            // bundled CLI itself. Only an earlier process in its ancestry can
            // establish that the caller was started inside this cmux.
            if current != pid, let path = process.executable, executables.contains(path) {
                if untrusted.isEmpty { return true }
                trustedAbove = true
            }
            if process.parent == current || process.parent < 0 { return trustedAbove }
            current = process.parent
        }
        return trustedAbove
    }
}
