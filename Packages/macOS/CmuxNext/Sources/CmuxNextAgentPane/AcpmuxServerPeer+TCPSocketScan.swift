import CmuxNextCompat
import Darwin
import Foundation

nonisolated extension AcpmuxServerPeer {
    /// Normalized IPv4 / IPv6 socket endpoint address for exact TCP 4-tuple peer matching.
    /// IPv4-mapped IPv6 (`::ffff:a.b.c.d`) normalizes to `.v4` so dual-stack listeners match IPv4 clients.
    enum EndpointAddress: Sendable, Equatable {
        case unspecified
        case v4(UInt32)
        case v6(UInt64, UInt64)

        static func fromIPv4(_ sAddr: UInt32) -> EndpointAddress { .v4(sAddr) }

        static func fromIPv6(_ addr: in6_addr) -> EndpointAddress {
            var raw = addr
            return withUnsafeBytes(of: &raw) { bytes in
                guard bytes.count == 16 else { return .unspecified }
                let isMappedV4 = (0..<10).allSatisfy { bytes[$0] == 0 } && bytes[10] == 0xff && bytes[11] == 0xff
                if isMappedV4 {
                    var v4: UInt32 = 0
                    withUnsafeMutableBytes(of: &v4) { dst in
                        dst.copyBytes(from: bytes[12..<16])
                    }
                    return .v4(v4)
                }
                var hi: UInt64 = 0, lo: UInt64 = 0
                withUnsafeMutableBytes(of: &hi) { $0.copyBytes(from: bytes[0..<8]) }
                withUnsafeMutableBytes(of: &lo) { $0.copyBytes(from: bytes[8..<16]) }
                return .v6(hi, lo)
            }
        }
    }

    struct TCPSocket: Sendable, Equatable {
        var pid: pid_t
        var localPort: Int
        var remotePort: Int
        var listening: Bool
        var established: Bool
        var localAddress: EndpointAddress
        var remoteAddress: EndpointAddress

        init(pid: pid_t, localPort: Int, remotePort: Int, listening: Bool, established: Bool,
             localAddress: EndpointAddress = .unspecified, remoteAddress: EndpointAddress = .unspecified) {
            self.pid = pid
            self.localPort = localPort
            self.remotePort = remotePort
            self.listening = listening
            self.established = established
            self.localAddress = localAddress
            self.remoteAddress = remoteAddress
        }

        /// True when `self` is the accepted remote end of `client`'s established TCP 4-tuple.
        func matchesAcceptedPeer(of client: TCPSocket) -> Bool {
            guard established, pid != client.pid,
                  localPort == client.remotePort, remotePort == client.localPort else { return false }
            let localMatches = localAddress == .unspecified || client.remoteAddress == .unspecified
                || localAddress == client.remoteAddress
            let remoteMatches = remoteAddress == .unspecified || client.localAddress == .unspecified
                || remoteAddress == client.localAddress
            return localMatches && remoteMatches
        }
    }

    /// Per-host single-flight + short-TTL coalescer for full-UID `libproc` TCP socket scans, plus
    /// last-verified listener PIDs per port for live targeted `verifyAccepted` checks.
    ///
    /// Full-UID `tcpSockets()` walks every process of this UID (~1,900 PIDs / ~22,000 FDs on a busy
    /// Mac, ~13-33 ms per scan). Coalescing concurrent callers avoids `2 * N` parallel kernel scans
    /// when `N` agent panes open or reconnect simultaneously, while preserving every `cx-fcaq`
    /// security invariant:
    /// - `verifyListener` shares a single-flight / short-TTL scan (250 ms) and forces a fresh rescan
    ///   if a cached snapshot found no listener (so a newly bound daemon is never falsely refused).
    /// - `verifyAccepted` first scans `getpid()` + the verified listener PID(s) LIVE (~0.01 ms) and
    ///   matches the full TCP 4-tuple; any miss falls back to a fresh post-connect coalesced full scan,
    ///   which takes over what was just read, so one check reads no process twice.
    final class TCPSocketScanCache: Sendable {
        static let defaultListenerTTL: Duration = .milliseconds(250)
        private static let maxTrackedPorts = 64

        struct Snapshot: Sendable {
            let startedAt: ContinuousClock.Instant
            let completedAt: ContinuousClock.Instant
            let sockets: [TCPSocket]
        }

        struct ScanResult: Sendable {
            let sockets: [TCPSocket]
            let wasCached: Bool
        }

        private struct InFlight {
            let startedAt: ContinuousClock.Instant
            var waiters: [CheckedContinuation<Snapshot, Never>]
        }

        private struct State {
            var lastSnapshot: Snapshot?
            var inFlight: InFlight?
            var verifiedListeners: [Int: Set<pid_t>] = [:]
        }

        private let state = Mutex(State())
        let listenerTTL: Duration
        let now: @Sendable () -> ContinuousClock.Instant
        private let fullScan: @Sendable ([pid_t: [TCPSocket]]) -> [TCPSocket]
        private let pidScan: @Sendable (pid_t) -> [TCPSocket]

        init(listenerTTL: Duration = TCPSocketScanCache.defaultListenerTTL,
             now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
             fullScan: @escaping @Sendable ([pid_t: [TCPSocket]]) -> [TCPSocket] = { AcpmuxServerPeer.tcpSockets(known: $0) },
             pidScan: @escaping @Sendable (pid_t) -> [TCPSocket] = { AcpmuxServerPeer.tcpSockets(of: $0) }) {
            self.listenerTTL = listenerTTL
            self.now = now
            self.fullScan = fullScan
            self.pidScan = pidScan
        }

        private enum ListenerDecision { case cached(Snapshot), lead, join }

        /// Returns a cached snapshot when within `maxAge` (default ``listenerTTL``), or coalesces
        /// onto an in-flight scan / leads one fresh full scan.
        @concurrent func listenerSnapshot(maxAge: Duration? = nil) async -> ScanResult {
            let ttl = maxAge ?? listenerTTL
            let current = now()
            let decision: ListenerDecision = state.withLock { state in
                if let cached = state.lastSnapshot, ttl > .zero, current - cached.completedAt <= ttl {
                    return .cached(cached)
                }
                if state.inFlight != nil { return .join }
                state.inFlight = InFlight(startedAt: current, waiters: [])
                return .lead
            }
            switch decision {
            case .cached(let cached):
                return ScanResult(sockets: cached.sockets, wasCached: true)
            case .lead:
                let snap = completeLeaderScan(startedAt: current)
                return ScanResult(sockets: snap.sockets, wasCached: false)
            case .join:
                let snap = await joinOrLeadScan(minStartedAt: nil)
                return ScanResult(sockets: snap.sockets, wasCached: false)
            }
        }

        /// Returns a snapshot guaranteed to have started at or after `minStartedAt`. Concurrent
        /// callers waiting for post-connect scans coalesce onto a single fresh scan. `known`: the
        /// sockets of the processes the caller read since `minStartedAt`; a scan it leads takes
        /// them over, and counts as started then.
        @concurrent func freshSnapshot(minStartedAt: ContinuousClock.Instant,
                                       known: [pid_t: [TCPSocket]] = [:]) async -> [TCPSocket] {
            for _ in 0..<4 {
                let snap = await joinOrLeadScan(minStartedAt: minStartedAt, known: known)
                if snap.startedAt >= minStartedAt { return snap.sockets }
            }
            let startedAt = known.isEmpty ? now() : minStartedAt
            let sockets = fullScan(known)
            let snap = Snapshot(startedAt: startedAt, completedAt: now(), sockets: sockets)
            state.withLock { state in
                if state.lastSnapshot.map({ $0.startedAt <= startedAt }) ?? true {
                    state.lastSnapshot = snap
                }
            }
            return sockets
        }

        @concurrent private func joinOrLeadScan(minStartedAt: ContinuousClock.Instant?,
                                                known: [pid_t: [TCPSocket]] = [:]) async -> Snapshot {
            await withCheckedContinuation { (continuation: CheckedContinuation<Snapshot, Never>) in
                let startedAsLeader: ContinuousClock.Instant? = state.withLock { state in
                    if let minStartedAt, let cached = state.lastSnapshot, cached.startedAt >= minStartedAt {
                        continuation.resume(returning: cached)
                        return nil
                    }
                    if state.inFlight != nil {
                        state.inFlight?.waiters.append(continuation)
                        return nil
                    }
                    let startedAt = known.isEmpty ? now() : minStartedAt ?? now()
                    state.inFlight = InFlight(startedAt: startedAt, waiters: [continuation])
                    return startedAt
                }
                if let startedAt = startedAsLeader {
                    _ = completeLeaderScan(startedAt: startedAt, known: known)
                }
            }
        }

        private func completeLeaderScan(startedAt: ContinuousClock.Instant,
                                        known: [pid_t: [TCPSocket]] = [:]) -> Snapshot {
            let sockets = fullScan(known)
            let snap = Snapshot(startedAt: startedAt, completedAt: now(), sockets: sockets)
            let waiters: [CheckedContinuation<Snapshot, Never>] = state.withLock { state in
                state.lastSnapshot = snap
                let pending = state.inFlight?.waiters ?? []
                state.inFlight = nil
                return pending
            }
            for waiter in waiters { waiter.resume(returning: snap) }
            return snap
        }

        func scanPID(_ pid: pid_t) -> [TCPSocket] { pidScan(pid) }

        func verifiedListeners(for port: Int) -> Set<pid_t> {
            state.withLock { $0.verifiedListeners[port] ?? [] }
        }

        func noteVerifiedListeners(port: Int, pids: Set<pid_t>) {
            guard !pids.isEmpty else { return }
            state.withLock { state in
                if state.verifiedListeners[port] == nil, state.verifiedListeners.count >= Self.maxTrackedPorts {
                    state.verifiedListeners.removeAll(keepingCapacity: true)
                }
                state.verifiedListeners[port] = pids
            }
        }
    }

    /// Whether every same-uid process that listens on TCP `port` is the acpmux this app runs
    /// (cx-fcaq): the pane's WebSocket has no peer credential, so before it connects the app
    /// finds the port's listeners (a libproc scan of this user's processes' sockets) and checks
    /// each one as ``check(descriptor:executable:)`` checks a unix peer. No listener, or any
    /// other one, refuses (logged once per port).
    @concurrent static func verifyListener(port: Int, executable: URL,
                                           scanCache: TCPSocketScanCache? = nil) async -> Bool {
        guard let scanCache else {
            let owners = tcpSockets().filter { $0.listening && $0.localPort == port }.map(\.pid)
            return judge(owners, executable: executable, what: "listener on port \(port)")
        }
        let result = await scanCache.listenerSnapshot()
        var owners = result.sockets.filter { $0.listening && $0.localPort == port }.map(\.pid)
        if owners.isEmpty, result.wasCached {
            let fresh = await scanCache.freshSnapshot(minStartedAt: scanCache.now())
            owners = fresh.filter { $0.listening && $0.localPort == port }.map(\.pid)
        }
        let ok = judge(owners, executable: executable, what: "listener on port \(port)")
        if ok { scanCache.noteVerifiedListeners(port: port, pids: Set(owners)) }
        return ok
    }

    /// After the pane connected (cx-fcaq): the process that holds the accepted end of each of
    /// this process's connections to `port` (local port `port`, remote port = ours) is the
    /// acpmux this app runs, so the scan before connecting and the connect are not separated.
    /// Nil: refused. Otherwise whether the accepted end is this app's own acpmux or another
    /// cmux install's (the pane then says its allows stay with that app).
    @concurrent static func verifyAccepted(port: Int, executable: URL,
                                           scanCache: TCPSocketScanCache? = nil) async -> Match? {
        let me = getpid()
        if let scanCache {
            let requestedAt = scanCache.now()
            var known = [me: scanCache.scanPID(me)]
            let ours = known[me, default: []].filter { $0.established && $0.remotePort == port }
            guard !ours.isEmpty else {
                _ = judge([], executable: executable, what: "accepted end on port \(port)")
                return nil
            }
            // Live targeted fast path: scan only verified listener PIDs + known foreign daemons.
            // TCP 4-tuple (localIP, localPort, remoteIP, remotePort) uniquely identifies the peer.
            var candidates = scanCache.verifiedListeners(for: port)
            candidates.formUnion(foreignDaemons.withLock { Set($0.keys) })
            candidates.remove(me)
            if !candidates.isEmpty {
                var candidateSockets: [TCPSocket] = []
                for pid in candidates {
                    let sockets = scanCache.scanPID(pid)
                    known[pid] = sockets
                    candidateSockets += sockets
                }
                if let owners = acceptedOwners(for: ours, among: candidateSockets) {
                    return judgeAccepted(owners, port: port, executable: executable)
                }
            }
            // Fallback: daemon restarted onto a new PID or an unknown process accepted the socket.
            let all = await scanCache.freshSnapshot(minStartedAt: requestedAt, known: known)
            let freshOurs = all.filter { $0.pid == me && $0.established && $0.remotePort == port }
            let owners = acceptedOwners(for: freshOurs, among: all) ?? []
            guard let match = judgeAccepted(owners, port: port, executable: executable) else { return nil }
            scanCache.noteVerifiedListeners(port: port, pids: Set(owners))
            return match
        }
        let all = tcpSockets()
        let ours = all.filter { $0.pid == me && $0.established && $0.remotePort == port }
        let owners = acceptedOwners(for: ours, among: all) ?? []
        return judgeAccepted(owners, port: port, executable: executable)
    }

    static func acceptedOwners(for ours: [TCPSocket], among pool: [TCPSocket]) -> [pid_t]? {
        guard !ours.isEmpty else { return nil }
        var owners: [pid_t] = []
        for client in ours {
            let peers = pool.filter { $0.matchesAcceptedPeer(of: client) }
            if peers.isEmpty { return nil }
            owners += peers.map(\.pid)
        }
        return owners
    }

    private static func judgeAccepted(_ owners: [pid_t], port: Int, executable: URL) -> Match? {
        guard judge(owners, executable: executable, what: "accepted end on port \(port)") else { return nil }
        let wanted = executable.resolvingSymlinksInPath().path
        let foreign = owners.contains { pid in
            guard let path = executablePath(pid: pid) else { return true }
            return URL(fileURLWithPath: path).resolvingSymlinksInPath().path != wanted
        }
        return foreign ? .foreign : .own
    }

    /// This user's processes' TCP sockets (libproc). A process in `known` is not read again.
    static func tcpSockets(known: [pid_t: [TCPSocket]] = [:]) -> [TCPSocket] {
        let uid = getuid()
        let needed = proc_listpids(UInt32(PROC_UID_ONLY), uid, nil, 0)
        guard needed > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(needed) / MemoryLayout<pid_t>.size + 32)
        let filled = pids.withUnsafeMutableBytes { bytes in
            proc_listpids(UInt32(PROC_UID_ONLY), uid, bytes.baseAddress, Int32(bytes.count))
        }
        var out: [TCPSocket] = []
        for pid in pids.prefix(Int(filled) / MemoryLayout<pid_t>.size) where pid > 0 {
            out += known[pid] ?? tcpSockets(of: pid)
        }
        return out
    }

    static func tcpSockets(of pid: pid_t) -> [TCPSocket] {
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else { return [] }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / stride + 8)
        let filled = fds.withUnsafeMutableBytes { buffer in
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buffer.baseAddress, Int32(buffer.count))
        }
        var out: [TCPSocket] = []
        for fd in fds.prefix(Int(filled) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var info = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
                  info.psi.soi_kind == Int32(SOCKINFO_TCP) else { continue }
            let tcp = info.psi.soi_proto.pri_tcp
            let ini = tcp.tcpsi_ini
            let localAddress: EndpointAddress
            let remoteAddress: EndpointAddress
            if (ini.insi_vflag & UInt8(INI_IPV4)) != 0 {
                localAddress = .fromIPv4(ini.insi_laddr.ina_46.i46a_addr4.s_addr)
                remoteAddress = .fromIPv4(ini.insi_faddr.ina_46.i46a_addr4.s_addr)
            } else if (ini.insi_vflag & UInt8(INI_IPV6)) != 0 {
                localAddress = .fromIPv6(ini.insi_laddr.ina_6)
                remoteAddress = .fromIPv6(ini.insi_faddr.ina_6)
            } else {
                localAddress = .unspecified
                remoteAddress = .unspecified
            }
            // The ports are in network byte order in the low 16 bits.
            let port = { (raw: Int32) in Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: raw))) }
            out.append(TCPSocket(pid: pid, localPort: port(ini.insi_lport), remotePort: port(ini.insi_fport),
                                 listening: tcp.tcpsi_state == Int32(TSI_S_LISTEN),
                                 established: tcp.tcpsi_state == Int32(TSI_S_ESTABLISHED),
                                 localAddress: localAddress, remoteAddress: remoteAddress))
        }
        return out
    }
}

nonisolated protocol TCPSocketScanCacheProviding: Sendable {
    var tcpSocketScanCache: AcpmuxServerPeer.TCPSocketScanCache? { get }
}

nonisolated extension AcpmuxHost: TCPSocketScanCacheProviding {
    var tcpSocketScanCache: AcpmuxServerPeer.TCPSocketScanCache? { tcpSocketScans }
}

nonisolated extension AcpmuxChiefSessionRouter: TCPSocketScanCacheProviding {
    var tcpSocketScanCache: AcpmuxServerPeer.TCPSocketScanCache? {
        (local as? any TCPSocketScanCacheProviding)?.tcpSocketScanCache
            ?? (chief as? any TCPSocketScanCacheProviding)?.tcpSocketScanCache
    }
}
