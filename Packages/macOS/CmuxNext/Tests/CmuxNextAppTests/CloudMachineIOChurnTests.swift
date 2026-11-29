@testable import CmuxNextCloud
@testable import CmuxNextCompat
import CmuxNextWakeups
import Darwin
import Foundation
import Testing

/// Threads the process creates (`PTHREAD_INTROSPECTION_THREAD_CREATE`), counted by a hook chained in front of any
/// other (the crash reporter's, Instruments').
private let threadsCreated = Mutex(0)
private typealias ThreadHook = @convention(c) (UInt32, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int) -> Void
// concurrency-allow: written once when the hook is installed, before any thread it counts starts.
nonisolated(unsafe) private var previousThreadHook: ThreadHook?
private let countingHook: ThreadHook = { event, thread, address, size in
    if event == 1 { threadsCreated.withLock { $0 += 1 } }
    previousThreadHook?(event, thread, address, size)
}
private let installCountingHook: Void = {
    guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "pthread_introspection_hook_install") else { return }
    typealias Install = @convention(c) (ThreadHook?) -> ThreadHook?
    previousThreadHook = unsafeBitCast(symbol, to: Install.self)(countingHook)
}()

/// Leo 2026-11-29, on NIGHTLY being slow: the app ran a few `cmux cloud api` calls a second, and each one
/// made a thread to feed its request into the child's stdin and scanned every open descriptor, so threads
/// were made and torn down all the time. A call now feeds its request through one shared DispatchIO queue
/// and descriptor scans run at most once a second.
@Suite(.serialized)
struct CloudMachineIOChurnTests {
    private static func fakeCLI() throws -> (binary: URL, folder: URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("machine-io-churn-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let binary = folder.appendingPathComponent("cmux")
        try Data("#!/bin/sh\ncat > /dev/null\nprintf '%s\\n' '{\"ok\":true,\"body\":{}}'\n".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        return (binary, folder)
    }

    /// 100 calls, 5 at a time (the rate NIGHTLY ran them at), each with a request larger than a pipe buffer.
    /// Prints `MACHINE_IO_CHURN` with the threads the process made meanwhile: the harness number.
    @Test func callsMakeNoThreadEach() async throws {
        _ = installCountingHook
        let (binary, folder) = try Self.fakeCLI()
        defer { try? FileManager.default.removeItem(at: folder) }
        let work = BackgroundWork()
        let request = Data(repeating: 0x20, count: 200_000)
        let calls = 100, wide = 5
        // Warm the pools first so the count is the calls' own.
        _ = try await CloudMachineIO.run(binary, arguments: ["cloud", "api"], stdin: request, timeout: .seconds(30), work: work)
        try await Task.sleep(for: .milliseconds(1_200))
        let before = threadsCreated.withLock { $0 }
        let clock = ContinuousClock(), start = clock.now
        try await withThrowingTaskGroup(of: Data.self) { group in
            for index in 0..<calls {
                if index >= wide { _ = try await group.next() }
                group.addTask { try await CloudMachineIO.run(binary, arguments: ["cloud", "api"], stdin: request, timeout: .seconds(30), work: work) }
            }
            for try await answer in group { #expect(String(decoding: answer, as: UTF8.self).contains("\"ok\":true")) }
        }
        let elapsed = start.duration(to: clock.now)
        let made = threadsCreated.withLock { $0 } - before
        print("MACHINE_IO_CHURN calls=\(calls) threads_created=\(made) elapsed_ms=\(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)")
        #expect(made < calls / 4, "threads made for \(calls) calls: \(made)")
    }

    /// An empty request still ends the child's input, so it answers.
    @Test func anEmptyRequestStillEndsTheChildsInput() async throws {
        let (binary, folder) = try Self.fakeCLI()
        defer { try? FileManager.default.removeItem(at: folder) }
        let answer = try await CloudMachineIO.run(binary, arguments: ["cloud", "api"], stdin: Data(), timeout: .seconds(10), work: BackgroundWork())
        #expect(String(decoding: answer, as: UTF8.self).contains("\"ok\":true"))
    }

    /// A child that never reads its stdin, given a request larger than the pipe, is killed at the deadline and the
    /// call throws: the unread write blocks nothing.
    @Test func aChildThatNeverReadsEndsAtTheDeadline() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("machine-io-churn-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let binary = folder.appendingPathComponent("cmux")
        try Data("#!/bin/sh\nexec sleep 30\n".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        let clock = ContinuousClock(), start = clock.now
        await #expect(throws: CloudMachineIO.NoAnswer.self) {
            try await CloudMachineIO.run(binary, arguments: ["cloud", "api"], stdin: Data(repeating: 1, count: 1_000_000),
                                         timeout: .milliseconds(500), work: BackgroundWork())
        }
        #expect(start.duration(to: clock.now) < .seconds(10))
    }

    /// A burst of child launches scans the descriptor table once, not once per launch.
    @Test func descriptorScansArePaced() async throws {
        try await Task.sleep(for: .milliseconds(1_100))
        let before = OpenDescriptors.soonScans
        for _ in 0..<200 { OpenDescriptors.noteBudgetSoon() }
        try await Task.sleep(for: .milliseconds(300))
        let scans = OpenDescriptors.soonScans - before
        #expect(scans >= 1 && scans <= 2, "scans for 200 launches: \(scans)")
    }
}
