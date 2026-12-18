import Darwin
import Foundation
import Testing
@testable import CmuxFoundation

/// The libproc fast path must report exactly what the kernel process table
/// reports, for every kind of process the census meets.
struct DarwinProcessTableEntryTests {
    @Test func ownProcessMatchesTheKernelRow() throws {
        let pid = getpid()
        let fast = try #require(DarwinProcessTableEntry.libprocEntry(pid: pid))
        #expect(fast == DarwinProcessTableEntry.kernelEntry(pid: pid))
        #expect(DarwinProcessTableEntry.read(pid: pid) == fast)
        #expect(!fast.isZombie)
    }

    @Test func runningChildMatchesTheKernelRow() throws {
        let child = try spawn("/bin/sleep", "30")
        defer { kill(child, SIGKILL); waitpid(child, nil, 0) }
        let fast = try #require(DarwinProcessTableEntry.libprocEntry(pid: child))
        #expect(fast == DarwinProcessTableEntry.kernelEntry(pid: child))
        #expect(fast.parentPID == getpid())
        #expect(!fast.isZombie)
    }

    @Test func processOwnedByAnotherUserFallsBackToTheKernelRow() throws {
        try #require(geteuid() != 0)
        let launchd: pid_t = 1
        #expect(DarwinProcessTableEntry.libprocEntry(pid: launchd) == nil)
        let kernel = try #require(DarwinProcessTableEntry.kernelEntry(pid: launchd))
        #expect(DarwinProcessTableEntry.read(pid: launchd) == kernel)
    }

    @Test func zombieIsReportedAsAZombie() throws {
        let child = try spawn("/usr/bin/true")
        defer { waitpid(child, nil, 0) }
        let kernel = try waitUntilZombie(child)
        #expect(kernel.isZombie)
        #expect(DarwinProcessTableEntry.read(pid: child) == kernel)
    }

    @Test func exitedProcessHasNoRow() throws {
        let child = try spawn("/usr/bin/true")
        waitpid(child, nil, 0)
        #expect(DarwinProcessTableEntry.read(pid: child) == nil)
    }

    @Test func everyListedProcessMatchesTheKernelRow() {
        var compared = 0
        var mismatches: [pid_t] = []
        for pid in listedPIDs() {
            guard let fast = DarwinProcessTableEntry.libprocEntry(pid: pid) else { continue }
            compared += 1
            guard fast != DarwinProcessTableEntry.kernelEntry(pid: pid) else { continue }
            // A PID that exited or was reused between the two reads differs for
            // a moment; a real divergence is still there when both are read again.
            let again = DarwinProcessTableEntry.libprocEntry(pid: pid)
            if again != nil, again != DarwinProcessTableEntry.kernelEntry(pid: pid) { mismatches.append(pid) }
        }
        #expect(compared > 0)
        #expect(mismatches.isEmpty)
    }

    private func spawn(_ path: String, _ arguments: String...) throws -> pid_t {
        var pid: pid_t = 0
        let argv = ([path] + arguments).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        let status = posix_spawn(&pid, path, nil, nil, argv, environ)
        try #require(status == 0)
        return pid
    }

    private func waitUntilZombie(_ pid: pid_t) throws -> DarwinProcessTableEntry {
        for _ in 0..<2_500 {
            if let entry = DarwinProcessTableEntry.kernelEntry(pid: pid), entry.isZombie { return entry }
            usleep(2_000)
        }
        Issue.record("child \(pid) never became a zombie")
        throw CancellationError()
    }

    private func listedPIDs() -> [pid_t] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let listed = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        return Array(pids.prefix(Int(max(0, listed)))).filter { $0 > 0 }
    }
}
