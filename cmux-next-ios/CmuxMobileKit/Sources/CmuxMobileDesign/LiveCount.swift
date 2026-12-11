// DEBUG builds only (compiled out of Release): how many of the app's own objects are alive.
#if DEBUG
#if canImport(Darwin)
import Darwin
#endif
import Foundation

/// How many instances of a class are alive now, by name, for a bench that asks whether a screen
/// that was left is freed (the open bench's `mem` line).
///
/// A class is counted by one stored property, with nothing in its `init` or `deinit`:
///
///     #if DEBUG
///     private let liveToken = LiveCount.Token("ChatTranscriptList")
///     #endif
///
/// The token is made with the object and freed with it. A count that rises by one with every
/// reopen of a screen names what is not freed.
public enum LiveCount {
    // generic-class-allow: made and freed on any thread; all it holds is its name.
    public final class Token: @unchecked Sendable {
        private let name: String

        public init(_ name: String) {
            self.name = name
            LiveCount.add(name, 1)
        }

        deinit { LiveCount.add(name, -1) }
    }

    private static let lock = NSLock()
    // concurrency-allow: read and written under `lock` only.
    nonisolated(unsafe) private static var live: [String: Int] = [:]
    // concurrency-allow: read and written under `lock` only.
    nonisolated(unsafe) private static var made: [String: Int] = [:]
    // concurrency-allow: read and written under `lock` only.
    nonisolated(unsafe) private static var planted: [AnyObject] = []

    private static func add(_ name: String, _ by: Int) {
        lock.lock()
        live[name, default: 0] += by
        if by > 0 { made[name, default: 0] += by }
        lock.unlock()
    }

    /// The instances alive now, by class name.
    public static var counts: [String: Int] {
        lock.lock()
        defer { lock.unlock() }
        return live
    }

    /// The instances ever made, by class name.
    public static var totals: [String: Int] {
        lock.lock()
        defer { lock.unlock() }
        return made
    }

    /// `CMUX_MOBILE_LIVE_PLANT=NAME`: every instance of that class is kept for good, on purpose,
    /// so a run can show that the counts and the footprint both report an object that is never freed.
    public static let plantName = ProcessInfo.processInfo.environment["CMUX_MOBILE_LIVE_PLANT"] ?? ""

    /// Keeps `object` for good when its class is the planted one.
    public static func plant(_ name: String, _ object: AnyObject) {
        guard !plantName.isEmpty, name == plantName else { return }
        lock.lock()
        planted.append(object)
        lock.unlock()
    }

    public static var plantedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return planted.count
    }

    #if canImport(Darwin)
    /// The malloc heap of the whole process: megabytes in use, megabytes the zones hold from the
    /// system, and the blocks in use. A footprint that grows while `inUse` stays is not the heap's
    /// objects (pages the zones keep, or memory that is not malloc's: layers' pixels, mapped files).
    public static var heap: (inUseMB: Double, heldMB: Double, blocks: Int) {
        var stats = malloc_statistics_t()
        malloc_zone_statistics(nil, &stats)
        return (Double(stats.size_in_use) / 1_048_576, Double(stats.size_allocated) / 1_048_576, Int(stats.blocks_in_use))
    }
    #endif
}
#endif
