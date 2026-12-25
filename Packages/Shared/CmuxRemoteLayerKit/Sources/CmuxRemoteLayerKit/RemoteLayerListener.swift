import CmuxRemoteLayerWire
import Darwin
import Dispatch

/// A listening helper's socket (``RemoteLayerHelper/start(listen:admitting:)``, PROTOCOL.md "Connecting"): it hands
/// the helper one connection at a time, only from a process of this user, and given an admission only from a process it
/// admits; it closes any other.
///
/// It watches the socket only while the helper has no connection and none is being checked: a connection waiting is
/// readable until it is accepted, so the socket's source would fire again and again meanwhile. The helper asks for the
/// next connection (``acceptNext()``) when its connection closes.
@MainActor
final class RemoteLayerListener {
    private let fd: Int32
    private let admits: RemoteLayerHelper.Admission?
    /// Whether the helper takes a connection now: it has none open.
    private let idle: @MainActor () -> Bool
    private let accepted: @MainActor (Int32) -> Void
    private var source: RemoteLayerMainReadSource?
    /// A connection waits for its admission.
    private var checking = false

    /// Takes connections on `fd`, a bound, listening, non-blocking socket. It is never closed here: the helper listens
    /// for as long as it runs. `accepted` takes ownership of each connection it is handed.
    init(fd: Int32, admits: RemoteLayerHelper.Admission?, idle: @escaping @MainActor () -> Bool,
         accepted: @escaping @MainActor (Int32) -> Void) {
        self.fd = fd
        self.admits = admits
        self.idle = idle
        self.accepted = accepted
        watch()
    }

    /// The next connection waiting, when the helper takes one now; else (none waits) the socket is watched for it.
    func acceptNext() {
        guard !checking, idle() else { return }
        let client = accept(fd, nil, nil)
        // Only a peer of this user: cmux runs as the person, as the helper does.
        var uid: uid_t = 0
        var gid: gid_t = 0
        if client >= 0, getpeereid(client, &uid, &gid) == 0, uid == getuid() {
            guard let admits else { return take(client) }
            return check(client, admits)
        }
        if client >= 0 { Darwin.close(client) }
        watch()
    }

    /// Asks `admits` about the process that connected `client`, by the kernel's audit token for it, off the main thread:
    /// an admission may read the process's code signature, which hashes code. No other connection is taken meanwhile.
    private func check(_ client: Int32, _ admits: @escaping RemoteLayerHelper.Admission) {
        checking = true
        unwatch()
        let token = Self.peerToken(client)
        DispatchQueue.global(qos: .userInitiated).async {
            let admitted = token.map(admits) ?? false
            DispatchQueue.main.async {
                self.checked(client, admitted: admitted)
            }
        }
    }

    private func checked(_ client: Int32, admitted: Bool) {
        checking = false
        if admitted, idle() { return take(client) }
        Darwin.close(client)
        acceptNext()
    }

    private func take(_ client: Int32) {
        unwatch()
        accepted(client)
    }

    private func watch() {
        guard source == nil else { return }
        source = RemoteLayerMainReadSource(fd: fd) { [weak self] in self?.acceptNext() }
    }

    private func unwatch() {
        source?.cancel()
        source = nil
    }

    /// The audit token of the process that connected `client`, as the kernel took it at `connect`.
    static func peerToken(_ client: Int32) -> audit_token_t? {
        var token = audit_token_t()
        var size = socklen_t(MemoryLayout<audit_token_t>.size)
        return getsockopt(client, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0 ? token : nil
    }
}
