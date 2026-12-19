import CmuxFoundation
import Testing
import Foundation
import Darwin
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

    /// The real kernel reads end to end: a live process that names its pane
    /// must be attributed to it, or the pane's session looks stopped. The pane
    /// comes from a hook monitor's arguments because macOS hides the
    /// environment of its own binaries.
    @Test func realCensusAttributesALiveChildToItsPane() throws {
        let workspaceID = UUID(), surfaceID = UUID()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-live-census-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // bash runs this file as `cmux hooks codex monitor …` until stdin closes.
        try Data("echo ready; read -r _\n".utf8).write(to: directory.appendingPathComponent("hooks"))
        let child = Process(), input = Pipe(), output = Pipe()
        child.executableURL = URL(fileURLWithPath: "/bin/bash")
        child.currentDirectoryURL = directory
        child.arguments = ["-c", "exec -a cmux /bin/bash hooks codex monitor --workspace \(workspaceID) --surface \(surfaceID)"]
        child.standardInput = input
        child.standardOutput = output
        try child.run()
        defer { child.terminate() }
        #expect(output.fileHandleForReading.availableData == Data("ready\n".utf8))

        let sampler = CmuxTopProcessSampler()
        let census = try sampler.enrich(sampler.capture(), fields: [.details, .scope]).snapshot
        let process = try #require(census.process(pid: Int(child.processIdentifier)))
        #expect(process.cmuxWorkspaceID == workspaceID)
        #expect(process.cmuxSurfaceID == surfaceID)
        #expect(process.path == "/bin/bash")
        // Another user's process stays in the topology: launchd heads every chain.
        #expect(census.process(pid: 1)?.processIdentity == AgentPIDProcessIdentity(pid: 1))
    }

}
