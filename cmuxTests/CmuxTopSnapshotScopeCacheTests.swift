import Testing
import Foundation
import Darwin
@testable import CmuxFoundation
#if canImport(cmux_DEV)
@testable import cmux_DEV
#else
@testable import cmux
#endif

/// Native probe contract; cross-census scope caching is covered by the shared
/// snapshot tests, including same-PID exec and bounded diagnostic reuse.
struct CmuxTopSnapshotScopeCacheTests {
    @Test func liveProcessScopeProbeResolves() throws {
        let pid = Int(Darwin.getpid())
        var info = proc_bsdinfo()
        let expectedSize = MemoryLayout<proc_bsdinfo>.stride
        let size = proc_pidinfo(pid_t(pid), PROC_PIDTBSDINFO, 0, &info, Int32(expectedSize))
        try #require(size == expectedSize)
        let cacheKey = CmuxTopProcessSnapshot.scopeCacheKey(from: info)

        let result = CmuxTopProcessSnapshot.cmuxScopeProbe(for: pid, expectedCacheKey: cacheKey)

        switch result {
        case .resolved:
            break
        case .unavailable:
            Issue.record("live process probe should resolve, even when it has no cmux scope")
        }
    }

    @Test func processMatchesKeyRejectsAnotherStartTime() throws {
        let pid = Int(Darwin.getpid())
        let entry = try #require(DarwinProcessTableEntry.read(pid: pid_t(pid)))
        let key = CmuxTopProcessScopeCacheKey(pid: pid, startSeconds: Int(entry.startSeconds), startMicroseconds: Int(entry.startMicroseconds))
        let reused = CmuxTopProcessScopeCacheKey(pid: pid, startSeconds: key.startSeconds, startMicroseconds: key.startMicroseconds + 1)
        #expect(CmuxTopProcessSnapshot.processMatchesKey(pid, key))
        #expect(!CmuxTopProcessSnapshot.processMatchesKey(pid, reused))
    }

    /// The root `login` heading each terminal is refused by libproc; its identity
    /// must still match, or its scope probe reads as unavailable.
    @Test func processMatchesKeyReadsAnotherUsersProcess() throws {
        try #require(geteuid() != 0)
        let launchd: Int = 1
        let kernel = try #require(DarwinProcessTableEntry.kernelEntry(pid: pid_t(launchd)))
        let key = CmuxTopProcessScopeCacheKey(pid: launchd, startSeconds: Int(kernel.startSeconds), startMicroseconds: Int(kernel.startMicroseconds))
        #expect(CmuxTopProcessSnapshot.processMatchesKey(launchd, key))
    }

    @Test func processMatchesKeyStillMatchesAZombie() throws {
        var child: pid_t = 0
        let argv: [UnsafeMutablePointer<CChar>?] = [strdup("/usr/bin/true"), nil]
        defer { argv.forEach { free($0) } }
        try #require(posix_spawn(&child, "/usr/bin/true", nil, nil, argv, environ) == 0)
        defer { waitpid(child, nil, 0) }
        var zombie: DarwinProcessTableEntry?
        for _ in 0..<2_500 {
            if let entry = DarwinProcessTableEntry.kernelEntry(pid: child), entry.isZombie { zombie = entry; break }
            usleep(2_000)
        }
        let entry = try #require(zombie)
        let key = CmuxTopProcessScopeCacheKey(pid: Int(child), startSeconds: Int(entry.startSeconds), startMicroseconds: Int(entry.startMicroseconds))
        #expect(CmuxTopProcessSnapshot.processMatchesKey(Int(child), key))
    }

}
