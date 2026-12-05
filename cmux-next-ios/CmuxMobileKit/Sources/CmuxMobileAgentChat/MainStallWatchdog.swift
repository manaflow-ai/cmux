// DEBUG and Demo builds only (compiled out of Release): the list rig's main-thread stall watchdog.
#if DEBUG
import Darwin
import Foundation
import os

/// Logs the main thread's stack (`CMUX_MAIN_STALL`, subsystem dev.cmux.mobile, category stall,
/// and appended to `CMUX_MOBILE_STALL_LOG` when set: a host path a UI test reads and attaches)
/// each time it has not run a turn for 2 s: the watchdog thread pings the main queue, and when
/// the ping goes unanswered it signals the main thread, whose handler records its own stack.
/// A diagnostic for the list rig (`CMUX_MOBILE_STALL_WATCHDOG=1`), never a product path.
public enum MainStallWatchdog {
    private static let log = Logger(subsystem: "dev.cmux.mobile", category: "stall")
    private static let depth: Int32 = 128
    nonisolated(unsafe) private static var mainThread: pthread_t?
    nonisolated(unsafe) private static var frames = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: 128)
    nonisolated(unsafe) private static var captured: Int32 = 0
    nonisolated(unsafe) private static var started = false
    private static let answered = OSAllocatedUnfairLock(initialState: true)
    private static let file = ProcessInfo.processInfo.environment["CMUX_MOBILE_STALL_LOG"]

    private static func record(_ text: String) {
        log.notice("\(text, privacy: .public)")
        guard let file else { return }
        let data = Data((text + "\n\n").utf8)
        if let handle = FileHandle(forWritingAtPath: file) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            FileManager.default.createFile(atPath: file, contents: data)
        }
    }

    /// Starts once, from the main thread.
    @MainActor
    public static func start() {
        guard !started else { return }
        started = true
        mainThread = pthread_self()
        var action = sigaction()
        action.__sigaction_u.__sa_handler = { _ in
            // Async-signal context: only backtrace into a preallocated buffer.
            MainStallWatchdog.captured = backtrace(MainStallWatchdog.frames, MainStallWatchdog.depth)
        }
        sigemptyset(&action.sa_mask)
        action.sa_flags = SA_RESTART
        sigaction(SIGUSR2, &action, nil)
        let thread = Thread { watch() }
        thread.name = "cmux.stall-watchdog"
        thread.start()
        record("CMUX_MAIN_STALL watchdog started")
    }

    private static func watch() {
        var stalledFor = 0.0
        while true {
            answered.withLock { $0 = false }
            DispatchQueue.main.async { answered.withLock { $0 = true } }
            Thread.sleep(forTimeInterval: 2)
            if answered.withLock({ $0 }) {
                stalledFor = 0
                continue
            }
            stalledFor += 2
            guard let mainThread else { continue }
            captured = 0
            pthread_kill(mainThread, SIGUSR2)
            Thread.sleep(forTimeInterval: 0.05)
            let count = captured
            guard count > 0, let symbols = backtrace_symbols(frames, count) else {
                record("CMUX_MAIN_STALL main thread busy \(stalledFor) s, no stack")
                continue
            }
            var lines: [String] = []
            for index in 0..<Int(count) {
                if let symbol = symbols[index] { lines.append(String(cString: symbol)) }
            }
            free(symbols)
            record("CMUX_MAIN_STALL main thread busy \(stalledFor) s:\n" + lines.joined(separator: "\n"))
        }
    }

    /// The main-queue ping log (`CMUX_MOBILE_PING_LOG=PATH`, `CMUX_MOBILE_PING_MS=N`, default 50): a thread
    /// pings the main queue every 16 ms and appends `{"t":SECONDS,"ms":MS}` to PATH for each ping the
    /// main thread took N ms or more to answer. A UI test sets PATH (a host path on a simulator), acts,
    /// and reads which of its actions held the main thread and for how long.
    @MainActor
    public static func startPingLogIfRequested() {
        let env = ProcessInfo.processInfo.environment
        guard !pingLogStarted, let path = env["CMUX_MOBILE_PING_LOG"] else { return }
        pingLogStarted = true
        let threshold = env["CMUX_MOBILE_PING_MS"].flatMap(Double.init) ?? 50
        FileManager.default.createFile(atPath: path, contents: nil)
        let thread = Thread {
            while true {
                let sent = DispatchTime.now().uptimeNanoseconds
                let done = DispatchSemaphore(value: 0)
                DispatchQueue.main.async { done.signal() }
                done.wait()
                let ms = Double(DispatchTime.now().uptimeNanoseconds - sent) / 1_000_000
                if ms >= threshold, let handle = FileHandle(forWritingAtPath: path) {
                    let line = String(format: "{\"t\":%.3f,\"ms\":%.0f}\n", Date().timeIntervalSince1970, ms)
                    handle.seekToEndOfFile()
                    handle.write(Data(line.utf8))
                    try? handle.close()
                }
                Thread.sleep(forTimeInterval: 0.016)
            }
        }
        thread.name = "cmux.ping-log"
        thread.qualityOfService = .userInteractive
        thread.start()
        log.notice("CMUX_PING_LOG started threshold=\(Int(threshold), privacy: .public)")
    }
    nonisolated(unsafe) private static var pingLogStarted = false

    /// The defaults change count (`CMUX_MOBILE_DEFAULTS_CHANGE_LOG=PATH`): every half second, PATH holds
    /// how many `UserDefaults.didChangeNotification`s this process has posted so far. Each one re-runs
    /// every view reading a dotted `@AppStorage` key, so a screen at rest that keeps writing defaults
    /// (#74505, the onboarding hang) shows as a count that keeps climbing; a UI test reads it twice.
    @MainActor
    public static func startDefaultsChangeLogIfRequested() {
        guard !defaultsLogStarted, let path = ProcessInfo.processInfo.environment["CMUX_MOBILE_DEFAULTS_CHANGE_LOG"] else { return }
        defaultsLogStarted = true
        FileManager.default.createFile(atPath: path, contents: Data("0".utf8))
        defaultsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil,
                                                                  queue: nil) { _ in
            defaultsChanges.withLock { $0 += 1 }
        }
        let thread = Thread {
            var written = -1
            while true {
                let count = defaultsChanges.withLock { $0 }
                if count != written {
                    try? Data(String(count).utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
                    written = count
                }
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
        thread.name = "cmux.defaults-change-log"
        thread.start()
    }
    nonisolated(unsafe) private static var defaultsLogStarted = false
    nonisolated(unsafe) private static var defaultsObserver: (any NSObjectProtocol)?
    private static let defaultsChanges = OSAllocatedUnfairLock(initialState: 0)
}
#endif
