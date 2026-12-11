import Foundation
#if DEBUG && os(iOS)
import Darwin
import QuartzCore
#endif

/// What the main thread spent on each step of a chat opening, in its own CPU time (the thread's
/// CPU clock, which a busy host does not stretch as it stretches wall time) and how often each
/// step ran. The open bench (`ChatOpenBench`) turns it on around one open and reads it after.
///
/// DEBUG and Demo builds only: in Release every call is empty. Off (every run but the open
/// bench's), a span is one Bool read.
@MainActor
public enum ChatOpenTrace {
    /// The start of a span: `let mark = ChatOpenTrace.mark()`, then `defer { ChatOpenTrace.end("name", mark) }`.
    public struct Mark: Sendable {
        #if DEBUG && os(iOS)
        fileprivate var cpu: Double
        fileprivate var wall: Double
        fileprivate var outermost: Bool
        #endif
    }

    #if DEBUG && os(iOS)
    public private(set) static var isOn = false
    private static var spans: [String: (cpu: Double, wall: Double, runs: Int)] = [:]
    private static var frameSpans: [String: Double] = [:]
    private static var counts: [String: Double] = [:]
    private static var frameCounts: [String: Double] = [:]
    /// Notes in the order they came, each with the frame of the window it fell in (`note`).
    private static var sequence: [String] = []
    private static var frameIndex = 0
    private static var depth = 0
    private static var outermostCPU = 0.0
    /// The chat on screen (the open bench's composer steps drive its composer).
    static weak var surface: AgentChatSurface?

    /// The main thread's CPU time so far, in milliseconds.
    static var threadCPU: Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e6 }
    #endif

    @inline(__always)
    public static func mark() -> Mark? {
        #if DEBUG && os(iOS)
        guard isOn else { return nil }
        depth += 1
        return Mark(cpu: threadCPU, wall: CACurrentMediaTime(), outermost: depth == 1)
        #else
        return nil
        #endif
    }

    /// Ends a span: its CPU and wall time go to `name`, inclusive of the spans inside it. A span
    /// with no span around it also counts toward the frame's named time (`takeFrame`).
    @inline(__always)
    public static func end(_ name: String, _ mark: Mark?) {
        #if DEBUG && os(iOS)
        guard let mark else { return }
        depth = max(0, depth - 1)
        guard isOn else { return }
        let cpu = threadCPU - mark.cpu
        var entry = spans[name] ?? (0, 0, 0)
        entry.cpu += cpu
        entry.wall += (CACurrentMediaTime() - mark.wall) * 1000
        entry.runs += 1
        spans[name] = entry
        frameSpans[name, default: 0] += cpu
        if mark.outermost { outermostCPU += cpu }
        #endif
    }

    /// A step that is only counted (a SwiftUI `body` run).
    @inline(__always)
    public static func count(_ name: String, _ by: Double = 1) {
        #if DEBUG && os(iOS)
        guard isOn else { return }
        counts[name, default: 0] += by
        frameCounts[name, default: 0] += by
        #endif
    }

    /// A step whose order matters (the insets a page's body saw, one after the other): kept in
    /// order with the frame it fell in, 80 a window at most.
    @inline(__always)
    public static func note(_ text: @autoclosure () -> String) {
        #if DEBUG && os(iOS)
        guard isOn, sequence.count < 80 else { return }
        sequence.append("f\(frameIndex) " + text())
        #endif
    }

    /// A step that timed itself (it may run off the main actor's sight, in a layout or a cache):
    /// `cpu` milliseconds of the main thread go to `name`, one run.
    @inline(__always)
    public static func add(_ name: String, cpu: Double, wall: Double = 0) {
        #if DEBUG && os(iOS)
        guard isOn else { return }
        var entry = spans[name] ?? (0, 0, 0)
        entry.cpu += cpu
        entry.wall += wall
        entry.runs += 1
        spans[name] = entry
        frameSpans[name, default: 0] += cpu
        #endif
    }

    #if DEBUG && os(iOS)
    static func begin() {
        spans = [:]
        frameSpans = [:]
        counts = [:]
        frameCounts = [:]
        sequence = []
        frameIndex = 0
        depth = 0
        outermostCPU = 0
        isOn = true
    }

    /// The spans that ended since the last call (CPU ms by name), and the CPU of the outermost ones.
    static func takeFrame() -> (spans: [String: Double], named: Double, counts: [String: Double]) {
        defer {
            frameSpans.removeAll(keepingCapacity: true)
            frameCounts.removeAll(keepingCapacity: true)
            outermostCPU = 0
            frameIndex += 1
        }
        return (frameSpans, outermostCPU, frameCounts)
    }

    /// The notes of the window so far, in order.
    static var notes: [String] { sequence }

    /// Ends the trace: each span as `[cpu ms, wall ms, runs]`, and the counts.
    static func finish() -> (spans: [String: [Double]], counts: [String: Double]) {
        isOn = false
        var out: [String: [Double]] = [:]
        for (name, entry) in spans {
            out[name] = [(entry.cpu * 100).rounded() / 100, (entry.wall * 100).rounded() / 100, Double(entry.runs)]
        }
        let counted = counts
        spans = [:]
        frameSpans = [:]
        counts = [:]
        depth = 0
        return (out, counted)
    }
    #endif
}
