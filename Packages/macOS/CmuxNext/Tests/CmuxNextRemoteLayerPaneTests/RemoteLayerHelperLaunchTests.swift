@testable import CmuxNextRemoteLayerPane
import Darwin
import Foundation
import Testing

/// A helper as cmux really starts it (``RemoteLayerHelperLauncher``): a process of its own in every sense macOS
/// checks, so nothing cmux may do (its privacy grants) passes to the helper.
@Suite(.serialized)
nonisolated struct RemoteLayerHelperLaunchTests {
    /// A started helper's process: killed and reaped when the test ends.
    nonisolated final class Started: Sendable {
        let handle: RemoteLayerHelperHandle

        init(_ source: RemoteLayerHelperSource) async throws {
            handle = try await RemoteLayerHelperLauncher().start(source)
        }

        deinit {
            Darwin.close(handle.fd)
            Darwin.kill(handle.pid, SIGKILL)
            var status: Int32 = 0
            while waitpid(handle.pid, &status, 0) < 0, errno == EINTR {}
        }
    }

    /// The process macOS holds responsible for `pid`'s privacy checks (libsystem's
    /// `responsibility_get_pid_responsible_for_pid`, not in the SDK's headers); nil when it cannot say.
    static func responsiblePID(for pid: pid_t) -> pid_t? {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else { return nil }
        let responsible = unsafeBitCast(symbol, to: (@convention(c) (pid_t) -> pid_t).self)(pid)
        return responsible > 0 ? responsible : nil
    }

    /// macOS holds the helper itself responsible for its privacy checks, not cmux (here, the test process): a helper
    /// charged to cmux would use cmux's Screen Recording and Accessibility grants.
    @Test func aStartedHelperIsResponsibleForItsOwnPrivacyChecks() async throws {
        let started = try await Started(.launch(path: "/bin/sleep", arguments: ["30"]))
        let pid = started.handle.pid
        let responsible = try #require(Self.responsiblePID(for: pid))
        #expect(responsible == pid)
        #expect(responsible != Self.responsiblePID(for: getpid()))
        #expect(getpgid(pid) == pid)
    }
}
