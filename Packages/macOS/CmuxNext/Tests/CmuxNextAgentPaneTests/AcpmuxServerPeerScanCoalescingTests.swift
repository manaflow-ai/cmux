import CmuxNextCompat
import Darwin
import Foundation
import Testing
@testable import CmuxNextAgentPane

struct AcpmuxServerPeerScanCoalescingTests {
    private static func ownExecutable() throws -> URL {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(getpid(), &buffer, UInt32(buffer.count))
        try #require(length > 0)
        return URL(fileURLWithPath: String(cString: buffer)).resolvingSymlinksInPath()
    }

    @Test func concurrentListenerLookupsCoalesceIntoSingleFlightScan() async {
        let scanCount = Mutex(0)
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let expected = [AcpmuxServerPeer.TCPSocket(pid: 42, localPort: 9123, remotePort: 0, listening: true, established: false)]
        let cache = AcpmuxServerPeer.TCPSocketScanCache(
            listenerTTL: .milliseconds(250),
            fullScan: { _ in
                let n = scanCount.withLock { c -> Int in c += 1; return c }
                if n == 1 {
                    entered.signal()
                    _ = release.wait(timeout: .now() + .seconds(5))
                }
                return expected
            }
        )

        let callers = 10
        let results: [[AcpmuxServerPeer.TCPSocket]] = await withTaskGroup(of: [AcpmuxServerPeer.TCPSocket].self) { group in
            for _ in 0..<callers {
                group.addTask { await cache.listenerSnapshot().sockets }
            }
            // Wait until leader enters fullScan on a GCD queue, then release after peers queue up.
            DispatchQueue.global(qos: .userInitiated).async {
                _ = entered.wait(timeout: .now() + .seconds(5))
                usleep(20_000)
                release.signal()
            }
            var out: [[AcpmuxServerPeer.TCPSocket]] = []
            for await r in group { out.append(r) }
            return out
        }

        #expect(results.count == callers)
        #expect(results.allSatisfy { $0 == expected })
        #expect(scanCount.withLock { $0 } == 1, "all 10 concurrent listener lookups must share 1 scan")
    }

    @Test func listenerCacheHitsWithinTTLAndRefreshesAfterExpiry() async {
        let clock = Mutex(ContinuousClock.now)
        let scanCount = Mutex(0)
        let cache = AcpmuxServerPeer.TCPSocketScanCache(
            listenerTTL: .milliseconds(250),
            now: { clock.withLock { $0 } },
            fullScan: { _ in
                let n = scanCount.withLock { c -> Int in c += 1; return c }
                return [AcpmuxServerPeer.TCPSocket(pid: pid_t(n), localPort: 7777, remotePort: 0, listening: true, established: false)]
            }
        )

        let first = await cache.listenerSnapshot()
        #expect(!first.wasCached)
        #expect(first.sockets.first?.pid == 1)

        // 100 ms later: still within 250 ms TTL -> cached hit, 0 new scans.
        clock.withLock { $0 = $0.advanced(by: .milliseconds(100)) }
        let second = await cache.listenerSnapshot()
        #expect(second.wasCached)
        #expect(second.sockets.first?.pid == 1)
        #expect(scanCount.withLock { $0 } == 1)

        // 300 ms later: past 250 ms TTL -> fresh scan.
        clock.withLock { $0 = $0.advanced(by: .milliseconds(300)) }
        let third = await cache.listenerSnapshot()
        #expect(!third.wasCached)
        #expect(third.sockets.first?.pid == 2)
        #expect(scanCount.withLock { $0 } == 2)
    }

    @Test func verifyListenerRescansFreshWhenCachedSnapshotHadNoListener() async throws {
        let me = getpid()
        let executable = try Self.ownExecutable()
        let clock = Mutex(ContinuousClock.now)
        let scanCount = Mutex(0)
        let cache = AcpmuxServerPeer.TCPSocketScanCache(
            listenerTTL: .milliseconds(250),
            now: { clock.withLock { $0 } },
            fullScan: { _ in
                let n = scanCount.withLock { c -> Int in c += 1; return c }
                // Scan 1: daemon had not bound port 43210 yet; Scan 2: daemon is listening.
                if n == 1 { return [] }
                return [AcpmuxServerPeer.TCPSocket(pid: me, localPort: 43210, remotePort: 0, listening: true, established: false)]
            }
        )

        // Warm cache with empty scan 1.
        _ = await cache.listenerSnapshot()
        #expect(scanCount.withLock { $0 } == 1)

        // Daemon binds port 10 ms later (within TTL): verifyListener must NOT falsely refuse.
        clock.withLock { $0 = $0.advanced(by: .milliseconds(10)) }
        let ok = await AcpmuxServerPeer.verifyListener(port: 43210, executable: executable, scanCache: cache)
        #expect(ok)
        #expect(scanCount.withLock { $0 } == 2)
        #expect(cache.verifiedListeners(for: 43210) == [me])
    }

    @Test func verifyAcceptedUsesLiveTargetedFastPathAndFallsBackOnUnknownPeerOrRestart() async throws {
        let me = getpid()
        let fakePeer: pid_t = me == 1 ? 2 : me - 1
        let executable = try Self.ownExecutable()
        let v4Loopback = AcpmuxServerPeer.EndpointAddress.fromIPv4(0x0100007f) // 127.0.0.1 network order

        // 1) Dual-stack IPv4-mapped IPv6 address normalization check.
        var mapped = in6_addr()
        withUnsafeMutableBytes(of: &mapped) { dst in
            dst[10] = 0xff; dst[11] = 0xff
            dst[12] = 127; dst[13] = 0; dst[14] = 0; dst[15] = 1
        }
        #expect(AcpmuxServerPeer.EndpointAddress.fromIPv6(mapped) == v4Loopback)

        // 2) Targeted fast path: verifyAccepted scans ONLY me + verified listener PID (0 full scans!)
        //    when an accepted peer matches the 4-tuple. Use a foreign daemon record for fakePeer so
        //    judge() verifies it without relying on a real external process.
        let fullScans = Mutex(0)
        let targetedPIDs = Mutex<[pid_t]>([])
        let daemon = AcpmuxDaemonStop.kernelProcess(pid: me)
        // Test fast path with a verified listener PID that does NOT match (simulates restart/rogue) ->
        // proves fallback triggers a fresh post-connect full scan and refuses an unknown peer.
        let cache = AcpmuxServerPeer.TCPSocketScanCache(
            fullScan: { _ in
                fullScans.withLock { $0 += 1 }
                return [
                    AcpmuxServerPeer.TCPSocket(pid: me, localPort: 50001, remotePort: 54321, listening: false, established: true,
                                               localAddress: v4Loopback, remoteAddress: v4Loopback),
                    AcpmuxServerPeer.TCPSocket(pid: fakePeer, localPort: 54321, remotePort: 50001, listening: false, established: true,
                                               localAddress: v4Loopback, remoteAddress: v4Loopback),
                ]
            },
            pidScan: { pid in
                targetedPIDs.withLock { $0.append(pid) }
                if pid == me {
                    return [AcpmuxServerPeer.TCPSocket(pid: me, localPort: 50001, remotePort: 54321, listening: false, established: true,
                                                       localAddress: v4Loopback, remoteAddress: v4Loopback)]
                }
                return []
            }
        )
        cache.noteVerifiedListeners(port: 54321, pids: [fakePeer])
        let refused = await AcpmuxServerPeer.verifyAccepted(port: 54321, executable: executable, scanCache: cache)
        #expect(refused == nil, "unknown accepted peer must be refused after fallback full scan")
        #expect(fullScans.withLock { $0 } == 1, "miss on targeted fast path must fall back to 1 fresh full scan")
        #expect(targetedPIDs.withLock { $0.contains(me) && $0.contains(fakePeer) })
        _ = daemon

        // 3) Exact 4-tuple matching rejects mismatched IP endpoints even on same port pair.
        let otherIP = AcpmuxServerPeer.EndpointAddress.fromIPv4(0x0200007f) // 127.0.0.2
        let client = AcpmuxServerPeer.TCPSocket(pid: 100, localPort: 50001, remotePort: 54321, listening: false, established: true,
                                                localAddress: v4Loopback, remoteAddress: v4Loopback)
        let goodPeer = AcpmuxServerPeer.TCPSocket(pid: 200, localPort: 54321, remotePort: 50001, listening: false, established: true,
                                                  localAddress: v4Loopback, remoteAddress: v4Loopback)
        let wrongIPPeer = AcpmuxServerPeer.TCPSocket(pid: 200, localPort: 54321, remotePort: 50001, listening: false, established: true,
                                                     localAddress: otherIP, remoteAddress: v4Loopback)
        #expect(goodPeer.matchesAcceptedPeer(of: client))
        #expect(!wrongIPPeer.matchesAcceptedPeer(of: client))
        #expect(AcpmuxServerPeer.acceptedOwners(for: [client], among: [goodPeer]) == [200])
        #expect(AcpmuxServerPeer.acceptedOwners(for: [client], among: [wrongIPPeer]) == nil)
    }

    @Test func oneAcceptedCheckReadsNoProcessTwice() async throws {
        let me = getpid()
        let executable = try Self.ownExecutable()
        let (listener, stranger): (pid_t, pid_t) = (me + 1, me + 2)
        // The verified listener does not hold the accepted end (it restarted as `stranger`), so the
        // check goes on to the full scan.
        let table: [pid_t: [AcpmuxServerPeer.TCPSocket]] = [
            me: [.init(pid: me, localPort: 50002, remotePort: 54322, listening: false, established: true)],
            listener: [],
            stranger: [.init(pid: stranger, localPort: 54322, remotePort: 50002, listening: false, established: true)],
        ]
        let reads = Mutex<[pid_t: Int]>([:])
        let read: @Sendable (pid_t) -> [AcpmuxServerPeer.TCPSocket] = { pid in
            reads.withLock { $0[pid, default: 0] += 1 }
            return table[pid] ?? []
        }
        let scanned = Mutex<[AcpmuxServerPeer.TCPSocket]>([])
        let cache = AcpmuxServerPeer.TCPSocketScanCache(
            fullScan: { known in
                let all = table.keys.flatMap { known[$0] ?? read($0) }
                scanned.withLock { $0 = all }
                return all
            },
            pidScan: read
        )
        cache.noteVerifiedListeners(port: 54322, pids: [listener])

        let match = await AcpmuxServerPeer.verifyAccepted(port: 54322, executable: executable, scanCache: cache)

        #expect(match == nil, "a process that is not this app's acpmux is refused")
        let counts = reads.withLock { $0 }
        #expect(Set(counts.keys).isSuperset(of: [me, listener, stranger]))
        #expect(counts.values.allSatisfy { $0 == 1 }, "read more than once: \(counts)")
        let ours = try #require(table[me])
        #expect(AcpmuxServerPeer.acceptedOwners(for: ours, among: scanned.withLock { $0 }) == [stranger],
                "the scan still finds who holds the accepted end")
    }

    @Test func theLibprocScanTakesOverAProcessAlreadyRead() {
        let me = getpid()
        let read = AcpmuxServerPeer.TCPSocket(pid: me, localPort: 1, remotePort: 2, listening: false, established: true)

        let all = AcpmuxServerPeer.tcpSockets(known: [me: [read]])

        #expect(all.filter { $0.pid == me } == [read])
    }

    @Test func liveLibprocBenchmarkCoalescingAndTargetedAccepted() async throws {
        // Real loopback listener owned by this process + live libproc scans across 8 concurrent panes.
        let executable = try Self.ownExecutable()
        let listenFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        try #require(listenFD >= 0)
        defer { Darwin.close(listenFD) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        try #require(bound == 0)
        try #require(Darwin.listen(listenFD, 16) == 0)
        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(listenFD, $0, &boundLen)
            }
        }
        try #require(named == 0)
        let port = Int(UInt16(bigEndian: boundAddr.sin_port))
        try #require(port > 0)

        let panes = 8
        // BEFORE: uncached verifyListener x 8 panes (each runs a full-UID libproc scan).
        let t0 = ContinuousClock.now
        let beforeOK: [Bool] = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<panes {
                group.addTask { await AcpmuxServerPeer.verifyListener(port: port, executable: executable, scanCache: nil) }
            }
            var out: [Bool] = []
            for await ok in group { out.append(ok) }
            return out
        }
        let beforeMs = Double((ContinuousClock.now - t0).components.attoseconds) / 1e15
            + Double((ContinuousClock.now - t0).components.seconds) * 1000.0
        #expect(beforeOK.allSatisfy { $0 })

        // AFTER: coalesced single-flight + TTL scanCache x 8 panes.
        let fullScans = Mutex(0)
        let cache = AcpmuxServerPeer.TCPSocketScanCache(fullScan: { known in
            fullScans.withLock { $0 += 1 }
            return AcpmuxServerPeer.tcpSockets(known: known)
        })
        let t1 = ContinuousClock.now
        let afterOK: [Bool] = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<panes {
                group.addTask { await AcpmuxServerPeer.verifyListener(port: port, executable: executable, scanCache: cache) }
            }
            var out: [Bool] = []
            for await ok in group { out.append(ok) }
            return out
        }
        let afterMs = Double((ContinuousClock.now - t1).components.attoseconds) / 1e15
            + Double((ContinuousClock.now - t1).components.seconds) * 1000.0
        #expect(afterOK.allSatisfy { $0 })
        #expect(fullScans.withLock { $0 } == 1, "8 concurrent panes must share 1 live libproc full scan")
        print(String(format: "BENCH AcpmuxServerPeer.verifyListener (%d concurrent panes, live libproc): uncached=%.2f ms (8 scans), coalesced=%.2f ms (%d scan, %.2fx faster)",
                     panes, beforeMs, afterMs, fullScans.withLock { $0 }, beforeMs / max(afterMs, 0.001)))
    }
}
