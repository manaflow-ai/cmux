import CCmuxLayoutCacheFFI
public import CmuxNextWakeups
import Foundation
import os

/// Metadata supplied by the window capture owner only after publishing the image.
public struct LaunchRecordImage: Sendable {
    /// `<build>/<window_id>/<generation>`, relative to the launch image directory (launch record v2).
    public let key: String
    /// The v1 name of ``key`` (launch record v1 stored a path); kept so no caller breaks.
    @available(*, deprecated, renamed: "key")
    public var path: String { key }
    public let pixelWidth: UInt32
    public let pixelHeight: UInt32

    public init(key: String, pixelWidth: UInt32, pixelHeight: UInt32) {
        self.key = key
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }
}

/// Debounced launch-record persistence shared by the app's window-record owner.
@MainActor
public final class AppLaunchRecord {
    private let bundleID: String?
    private let work: BackgroundWork
    private let restored: @MainActor () -> Bool
    private let socketPath: @MainActor () async -> String?
    private let snapshot: @MainActor ([String: LaunchRecordImage], String) -> LaunchRecordSnapshot
    private var images: [String: LaunchRecordImage] = [:]
    private lazy var writer: LaunchRecordWriter? = {
        guard let bundleID else { return nil }
        let url = LaunchTimesFile.supportDirectory(bundleID: bundleID)
            .appending(path: "launch-record.bin", directoryHint: .notDirectory)
        return LaunchRecordWriter(url: url, work: work) { [weak self] in
            guard let self else { return nil }
            let socket = await self.socketPath() ?? ""
            return self.snapshot(self.images, socket)
        }
    }()

    public init(bundleID: String?, work: BackgroundWork,
                restored: @escaping @MainActor () -> Bool,
                socketPath: @escaping @MainActor () async -> String?,
                snapshot: @escaping @MainActor ([String: LaunchRecordImage], String) -> LaunchRecordSnapshot) {
        self.bundleID = bundleID
        self.work = work
        self.restored = restored
        self.socketPath = socketPath
        self.snapshot = snapshot
    }

    /// The saves of this launch (`LaunchRecordWriter.saves`); none with no file to save to.
    public var saves: LaunchRecordSaves { writer?.saves ?? LaunchRecordSaves() }

    public func setImage(_ image: LaunchRecordImage?, forWindow id: String) {
        images[id] = image
        schedule()
    }

    public func schedule() {
        guard restored() else { return }
        writer?.schedule()
    }

    public func flush() async {
        guard restored() else { return }
        await writer?.flush()
    }
}

/// Writes every window's layout to `<support>/layout-cache/v1.json` (cmux-layout-cache), so the
/// next launch, relaunch or restart to update draws it already placed (Leo, 2026-11-24: "it's one
/// thing to say "ok this loads faster and settles without jostling" and it's another to say "ok
/// it's already loaded""). When to write is Rust's coalescer (250 ms after the last change, at
/// most 2 s after the first): Swift notes changes, arms one DemandTimer at its next due time (no
/// polling), gathers the windows' values on the main actor, and encodes, compares and writes the
/// JSON on BackgroundWork's files lane (the main thread neither encodes nor parses it).
/// The quit and the update's relaunch flush it (`flush`, `flushNow`); only `writeBeforeExit`, the last
/// chance in `applicationWillTerminate`, writes on the main thread.
@MainActor
public final class LayoutCacheWriter {
    private let path: String?
    private let work: BackgroundWork
    private let restored: @MainActor () -> Bool
    /// Every window's values now, gathered on the main actor, as the encode of the cache's JSON
    /// (cmux-layout-cache `LayoutCache`) that runs off it; nil writes nothing.
    public typealias Snapshot = @MainActor () -> (@Sendable () -> String?)?
    private let snapshot: Snapshot
    /// The coalescer's address (0: none), a plain value, so the nonisolated deinit can free it; it
    /// is used on the main actor only (the coalescer is single-threaded).
    private let coalescerAddress: UInt
    private var coalescer: OpaquePointer? { OpaquePointer(bitPattern: coalescerAddress) }
    private let timer = DemandTimer(owner: "layout-cache.write")
    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "layout-cache")
    /// The JSON last on disk and its coalescer key (`cmux_layout_cache_write_keyed`): an unchanged
    /// snapshot writes nothing, compared off the main actor. (Rust's coalescer has the same check,
    /// `needs_write`, but its C ABI joins it to the write.)
    private var lastWritten: (json: String, key: UInt64)?
    /// Counts notes, so one that lands during a write is noted again after `wrote` clears it.
    private var generation: UInt64 = 0
    private var requested = false
    private var drain: Task<Void, Never>?
    /// The windows' values `flushNow` gathered, for the drain's next write in place of a fresh gather
    /// (the windows may leave the screen before it runs), and the `generation` they were gathered at.
    private var pinned: (@Sendable () -> String?)?
    private var pinnedGeneration: UInt64?

    public convenience init(bundleID: String?, work: BackgroundWork,
                            restored: @escaping @MainActor () -> Bool,
                            snapshot: @escaping Snapshot) {
        self.init(path: bundleID.flatMap { bundleID in
            let support = LaunchTimesFile.supportDirectory(bundleID: bundleID).path
            guard let raw = cmux_layout_cache_path(support) else { return nil }
            defer { cmux_layout_cache_string_free(raw) }
            return String(cString: raw)
        }, work: work, restored: restored, snapshot: snapshot)
    }

    /// The cache at `path` (nil writes nothing); tests give a temporary one.
    init(path: String?, work: BackgroundWork,
         restored: @escaping @MainActor () -> Bool,
         snapshot: @escaping Snapshot) {
        self.path = path
        self.work = work
        self.restored = restored
        self.snapshot = snapshot
        coalescerAddress = path == nil ? 0 : UInt(bitPattern: cmux_layout_cache_coalescer_new())
    }

    nonisolated deinit {
        if let coalescer = OpaquePointer(bitPattern: coalescerAddress) { cmux_layout_cache_coalescer_free(coalescer) }
    }

    /// Monotonic ms for the coalescer (its debounce, not a wall clock).
    private static func nowMs() -> UInt64 { UInt64(exactly: (ProcessInfo.processInfo.systemUptime * 1000).rounded(.down)) ?? 0 }

    /// A window's state or geometry changed (`WindowRecordSaver`): write once it settles.
    public func note() {
        guard restored(), let coalescer else { return }
        generation &+= 1
        cmux_layout_cache_coalescer_note(coalescer, Self.nowMs())
        arm()
    }

    /// One timer at the coalescer's next due time; none when nothing is pending.
    private func arm() {
        guard let coalescer else { return }
        let due = cmux_layout_cache_coalescer_next_due_ms(coalescer)
        guard due >= 0 else { return timer.cancel() }
        let wait = max(0, due - Int64(clamping: Self.nowMs()))
        timer.schedule(after: .milliseconds(wait)) { @MainActor [weak self] in self?.fire() }
    }

    private func fire() {
        guard let coalescer else { return }
        guard cmux_layout_cache_coalescer_due(coalescer, Self.nowMs()) else { return arm() }
        request()
    }

    /// The quit (`QuitCoordinator`) and the update's relaunch (`willRelaunch`) await this: what is
    /// pending is written now, after any write in flight, so an older one cannot land after it.
    public func flush() async {
        timer.cancel()
        guard restored(), let coalescer else { return }
        // What `flushNow` gathered, with no change noted since, is what this would write: await it
        // rather than gather again (the update relaunch's windows have left the screen by now).
        let covered = drain != nil && pinnedGeneration == generation
        if !covered, cmux_layout_cache_coalescer_flush_now(coalescer) || lastWritten == nil { request() }
        await drain?.value
    }

    /// Where the caller cannot await (quit requested, update relaunch decided): the windows' values
    /// are gathered now, on the main actor, and the drain encodes, compares and writes them on
    /// BackgroundWork's files lane, after any write in flight (so an older one cannot land after
    /// it); the quit's awaited `flush` waits for that write. The main thread never touches the disk
    /// here: the write's rename held it 2.4 s at an update relaunch (hang b47f440629). When `force`
    /// is true (an update relaunch about to hide windows), the values are gathered even if the
    /// coalescer was not marked dirty (the drain still skips a JSON equal to `lastWritten`).
    public func flushNow(force: Bool = false) {
        timer.cancel()
        guard restored(), let coalescer, path != nil,
              force || cmux_layout_cache_coalescer_flush_now(coalescer) || lastWritten == nil,
              let encode = snapshot() else { return }
        pinned = encode
        pinnedGeneration = generation
        request()
    }

    /// The last chance, in `applicationWillTerminate` (nothing after it can await, and the process
    /// ends after it returns): what the quit's awaited `flush` missed is written on this thread. After
    /// that flush nothing is pending and this writes nothing. With a write in flight it only asks the
    /// drain for one more (a write here could land before the older one in flight).
    public func writeBeforeExit() {
        timer.cancel()
        guard restored(), let coalescer, let path,
              cmux_layout_cache_coalescer_flush_now(coalescer) || lastWritten == nil else { return }
        guard drain == nil else { requested = true; return }
        guard let json = snapshot()?() else { return }
        if let last = lastWritten, json == last.json { return }
        var key: UInt64 = 0
        if cmux_layout_cache_write_keyed(path, json, &key) == 0 {
            lastWritten = (json, key)
            _ = cmux_layout_cache_coalescer_wrote_key(coalescer, key)
        } else {
            logger.error("layout cache write failed at exit")
        }
    }

    /// What one off-main write did (`request`).
    private enum Write: Sendable {
        case nothing
        case unchanged(key: UInt64)
        case wrote(json: String, key: UInt64)
        case failed(Int32)
    }

    private func request() {
        requested = true
        guard drain == nil else { return }
        // task-owner: drain; flush awaits it at quit and relaunch, and it releases itself after the last write.
        drain = Task { [self] in
            while requested {
                requested = false
                let gathered = pinned
                pinned = nil
                guard let path, let coalescer, let encode = gathered ?? snapshot() else { continue }
                let last = lastWritten, noted = generation
                do {
                    let outcome = try await work.run(.bestEffort, mayBlock: .files, shutdown: .blockShutdown) { () -> Write in
                        guard let json = encode() else { return .nothing }
                        if let last, json == last.json { return .unchanged(key: last.key) }
                        var key: UInt64 = 0
                        let result = cmux_layout_cache_write_keyed(path, json, &key)
                        return result == 0 ? .wrote(json: json, key: key) : .failed(result)
                    }
                    switch outcome {
                    case .nothing: continue
                    case .unchanged(let key): _ = cmux_layout_cache_coalescer_wrote_key(coalescer, key)
                    case .wrote(let json, let key):
                        lastWritten = (json, key)
                        _ = cmux_layout_cache_coalescer_wrote_key(coalescer, key)
                        // A change noted while the file was written is not in it: note it again.
                        if generation != noted { cmux_layout_cache_coalescer_note(coalescer, Self.nowMs()) }
                        arm()
                    case .failed(let result):
                        // Still pending: the next change's note writes it again (no retry timer on a disk that refuses).
                        logger.error("layout cache write failed: \(result, privacy: .public)")
                    }
                } catch {
                    logger.error("layout cache write skipped: \(String(describing: error), privacy: .public)")
                }
            }
            drain = nil
        }
    }
}
