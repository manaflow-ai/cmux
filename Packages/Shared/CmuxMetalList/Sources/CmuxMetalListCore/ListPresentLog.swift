import Darwin
import Foundation
import os

/// What reached the screen, for a bench: each frame the renderer presented (the surface's frame serial and when it was
/// shown), each frame's GPU time and the render thread's CPU time. A bench compares lists by what a person sees, so
/// frame times come from presents rather than from the main thread's display-link ticks: with frames drawn on a render
/// thread, a fold on cmux23 (r19) showed no new frame for 450 to 490 ms while the main thread's ticks were on time.
///
/// Thread safe: presents and GPU times arrive on Metal's threads, render CPU on the render queue.
public final class ListPresentLog: Sendable {
    public struct Present: Equatable, Sendable {
        /// The surface's serial of the frame (`ListSurface.frameSerial`).
        public var serial: Int
        /// When it was shown: the drawable's `presentedTime`, or the present callback's own time when the display
        /// reports none (a virtual display's drawables report 0), which is then a little after the refresh.
        public var time: Double
        /// Whether `time` is the display's own present time.
        public var reported: Bool

        public init(serial: Int, time: Double, reported: Bool) {
            self.serial = serial
            self.time = time
            self.reported = reported
        }
    }

    /// One recording's presents, GPU milliseconds per frame and the render thread's CPU milliseconds per frame drawn.
    public struct Taken: Equatable, Sendable {
        public var presents: [Present] = []
        public var gpuMs: [Double] = []
        public var renderCpuMs: [Double] = []

        public init(presents: [Present] = [], gpuMs: [Double] = [], renderCpuMs: [Double] = []) {
            self.presents = presents
            self.gpuMs = gpuMs
            self.renderCpuMs = renderCpuMs
        }
    }

    private struct State {
        var recording = false
        var taken = Taken()
        var newest = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    /// The serial of the newest frame shown (0 before any). Kept whether or not a recording runs.
    public var newestPresented: Int { state.withLock { $0.newest } }

    public func begin() {
        state.withLock {
            $0.taken = Taken()
            $0.recording = true
        }
    }

    public func end() -> Taken {
        state.withLock {
            $0.recording = false
            let result = $0.taken
            $0.taken = Taken()
            return result
        }
    }

    /// A frame reached the screen. `presentedTime` 0 (no time reported) takes `now`, the callback's own time.
    public func presented(serial: Int, presentedTime: Double, now: Double) {
        state.withLock {
            // Presents can arrive out of order across drawables: the newest shown is the highest serial.
            if serial > $0.newest { $0.newest = serial }
            guard $0.recording else { return }
            let reported = presentedTime > 0
            $0.taken.presents.append(Present(serial: serial, time: reported ? presentedTime : now, reported: reported))
        }
    }

    public func gpu(ms: Double) {
        state.withLock { if $0.recording { $0.taken.gpuMs.append(ms) } }
    }

    public func renderCpu(ms: Double) {
        state.withLock { if $0.recording { $0.taken.renderCpuMs.append(ms) } }
    }
}

/// CPU time of threads and of the whole process, for frame costs.
public extension ListPresentLog {
    /// The calling thread's CPU time (user + system), nanoseconds.
    static func threadCPUNanos() -> UInt64? {
        var info = thread_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<natural_t>.size)
        let port = pthread_mach_thread_np(pthread_self())
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_info(port, thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let user = UInt64(info.user_time.seconds) * 1_000_000_000 + UInt64(info.user_time.microseconds) * 1_000
        let system = UInt64(info.system_time.seconds) * 1_000_000_000 + UInt64(info.system_time.microseconds) * 1_000
        return user + system
    }

    /// Every thread's CPU time in this process so far, ended threads included (`getrusage`), nanoseconds.
    static func processCPUNanos() -> UInt64 {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
        func nanos(_ time: timeval) -> UInt64 { UInt64(time.tv_sec) * 1_000_000_000 + UInt64(time.tv_usec) * 1_000 }
        return nanos(usage.ru_utime) + nanos(usage.ru_stime)
    }
}
