import Darwin
import Foundation

/// Streams each launch mark as one `<name> <ms>\n` line to the file
/// descriptor named by `CMUX_NEXT_LAUNCH_MARKS_FD` (inherited from the
/// launcher), or to the FIFO named by `CMUX_NEXT_LAUNCH_MARKS_PATH` (a launch
/// through LaunchServices, `open`, inherits no descriptor: the bench's active
/// launch), so scripts/cmux-next/bench-startup.py waits on the marks as
/// events instead of polling `debug.timings`. Without either it does
/// nothing. Each line is one `write(2)` under `PIPE_BUF`, so lines from
/// different threads never interleave. The descriptor is nonblocking: a
/// reader that stopped reading loses lines instead of stalling the app.
public nonisolated struct LaunchMarkSink: Sendable {
    public static let shared = LaunchMarkSink(environment: ProcessInfo.processInfo.environment)

    public static let environmentKey = "CMUX_NEXT_LAUNCH_MARKS_FD"
    public static let pathKey = "CMUX_NEXT_LAUNCH_MARKS_PATH"
    private let fd: Int32?

    public init(environment: [String: String]) {
        if environment[Self.environmentKey] == nil, let path = environment[Self.pathKey] {
            // Nonblocking: with no reader on the FIFO the open fails at once (ENXIO), never stalling the launch.
            let fd = open(path, O_WRONLY | O_NONBLOCK | O_CLOEXEC)
            self.fd = fd >= 0 ? fd : nil
            return
        }
        guard let text = environment[Self.environmentKey], let fd = Int32(text), fd > 2,
              fcntl(fd, F_GETFD) != -1 else {
            self.fd = nil
            return
        }
        // Never leak the bench's pipe into the daemon or terminals, and
        // never block a caller (the main thread) on a full pipe.
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        self.fd = fd
    }

    /// Whether a launch harness reads the marks: work that exists only to measure a launch runs only then.
    public var isActive: Bool { fd != nil }

    /// Streams layout durations before a terminal launch's launch-times row can be written.
    public func writeFirstLayoutTimes(_ times: [String: Double]) {
        guard isActive else { return }
        let outside = "layout.(outside view layout)"
        if let ms = times[outside] { write(name: "first_pass_ms.outside", ms: ms) }
        let slowest = times.filter { $0.key != outside }.sorted { $0.value > $1.value }.prefix(LaunchTimesRecord.binderCount)
        for (name, ms) in slowest {
            // Launch mark names are whitespace-free, including generic Swift class names.
            guard let token = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { continue }
            write(name: "first_pass_ms.\(token)", ms: ms)
        }
    }

    public func write(name: String, ms: Double) {
        guard let fd else { return }
        let line = "\(name) \(String(format: "%.1f", ms))\n"
        line.utf8CString.withUnsafeBufferPointer { buffer in
            // concurrency-allow: O_NONBLOCK pipe, only when the startup bench passed one; a full pipe drops the line
            _ = Darwin.write(fd, buffer.baseAddress, buffer.count - 1)
        }
    }
}
