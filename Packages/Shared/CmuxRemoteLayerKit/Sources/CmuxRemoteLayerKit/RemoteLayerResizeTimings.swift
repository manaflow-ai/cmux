import AppKit
import CmuxRemoteLayerWire
import Darwin
import os

/// The geometries the channel read that the main thread has not handled yet, with when each was read. The channel's
/// `peek` adds each one as it is read, off the main thread; the helper takes them in order on the main thread. A
/// geometry with none read after it is the newest: the helper draws it at once, in the turn that delivers it, instead
/// of a turn later behind whatever else waits on the main queue (``RemoteLayerHelper``). One read after it means a newer
/// size is already on its way, and only that one is drawn.
final class RemoteLayerGeometryArrivals: Sendable {
    private let reads = OSAllocatedUnfairLock(initialState: [UInt64]())

    /// A geometry was read at `time` (uptime nanoseconds; the channel's thread).
    func arrived(at time: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        reads.withLock { $0.append(time) }
    }

    /// The oldest geometry read was handled: when it was read (nil when it was not counted, as after a reset), and
    /// whether another one was read after it.
    func handled() -> (read: UInt64?, newer: Bool) {
        reads.withLock { reads in
            let read = reads.isEmpty ? nil : reads.removeFirst()
            return (read, !reads.isEmpty)
        }
    }

    /// Read and not handled yet (tests).
    var waiting: Int { reads.withLock { $0.count } }

    /// A new connection: nothing read yet.
    func reset() {
        reads.withLock { $0.removeAll() }
    }
}

/// DEV measurement: each new size's way through the helper, from the channel reading its geometry to the commit that
/// shows it, against the vsync cmux's frame of that size makes. Off unless the helper's environment names a file in
/// `CMUX_REMOTE_LAYER_TIMINGS` (or its arguments `--remote-layer-timings PATH`: a helper cmux starts gets only a few of
/// cmux's variables); release builds read neither. Kept in memory while the pane resizes and appended to the file, one
/// JSON object a line, once the resize stops, so the measurement does no I/O in the frames it measures.
@MainActor
final class RemoteLayerResizeTimings {
    /// One size, uptime nanoseconds unless named otherwise.
    struct Sample {
        var width = 0.0
        var height = 0.0
        /// The channel read the geometry.
        var read: UInt64 = 0
        /// The main thread handled it (the helper's `handle`).
        var handled: UInt64 = 0
        /// The draw started.
        var start: UInt64 = 0
        var laidOut: UInt64 = 0
        /// The window's views drew (`displayIfNeeded`).
        var displayed: UInt64 = 0
        /// The layer tree's waiting layers drew.
        var walked: UInt64 = 0
        /// The fences were taken (after drawing, before the commit).
        var taken: UInt64 = 0
        /// The commit and its flush returned.
        var committed: UInt64 = 0
        /// The fence's deadline, 0 without one.
        var fenceDeadline: UInt64 = 0
        /// The vsync cmux's frame with this size makes, less the window server's margin, from when it was read: the
        /// deadline a fence for it would carry.
        var vsyncDeadline: UInt64 = 0
        var fence: UInt64?
        var carried: UInt64?
        /// Fences the inbox let go while this size was on its way.
        var released = 0
        /// Older geometries this one replaced before it was drawn.
        var merged = 0
        /// Main-queue turns between handling and drawing (0: drawn in the turn that delivered it).
        var hops = 0
        var live = false
    }

    private let path: String
    private var samples: [Sample] = []
    private let writer = DispatchQueue(label: "cmux.remote-layer.timings", qos: .utility)

    nonisolated init(path: String) {
        self.path = path
    }

    /// The file the environment or the arguments name; nil when neither does.
    nonisolated static func fromEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment,
                                            arguments: [String] = CommandLine.arguments) -> RemoteLayerResizeTimings? {
        #if DEBUG
        let path = environment["CMUX_REMOTE_LAYER_TIMINGS"]
            ?? arguments.firstIndex(of: "--remote-layer-timings").flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
        guard let path, !path.isEmpty else { return nil }
        return RemoteLayerResizeTimings(path: path)
        #else
        return nil
        #endif
    }

    func record(_ sample: Sample) {
        if samples.isEmpty { samples.reserveCapacity(1024) }
        samples.append(sample)
        // A resize that never stops still writes now and then, in one go.
        if samples.count >= 4096 { flush() }
    }

    /// Appends what was kept to the file, off the main thread.
    func flush() {
        guard !samples.isEmpty else { return }
        let lines = samples.map(Self.line).joined()
        samples.removeAll(keepingCapacity: true)
        let path = path
        writer.async {
            if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
            guard let handle = FileHandle(forWritingAtPath: path) else { return }
            handle.seekToEndOfFile()
            handle.write(Data(lines.utf8))
            try? handle.close()
        }
    }

    /// One sample as a JSON line: times in microseconds from the read, the deadlines' too.
    nonisolated static func line(_ sample: Sample) -> String {
        func since(_ time: UInt64) -> String {
            time == 0 || sample.read == 0 ? "null" : String(format: "%.1f", (Double(time) - Double(sample.read)) / 1000)
        }
        let fence = sample.fence.map(String.init) ?? "null"
        let carried = sample.carried.map(String.init) ?? "null"
        return "{\"w\":\(sample.width),\"h\":\(sample.height),\"read_ns\":\(sample.read),\"handled_us\":\(since(sample.handled)),"
            + "\"start_us\":\(since(sample.start)),\"laid_out_us\":\(since(sample.laidOut)),\"displayed_us\":\(since(sample.displayed)),"
            + "\"walked_us\":\(since(sample.walked)),\"taken_us\":\(since(sample.taken)),\"committed_us\":\(since(sample.committed)),"
            + "\"fence_deadline_us\":\(since(sample.fenceDeadline)),\"vsync_deadline_us\":\(since(sample.vsyncDeadline)),"
            + "\"fence\":\(fence),\"carried\":\(carried),\"released\":\(sample.released),\"merged\":\(sample.merged),"
            + "\"hops\":\(sample.hops),\"live\":\(sample.live)}\n"
    }

    /// The deadline cmux gives a fence for a size it sends at `now` (uptime nanoseconds): the first vsync of the screen
    /// its frame can still make, less an eighth of a frame (at least 2 ms) for the window server. The same rule as
    /// cmux's `RemoteLayerPaneFences.vsyncDeadline`, from the helper's window's screen (`last`: its
    /// `lastDisplayUpdateTimestamp`, `period`: its `displayUpdateGranularity`).
    nonisolated static func vsyncDeadline(now: UInt64, last: Double, period: Double) -> UInt64 {
        let period = period > 0.002 ? period : 1.0 / 60
        let margin = max(period / 8, 0.002)
        let seconds = Double(now) / 1e9
        var vsync = last + period * max(0, ((seconds - last) / period).rounded(.up))
        while vsync - margin < seconds + 0.001 { vsync += period }
        return UInt64((vsync - margin) * 1e9)
    }
}

/// DEV switches that bring back the helper's earlier resize path, to compare the two in one build: names separated by
/// commas in `CMUX_REMOTE_LAYER_TUNING` (or the arguments `--remote-layer-tuning NAMES`). Release builds read none.
/// - `two-hops`: each size is drawn a main-queue turn after it is handled, never in the turn that delivered it.
/// - `no-activity`: no user-initiated activity while a pane is connected (macOS may nap the helper: its window is never
///   seen, so it counts as hidden).
/// - `default-qos`: the channel's queue at the default QoS, not user-interactive.
/// - `content-in-draw`: what a size's layout pass changed (text state, context, accessibility tree) is looked at inside
///   its draw, before the commit, not after it.
struct RemoteLayerResizeTuning: Equatable {
    var twoHops = false
    var noActivity = false
    var defaultQoS = false
    var contentInDraw = false

    static func fromEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment,
                                arguments: [String] = CommandLine.arguments) -> RemoteLayerResizeTuning {
        #if DEBUG
        let names = environment["CMUX_REMOTE_LAYER_TUNING"]
            ?? arguments.firstIndex(of: "--remote-layer-tuning").flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
            ?? ""
        let set = Set(names.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
        return RemoteLayerResizeTuning(twoHops: set.contains("two-hops"), noActivity: set.contains("no-activity"),
                                       defaultQoS: set.contains("default-qos"), contentInDraw: set.contains("content-in-draw"))
        #else
        return RemoteLayerResizeTuning()
        #endif
    }
}
