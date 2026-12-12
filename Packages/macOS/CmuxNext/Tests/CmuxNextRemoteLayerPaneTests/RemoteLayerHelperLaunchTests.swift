@testable import CmuxNextRemoteLayerPane
import Darwin
import Foundation
import Testing

/// A helper as cmux really starts it (``RemoteLayerHelperLauncher``): a process of its own in every sense macOS
/// checks, so nothing cmux may do (its privacy grants) or holds (its environment) passes to the helper.
@Suite(.serialized)
nonisolated struct RemoteLayerHelperLaunchTests {
    /// A started helper's process: killed and reaped when the test ends.
    nonisolated final class Started: Sendable {
        let handle: RemoteLayerHelperHandle

        init(_ source: RemoteLayerHelperSource) async throws {
            handle = try await RemoteLayerHelperLauncher().start(source)
        }

        /// What the helper writes to its socket, until it closes it.
        func readToEnd() -> String {
            var bytes: [UInt8] = []
            var chunk = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = chunk.withUnsafeMutableBytes { Darwin.read(handle.fd, $0.baseAddress, $0.count) }
                if count > 0 { bytes += chunk[0..<count] } else if count < 0, errno == EINTR { continue } else { break }
            }
            return String(decoding: bytes, as: UTF8.self)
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

    /// The environment a started helper really gets: `env` run as the helper, writing to its socket. The test's own
    /// environment (a terminal's, an ssh session's or a CI runner's) holds much that is not on the allowlist.
    @Test func aStartedHelperSeesOnlyTheAllowlist() async throws {
        let started = try await Started(.launch(path: "/bin/sh", arguments: ["-c", "exec /usr/bin/env >&3"]))
        let names = Set(started.readToEnd().split(separator: "\n").compactMap { $0.split(separator: "=", maxSplits: 1).first.map(String.init) })
        // PROTOCOL.md's allowlist, the socket's descriptor, and what a shell sets for itself.
        let allowed: Set = ["PATH", "HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "__CF_USER_TEXT_ENCODING", "CMUX_REMOTE_LAYER_FD",
                            "PWD", "OLDPWD", "SHLVL", "_"]
        #expect(names.contains("CMUX_REMOTE_LAYER_FD"))
        #expect(names.contains("PATH"))
        #expect(names.filter { !allowed.contains($0) && !$0.hasPrefix("LC_") }.sorted() == [])
    }
}
