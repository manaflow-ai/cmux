#if canImport(Darwin)
import Darwin
import Dispatch
import Foundation

/// A pipe a test holds both ends of, read only when the test reads it: what the app's standard error is behind a
/// launcher that stopped taking its output. After ``fill()`` not one more byte fits, so a `write(2)` to ``writer``
/// waits for a reader. Code that writes its lines on the caller's thread stops there; code that hands them to a
/// writer of its own (`OutputLines`) goes on.
///
/// The same type as CmuxNextTestSupport's `UnreadPipe`, kept here too: this target is in the package's Linux shape
/// (`linuxTargetNames`) and cannot depend on that one, which needs AppKit.
///
/// ```swift
/// let pipe = try UnreadPipe()
/// pipe.fill()
/// let output = OutputLines(descriptor: pipe.writer)
/// let rescue = pipe.readAnyway(after: 2)
/// let spent = ContinuousClock().measure { output.write("a line") }
/// rescue.cancel()
/// #expect(spent < .milliseconds(250))
/// await pipe.close { await output.settled() }
/// ```
nonisolated final class UnreadPipe: Sendable {
    /// The byte ``fill()`` writes; ``lines(_:)`` leaves it out. No line a test writes has it.
    static let filler: UInt8 = 0

    /// The end the code under test writes to. Once the read end is closed a write to it fails (EPIPE) and raises
    /// no signal.
    let writer: Int32
    private let reader: Int32

    init() throws {
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        (reader, writer) = (ends[0], ends[1])
        _ = fcntl(writer, F_SETNOSIGPIPE, 1)
    }

    /// Fills the pipe until not one more byte fits.
    func fill() {
        let flags = fcntl(writer, F_GETFL)
        _ = fcntl(writer, F_SETFL, flags | O_NONBLOCK)
        defer { _ = fcntl(writer, F_SETFL, flags) }
        let chunk = [UInt8](repeating: Self.filler, count: 4096)
        for size in [chunk.count, 1] {
            while write(writer, chunk, size) > 0 {}
        }
    }

    /// Reads the pipe `seconds` from now unless cancelled first: a call that waits for the reader on the test's own
    /// thread then returns, and the test fails on its clock instead of hanging the run.
    func readAnyway(after seconds: Double) -> DispatchWorkItem {
        let reader = reader
        let rescue = DispatchWorkItem {
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while read(reader, &buffer, buffer.count) > 0 {}
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: rescue)
        return rescue
    }

    /// The reader is back: reads until `count` whole lines came (the filler left out), or nothing comes for 5 s.
    func lines(_ count: Int) -> [String] {
        var bytes: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 65_536)
        var whole = 0
        while whole < count {
            var ready = pollfd(fd: reader, events: Int16(POLLIN), revents: 0)
            guard poll(&ready, 1, 5_000) > 0 else { break }
            let got = read(reader, &buffer, buffer.count)
            guard got > 0 else { break }
            for byte in buffer[..<got] where byte != Self.filler {
                bytes.append(byte)
                if byte == 0x0A { whole += 1 }
            }
        }
        return String(decoding: bytes, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init)
    }

    /// Ends the test's use of the pipe: closes the read end (a write still waiting fails, EPIPE), awaits `settled`
    /// (wait there for the writer under test to finish with ``writer``), then closes the write end.
    func close(after settled: @Sendable () async -> Void) async {
        Darwin.close(reader)
        await settled()
        Darwin.close(writer)
    }
}
#endif
