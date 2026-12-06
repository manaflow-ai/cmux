// DEBUG and Demo builds only: names what held the main thread (Settings > Developer > Performance).
#if os(iOS) && DEBUG
import Darwin
import Foundation
import os

/// Says what the main thread was running when it stopped answering. The monitor's stall events
/// say how long a frame took and how much of it the Workspaces list's own work was; on a real
/// phone most of a long one was neither (2026-12-04, 19 rows: 391 ms at rest, 5 ms of it the
/// list's). This names the rest.
///
/// A thread pings the main queue. When a ping has waited `bar` unanswered, it signals the main
/// thread, whose handler records its own stack into a buffer made beforehand; when the ping is
/// answered at last, the stack goes out with how long the main thread was held. Only the names of
/// the app's and the system's functions leave the app: no argument, no value.
final class PerfStallSampler: Sendable {
    static let shared = PerfStallSampler()
    /// A ping unanswered this long takes the main thread's stack.
    /// (`CMUX_MOBILE_STALL_STACKS=MS` lowers it for a bench run: `startLogIfRequested`.)
    static let bar: TimeInterval = logBarMs.map { $0 / 1000 } ?? 0.06
    private static let logBarMs: Double? = ProcessInfo.processInfo.environment["CMUX_MOBILE_STALL_STACKS"]
        .flatMap(Double.init).flatMap { $0 >= 8 ? $0 : nil }

    /// `CMUX_MOBILE_STALL_STACKS=MS` (a bench's launch environment): every hold of the main thread
    /// longer than MS is appended to Documents/stall-stacks.log, one line each: the app's uptime in
    /// seconds, the hold's milliseconds and the stack. The scroll bench's runner reads the file
    /// beside its own frame times, so a slow frame has a name (the app's work, a lock, or nothing
    /// at all: a host that did not run the app).
    @MainActor
    static func startLogIfRequested() {
        guard logBarMs != nil,
              let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let file = folder.appending(path: "stall-stacks.log")
        try? FileManager.default.removeItem(at: file)
        FileManager.default.createFile(atPath: file.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: file) else { return }
        shared.start { ms, stack in
            let line = String(format: "%.3f %.1f ", ProcessInfo.processInfo.systemUptime, ms) + stack + "\n"
            try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
        }
    }
    /// A hold longer than this is the app suspended, not the main thread busy.
    static let ceiling: Double = 10_000
    /// Frames kept of one stack: the innermost, then the app's own.
    static let leafFrames = 14
    static let appFrames = 10
    /// A system function's name is kept only this near its start: past it, the nearest name the
    /// library exports is another function's (most of UIKit's are not exported at all).
    static let nameReach: UInt = 4096

    private static let depth: Int32 = 128
    nonisolated(unsafe) private static let frames = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: 128)
    nonisolated(unsafe) private static var captured: Int32 = 0
    nonisolated(unsafe) private static var mainThread: pthread_t?

    private struct State {
        var generation = 0
        var running = false
        var report: (@MainActor @Sendable (Double, String) -> Void)?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Starts (once per stop), from the main thread. `report` gets each hold: its milliseconds
    /// and its stack as one line, innermost first.
    @MainActor
    func start(report: @escaping @MainActor @Sendable (Double, String) -> Void) {
        let generation: Int? = state.withLock { state in
            guard !state.running else { return nil }
            state.running = true
            state.generation += 1
            state.report = report
            return state.generation
        }
        guard let generation else { return }
        if Self.mainThread == nil {
            Self.mainThread = pthread_self()
            // The first call binds `backtrace` itself: never from the signal handler.
            _ = backtrace(Self.frames, Self.depth)
            var action = sigaction()
            action.__sigaction_u.__sa_handler = { _ in
                // Async-signal context: only a backtrace into the buffer made beforehand.
                PerfStallSampler.captured = backtrace(PerfStallSampler.frames, PerfStallSampler.depth)
            }
            sigemptyset(&action.sa_mask)
            action.sa_flags = SA_RESTART
            sigaction(SIGUSR1, &action, nil)
        }
        let thread = Thread { [self] in watch(generation) }
        thread.name = "cmux.perf-stall-sampler"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func stop() {
        state.withLock { state in
            state.running = false
            state.report = nil
        }
    }

    private func watch(_ generation: Int) {
        while state.withLock({ $0.running && $0.generation == generation }) {
            let answered = DispatchSemaphore(value: 0)
            let sent = DispatchTime.now().uptimeNanoseconds
            DispatchQueue.main.async { answered.signal() }
            if answered.wait(timeout: .now() + Self.bar) == .timedOut, let main = Self.mainThread {
                Self.captured = 0
                pthread_kill(main, SIGUSR1)
                // The handler runs on the main thread as soon as it is scheduled.
                var waited = 0
                while Self.captured == 0, waited < 40 {
                    usleep(250)
                    waited += 1
                }
                let addresses = (0..<Int(Self.captured)).compactMap { Self.frames[$0] }
                answered.wait()
                let ms = Double(DispatchTime.now().uptimeNanoseconds - sent) / 1_000_000
                if ms < Self.ceiling, !addresses.isEmpty {
                    let stack = Self.describe(addresses)
                    let report = state.withLock { $0.generation == generation ? $0.report : nil }
                    if let report { Task { @MainActor in report(ms, stack) } }
                }
            }
            usleep(8000)
        }
    }

    // MARK: Names

    private typealias Demangle = @convention(c) (UnsafePointer<CChar>?, Int, UnsafeMutablePointer<CChar>?, UnsafeMutablePointer<Int>?, UInt32) -> UnsafeMutablePointer<CChar>?

    private static let swiftDemangle: Demangle? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "swift_demangle") else { return nil }
        return unsafeBitCast(symbol, to: Demangle.self)
    }()

    static func demangle(_ name: String) -> String {
        guard name.hasPrefix("$s") || name.hasPrefix("_$s"), let swiftDemangle else { return name }
        return name.withCString { raw in
            guard let result = swiftDemangle(raw, strlen(raw), nil, nil, 0) else { return name }
            defer { free(result) }
            return String(cString: result)
        }
    }

    /// One frame: the image it is in, its function, whether the image is the app's own, where it
    /// is in the image, and how far past the named function's start.
    struct Frame: Equatable {
        var image: String
        var symbol: String
        var own: Bool
        var offset: UInt = 0
        var past: UInt = 0
    }

    private static func frame(_ address: UnsafeMutableRawPointer, app: String) -> Frame {
        var info = Dl_info()
        guard dladdr(address, &info) != 0 else { return Frame(image: "?", symbol: "?", own: false) }
        let path = info.dli_fname.map { String(cString: $0) } ?? "?"
        let image = (path as NSString).lastPathComponent
        let symbol = info.dli_sname.map { demangle(String(cString: $0)) } ?? "?"
        // The app's own code: its executable, its debug dylib and the frameworks it carries
        // (never a system image, which lives outside the bundle).
        let at = UInt(bitPattern: address)
        return Frame(image: image, symbol: symbol, own: path.contains(app),
                     offset: info.dli_fbase.map { at &- UInt(bitPattern: $0) } ?? 0,
                     past: info.dli_saddr.map { at &- UInt(bitPattern: $0) } ?? .max)
    }

    /// The stack as one line, innermost first: the frames under the signal handler dropped, the
    /// innermost `leafFrames` (what was running), then the app's own frames up to `appFrames`
    /// (who asked for it). A system frame is its library and its place in it (`UIKitCore+0x1a2b`),
    /// which the phone's symbol files on a Mac turn into a name (`atos -offset`); a phone knows the
    /// names of the functions a library exports only.
    static func describe(_ addresses: [UnsafeMutableRawPointer]) -> String {
        // By the bundle's own folder name: the path's lead differs between `/var` and `/private/var`.
        let app = "/\(Bundle.main.bundleURL.lastPathComponent)/"
        return line(addresses.map { frame($0, app: app) })
    }

    static func line(_ all: [Frame]) -> String {
        // The handler and the signal trampoline are the sampler's, not the stall's.
        // (On a phone the trampoline has no name: it is the innermost frame of libsystem_platform.)
        var frames = all
        if let trampoline = frames.prefix(4).firstIndex(where: { $0.symbol == "_sigtramp" || $0.image == "libsystem_platform.dylib" }) {
            frames.removeFirst(trampoline + 1)
        }
        var kept: [String] = []
        var own = 0
        for (index, frame) in frames.enumerated() {
            let leaf = index < leafFrames
            guard leaf || (frame.own && own < appFrames) else { continue }
            if frame.own { own += 1 }
            kept.append(name(frame))
        }
        return kept.isEmpty ? "no stack" : kept.joined(separator: " ← ")
    }

    /// One frame as text: the app's own function by name; a system one by its library and place,
    /// with its name when the library exports it.
    static func name(_ frame: Frame) -> String {
        if frame.own { return short(frame.symbol) }
        let place = "\(frame.image)+0x\(String(frame.offset, radix: 16))"
        let named = frame.past <= nameReach && frame.symbol != "?" && !frame.symbol.hasPrefix("<")
        return named ? "\(short(frame.symbol)) (\(place))" : place
    }

    /// A demangled name without its generic and closure detail, cut to a readable length.
    static func short(_ symbol: String) -> String {
        var text = symbol
        for lead in ["protocol witness for ", "partial apply forwarder for ", "reabstraction thunk helper ", "merged ", "specialized ", "generic specialization "] {
            if text.hasPrefix(lead) { text.removeFirst(lead.count) }
        }
        if text.count > 140 { text = String(text.prefix(137)) + "..." }
        return text
    }
}
#endif
