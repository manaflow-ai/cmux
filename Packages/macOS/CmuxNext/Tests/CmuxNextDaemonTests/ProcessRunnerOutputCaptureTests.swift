import Foundation
import Testing
@testable import CmuxNextDaemon

struct ProcessRunnerOutputCaptureTests {
    private static let reply = #"{"ok":true,"uploads":[{"path":"/session/original.bin"}]}"#

    @Test(.timeLimit(.minutes(1))) func manyHeartbeatsRetainTheFinalReplyWithoutCapturingTheirHistory() async throws {
        let script = """
        i=0
        while [ "$i" -lt 16384 ]; do printf '%s\\n' '{"progress":"upload"}'; i=$((i + 1)); done
        printf '%s\\n' '\(Self.reply)'
        """
        let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script],
                                                 environment: nil, timeout: .seconds(50), outputTailBytes: 4_096,
                                                 clock: ContinuousClock())
        #expect(result.stdout.count == 4_096)
        let final = try #require(String(decoding: result.stdout, as: UTF8.self).split(separator: "\n").last)
        #expect(String(final) == Self.reply)
        let decoded = try #require(JSONSerialization.jsonObject(with: Data(final.utf8)) as? [String: Any])
        #expect(decoded["ok"] as? Bool == true)
    }

    @Test(.timeLimit(.minutes(1))) func completeOutputRemainsTheDefault() async throws {
        let original = Data(String(repeating: "original output\n", count: 4_096).utf8)
        let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/cat"), arguments: [],
                                                 environment: nil, stdin: original, timeout: .seconds(30),
                                                 clock: ContinuousClock())
        #expect(result.stdout == original)
    }

    /// No temp file per child: a run makes no new path in the temporary directory (each one was a path fseventsd
    /// recorded; 400+ a minute while the app's Cloud calls ran, fseventsd at 100% CPU, 2026-11-30).
    @Test(.timeLimit(.minutes(1))) func aRunMakesNoTemporaryFile() async throws {
        let temp = URL(fileURLWithPath: NSTemporaryDirectory())
        func ours() -> Set<String> {
            Set(((try? FileManager.default.contentsOfDirectory(atPath: temp.path)) ?? [])
                .filter { $0.hasPrefix("cmux-next-proc.") || $0.hasPrefix("cmux-machine-io.") })
        }
        let before = ours()
        for _ in 0..<8 {
            let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/echo"), arguments: ["hi"],
                                                     environment: nil, timeout: .seconds(10), clock: ContinuousClock())
            #expect(result.status == 0)
            #expect(result.stdout == Data("hi\n".utf8))
        }
        #expect(ours().subtracting(before).isEmpty)
    }

    /// A grandchild that keeps the output descriptor past the child's exit holds the run at most a little past
    /// ``PipeOutput/exitGrace``, never until the grandchild ends.
    @Test(.timeLimit(.minutes(1))) func aGrandchildHoldingStdoutDoesNotHoldTheRun() async throws {
        let started = ContinuousClock.now
        let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/sh"),
                                                 arguments: ["-c", "echo first; (sleep 120) & exit 0"],
                                                 environment: nil, timeout: .seconds(30), clock: ContinuousClock())
        #expect(result.status == 0)
        #expect(result.stdout == Data("first\n".utf8))
        #expect(ContinuousClock.now - started < .seconds(20))
    }

    /// Stdin far past one pipe buffer reaches the child whole: it is fed after launch on the
    /// feed's queue, not written before the child exists (that write waited, on the main thread
    /// for a main-actor caller: the NIGHTLY's 391 s hang, 2026-11-09).
    @Test(.timeLimit(.minutes(1))) func stdinPastThePipeBufferReachesTheChildWhole() async throws {
        let input = Data(String(repeating: "0123456789abcdef", count: 64 * 1_024).utf8) // 1 MiB
        let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/cat"), arguments: [],
                                                 environment: nil, stdin: input, timeout: .seconds(30),
                                                 clock: ContinuousClock())
        #expect(result.status == 0)
        #expect(result.stdout == input)
    }

    /// A child that exits without reading its stdin ends the run; the unread bytes never hold it.
    @Test(.timeLimit(.minutes(1))) func aChildThatNeverReadsStdinStillEnds() async throws {
        let input = Data(repeating: 0x61, count: 1_024 * 1_024)
        let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "exit 3"],
                                                 environment: nil, stdin: input, timeout: .seconds(30),
                                                 clock: ContinuousClock())
        #expect(result.status == 3)
    }

    /// A main-actor caller (Cloud's spare warm, the NIGHTLY hang of 2026-11-09) passes 1 MiB of stdin
    /// to a child that reads none of it until the main actor lets it: the run returns every byte
    /// counted. The child says it started, then waits for a file only a main-actor task creates; a
    /// write of the stdin on the main thread (the hang: it waits until the child reads) keeps that
    /// task from running, so the child never reads and the run ends at its deadline instead. Causal,
    /// not timed: a busy host makes it slower, never red.
    @MainActor @Test(.timeLimit(.minutes(1))) func aMainActorCallerKeepsTickingWhileASlowChildReadsAMiBOfStdin() async throws {
        let input = Data(repeating: 0x61, count: 1_024 * 1_024)
        let gate = try TempGate()
        let opener = Task { @MainActor in await gate.openAfterTheChildStarts() }
        let result = try await ProcessRunner.run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", #"touch "$1/started"; while [ ! -e "$1/go" ]; do sleep 0.01; done; wc -c"#, "sh", gate.directory.path],
            environment: nil, stdin: input, timeout: .seconds(30), clock: ContinuousClock())
        opener.cancel()
        let opened = await opener.value
        #expect(opened, "the main actor never opened the gate while the run was in flight")
        #expect(result.status == 0)
        #expect(String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "1048576")
    }

    /// A child that never reads and never exits: the deadline still ends the run (kills and reaps the
    /// child) while the feed's write is waiting, and the waiting write then ends with EPIPE. The child
    /// sleeps far past the test's one-minute limit, so only the deadline lets the run return in time.
    @Test(.timeLimit(.minutes(1))) func theDeadlineEndsARunWhoseChildNeverReadsItsStdin() async throws {
        await #expect(throws: DaemonError.self) {
            try await ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "sleep 600"],
                                        environment: nil, stdin: Data(repeating: 0x61, count: 1_024 * 1_024),
                                        timeout: .milliseconds(500), clock: ContinuousClock())
        }
    }

    @Test(.timeLimit(.minutes(1))) func optInBoundsBothStreamsAndDefaultKeepsBothComplete() async throws {
        let script = """
        i=0
        while [ "$i" -lt 4096 ]; do
            printf '%s\\n' '{"progress":"upload"}'
            printf '%s\\n' 'upload diagnostic' >&2
            i=$((i + 1))
        done
        printf '%s\\n' '\(Self.reply)'
        printf '%s\\n' 'final diagnostic' >&2
        """
        for tailBytes: Int? in [nil, 1_024] {
            let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script],
                                                     environment: nil, timeout: .seconds(10), outputTailBytes: tailBytes,
                                                     clock: ContinuousClock())
            #expect(result.status == 0)
            #expect(String(decoding: result.stdout, as: UTF8.self).hasSuffix(Self.reply + "\n"))
            #expect(String(decoding: result.stderr, as: UTF8.self).hasSuffix("final diagnostic\n"))
            if let tailBytes {
                #expect(result.stdout.count == tailBytes)
                #expect(result.stderr.count == tailBytes)
            } else {
                #expect(result.stdout.count > 64 * 1_024)
                #expect(result.stderr.count > 64 * 1_024)
                #expect(String(decoding: result.stdout, as: UTF8.self).hasPrefix("{\"progress\":\"upload\"}\n"))
                #expect(String(decoding: result.stderr, as: UTF8.self).hasPrefix("upload diagnostic\n"))
            }
        }
    }
}

/// A directory the child polls for `go`; a main-actor task creates `go` once the child wrote `started`.
@MainActor private final class TempGate {
    let directory: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("process-runner-gate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    /// Waits on the main actor for the child's `started`, then creates `go`; false if cancelled first.
    func openAfterTheChildStarts() async -> Bool {
        let started = directory.appendingPathComponent("started").path
        while !FileManager.default.fileExists(atPath: started) {
            guard !Task.isCancelled else { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return FileManager.default.createFile(atPath: directory.appendingPathComponent("go").path, contents: nil)
    }
}
