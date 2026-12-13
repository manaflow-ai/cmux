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
/// A thread pings the main queue. While a ping waits unanswered, it signals the main thread every
/// `sampleEvery`, and the handler records the thread's own stack into a buffer made beforehand.
/// When the ping is answered at last, a wait of `bar` or more is a hold: it goes out with how long
/// the main thread was held, how much of that the thread itself ran, and its causes (`cause`: the
/// app's innermost function on each stack), each with its share of the hold, which the monitor
/// adds up by. Only the names of the app's and the system's functions leave the app: no argument,
/// no value.
final class PerfStallSampler: Sendable {
    static let shared = PerfStallSampler()
    /// A ping unanswered this long is a hold. Under one 60 Hz frame (16.7 ms), so a hold that
    /// costs a single frame is named too: a recording of 2026-12-05 had 173 freezes in a scrolling
    /// list, 171 of them one to three frames long, and at the earlier 60 ms none of those had a
    /// stack. A ping goes out every `gap`, so a hold of `bar + gap` is always caught and a shorter
    /// one often.
    static let bar: TimeInterval = 0.012
    /// A ping takes the main thread's stack each time it has waited this much longer. One stack,
    /// taken at `bar`, named whatever ran 12 ms into every hold: an apply that follows 10 ms of
    /// other work took the whole hold's time, every time, and the work before it none
    /// (2026-12-06). The cost is one `backtrace` on the main thread for each `sampleEvery` it is
    /// busy without a break.
    static let sampleEvery: TimeInterval = 0.004
    /// Stacks kept of one hold (the first ones: a hold this long is a freeze, named by then).
    static let samplesKept = 64
    /// The pause between a ping answered and the next.
    static let gap: UInt32 = 8000
    /// `CMUX_MOBILE_STALL_STACKS=MS` (a bench's launch environment): every hold of the main thread
    /// of MS or longer is appended to Documents/stall-stacks.log, one line each: the app's uptime in
    /// seconds, the hold's milliseconds and the stack. The scroll bench's runner reads the file
    /// beside its own frame times, so a slow frame has a name (the app's work, a lock, or nothing
    /// at all: a host that did not run the app).
    private static let logBarMs: Double? = ProcessInfo.processInfo.environment["CMUX_MOBILE_STALL_STACKS"]
        .flatMap(Double.init).flatMap { $0 >= 8 ? $0 : nil }

    @MainActor
    static func startLogIfRequested() {
        guard let least = logBarMs,
              let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let file = folder.appending(path: "stall-stacks.log")
        try? FileManager.default.removeItem(at: file)
        FileManager.default.createFile(atPath: file.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: file) else { return }
        shared.start { hold in
            guard hold.ms >= least else { return }
            // One line a hold, as before: the stack that took the most of it.
            let stack = hold.parts.max { $0.ms < $1.ms }?.stack ?? "no stack"
            // The hold's own CPU time last: on a loaded host a hold with little of it was the host's.
            let line = String(format: "%.3f %.1f ", ProcessInfo.processInfo.systemUptime, hold.ms) + stack
                + String(format: " |cpu=%.1f", hold.cpuMs) + "\n"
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

    /// Deep enough for a SwiftUI update inside a layout pass to reach the function that began it (`root`).
    private static let depth: Int32 = 256
    nonisolated(unsafe) private static let frames = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: 256)
    nonisolated(unsafe) private static var captured: Int32 = 0
    nonisolated(unsafe) private static var mainThread: pthread_t?
    nonisolated(unsafe) private static var mainPort: thread_act_t = 0

    /// One cause's part of a hold: its share of the hold's time, and the first stack that named
    /// it, as one line, innermost first.
    struct Part: Sendable, Equatable {
        var cause: String
        var ms: Double
        var stack: String
    }

    /// One hold of the main thread: how long, how much of it the thread itself ran (the rest it
    /// waited: for another process, the disk, a lock, or a core), its causes, and the same time
    /// shared by what began the work (`root`; a part's `stack` is empty there).
    struct Hold: Sendable, Equatable {
        var ms: Double
        var cpuMs: Double
        var parts: [Part]
        var roots: [Part] = []
        /// When the hold ended (seconds since 1970), and the stacks taken of it. A hold with none
        /// (`notRunning`) is one the main thread never took the signal in: it was not running.
        var endedAt: Double = 0
        var stacks = 0
        /// The longest the sampler's own thread went without running during the hold (ms). It
        /// wakes every few milliseconds: a long gap says the process was not run at all (the app
        /// suspended, or a host with no core to give), which is not the main thread's work.
        var gapMs: Double = 0
    }

    /// The cause of a hold no stack was taken of: the main thread took no signal for as long as
    /// it was held, so it ran nothing of its own (a wait in the kernel that no signal ends, or no
    /// core to run on). `start`'s reader never gets such a hold (as before); `listen`'s do, so a
    /// hold that was all waiting has a record.
    static let notRunning = "not running: the main thread took no signal (a kernel wait, or no core)"

    typealias Report = @MainActor @Sendable (Hold) -> Void

    private struct State {
        var generation = 0
        var running = false
        var report: Report?
        /// Others that read each hold beside `report` (the dashboard's uplink), by `listen`'s token.
        var listeners: [Int: Report] = [:]
        var nextListener = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Starts (once per stop), from the main thread. `report` gets each hold.
    @MainActor
    func start(report: @escaping Report) {
        let generation: Int? = state.withLock { state in
            guard state.report == nil else { return nil }
            state.report = report
            return Self.wake(&state)
        }
        if let generation { run(generation) }
    }

    func stop() {
        state.withLock { state in
            state.report = nil
            if state.listeners.isEmpty { state.running = false }
        }
    }

    /// Another reader of each hold, beside `start`'s (the monitor's or the bench log's): the
    /// watcher runs while either wants it. From the main thread; `unlisten` with the token ends it.
    @MainActor
    func listen(_ report: @escaping Report) -> Int {
        let (token, generation): (Int, Int?) = state.withLock { state in
            state.nextListener += 1
            state.listeners[state.nextListener] = report
            return (state.nextListener, Self.wake(&state))
        }
        if let generation { run(generation) }
        return token
    }

    func unlisten(_ token: Int) {
        state.withLock { state in
            state.listeners[token] = nil
            if state.listeners.isEmpty, state.report == nil { state.running = false }
        }
    }

    /// Marks the watcher wanted. The generation of the thread to start, or nil when one runs.
    private static func wake(_ state: inout State) -> Int? {
        guard !state.running else { return nil }
        state.running = true
        state.generation += 1
        return state.generation
    }

    @MainActor
    private func run(_ generation: Int) {
        if Self.mainThread == nil {
            Self.mainThread = pthread_self()
            Self.mainPort = pthread_mach_thread_np(pthread_self())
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

    private func watch(_ generation: Int) {
        // Each address's frame, kept between holds: the same functions hold the thread again and again.
        var known: [UnsafeMutableRawPointer: Frame] = [:]
        // The app's own code by the bundle's folder name: the path's lead differs between `/var` and `/private/var`.
        let app = "/\(Bundle.main.bundleURL.lastPathComponent)/"
        while state.withLock({ $0.running && $0.generation == generation }) {
            let answered = DispatchSemaphore(value: 0)
            let sent = DispatchTime.now().uptimeNanoseconds
            let cpuBefore = PerfReader.threadSeconds(Self.mainPort)
            // A stack a signal left after its own hold ended is nobody's.
            Self.captured = 0
            DispatchQueue.main.async { answered.signal() }
            var stacks: [[UnsafeMutableRawPointer]] = []
            // The stack the handler left since the last look, if any.
            func take() {
                let count = Int(Self.captured)
                guard count > 0 else { return }
                let addresses = (0..<count).compactMap { Self.frames[$0] }
                Self.captured = 0
                if !addresses.isEmpty, stacks.count < Self.samplesKept { stacks.append(addresses) }
            }
            var woke = sent
            var gap: UInt64 = 0
            // One stack in this many wakes. A hold longer than the buffer (64 stacks: a quarter of a
            // second) keeps every other stack it has and goes on half as often, so the stacks are of
            // the whole hold, not of its first part alone (2026-12-11: an 802 ms hold had stacks of
            // its first 290 ms, and its time was shared out by those).
            var every = 1
            var wakes = 0
            while answered.wait(timeout: .now() + Self.sampleEvery) == .timedOut {
                let now = DispatchTime.now().uptimeNanoseconds
                gap = max(gap, now &- woke)
                woke = now
                wakes += 1
                guard wakes % every == 0, let main = Self.mainThread else { continue }
                if stacks.count >= Self.samplesKept {
                    stacks = Self.thinned(stacks)
                    every *= 2
                    guard wakes % every == 0 else { continue }
                }
                // A thread waiting in the kernel where no signal reaches it (a read from the disk, a
                // page coming in) takes the signal when it comes back, before it runs anything else:
                // that stack, left since the last look, names the wait. Only with none is another sent.
                if Self.captured == 0 { pthread_kill(main, SIGUSR1) }
                // The handler runs on the main thread as soon as it is scheduled.
                var waited = 0
                while Self.captured == 0, waited < 40 {
                    usleep(250)
                    waited += 1
                }
                take()
            }
            // The same, for a signal taken between the last look and the answer.
            take()
            let ended = DispatchTime.now().uptimeNanoseconds
            gap = max(gap, ended &- woke)
            let ms = Double(ended - sent) / 1_000_000
            if ms >= Self.bar * 1000, ms < Self.ceiling {
                let cpuMs = max(0, PerfReader.threadSeconds(Self.mainPort) - cpuBefore) * 1000
                let endedAt = Date().timeIntervalSince1970
                if known.count > 50_000 { known = [:] }
                var began: [(line: String, cause: String)] = []
                let described = stacks.map { stack -> (line: String, cause: String) in
                    let frames = stack.map { address -> Frame in
                        if let frame = known[address] { return frame }
                        let frame = Self.frame(address, app: app)
                        known[address] = frame
                        return frame
                    }
                    began.append(("", Self.root(frames)))
                    return (Self.line(frames), Self.cause(frames))
                }
                var hold = Hold(ms: ms, cpuMs: min(cpuMs, ms), parts: Self.parts(described, ms: ms), roots: Self.parts(began, ms: ms),
                                endedAt: endedAt, stacks: stacks.count, gapMs: Double(gap) / 1_000_000)
                if stacks.isEmpty {
                    hold.parts = [Part(cause: Self.notRunning, ms: ms, stack: "no stack")]
                    hold.roots = [Part(cause: Self.notRunning, ms: ms, stack: "")]
                }
                // The monitor and the bench log get the holds that have a stack, as before; the listeners get every hold.
                let named = !stacks.isEmpty
                let reports: [Report] = state.withLock { state in
                    var all: [Report] = []
                    guard state.generation == generation else { return all }
                    if named, let report = state.report { all.append(report) }
                    for token in state.listeners.keys.sorted() {
                        if let listener = state.listeners[token] { all.append(listener) }
                    }
                    return all
                }
                if !reports.isEmpty {
                    let held = hold
                    Task { @MainActor in
                        for report in reports { report(held) }
                    }
                }
            }
            usleep(Self.gap)
        }
    }

    /// Every other one, the first kept: a full buffer's stacks at half the rate.
    static func thinned<T>(_ stacks: [T]) -> [T] {
        stride(from: 0, to: stacks.count, by: 2).map { stacks[$0] }
    }

    /// A hold's time shared among its stacks' causes, each stack an equal part of it; the most
    /// time first, each cause with the first stack that named it.
    static func parts(_ stacks: [(line: String, cause: String)], ms: Double) -> [Part] {
        guard !stacks.isEmpty else { return [] }
        let share = ms / Double(stacks.count)
        var parts: [Part] = []
        var place: [String: Int] = [:]
        for stack in stacks {
            if let index = place[stack.cause] {
                parts[index].ms += share
            } else {
                place[stack.cause] = parts.count
                parts.append(Part(cause: stack.cause, ms: share, stack: stack.line))
            }
        }
        return parts.sorted { ($0.ms, $1.cause) > ($1.ms, $0.cause) }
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

    /// The stall's own frames: the handler and the signal trampoline are the sampler's.
    /// (On a phone the trampoline has no name: it is the innermost frame of libsystem_platform.)
    private static func held(_ all: [Frame]) -> [Frame] {
        var frames = all
        if let trampoline = frames.prefix(4).firstIndex(where: { $0.symbol == "_sigtramp" || $0.image == "libsystem_platform.dylib" }) {
            frames.removeFirst(trampoline + 1)
        }
        return frames
    }

    /// What to add a hold up by: the app's innermost function on the stack (who asked for the
    /// work, whatever system code it was in by then). Two holds of one cause differ only below it.
    /// The app's entry point is on every stack and a copy the compiler made is nobody's request,
    /// so neither is a cause; a stack with nothing else of the app's (UIKit drawing a frame by
    /// itself) is the innermost system function with a name outside the language runtimes, and
    /// with none, the library it was in.
    static func cause(_ all: [Frame]) -> String {
        let frames = held(all)
        // By its short name: a copy the linker merged with another carries a lead (`merged outlined ...`).
        if let own = frames.first(where: { $0.own && asks(short($0.symbol)) }) { return short(own.symbol) }
        guard let leaf = frames.first else { return "no stack" }
        let named = frames.first { !$0.own && !runtimes.contains($0.image) && $0.past <= nameReach && $0.symbol != "?" && !$0.symbol.hasPrefix("<") }
        return named.map { "system: \(short($0.symbol)) (\($0.image))" } ?? "system: \(leaf.image)"
    }

    /// What began the work on a stack: the app's outermost function on it (a display-link tick, a
    /// view's body, the list's apply), where `cause` is its innermost. The causes say which
    /// function ran; this says for whom: a text measured inside a layout pass reads the same in
    /// both the scroll's cells and an apply's, and only its root tells them apart.
    static func root(_ all: [Frame]) -> String {
        let frames = held(all)
        if let own = frames.last(where: { $0.own && asks(short($0.symbol)) }) { return short(own.symbol) }
        return "system"
    }

    /// Libraries every stack ends in, whatever asked for the work.
    private static let runtimes: Set<String> = ["libobjc.A.dylib", "libswiftCore.dylib", "libsystem_malloc.dylib", "libsystem_platform.dylib",
                                                "libsystem_kernel.dylib", "libsystem_c.dylib", "libdispatch.dylib", "CoreFoundation"]

    /// Whether one of the app's own functions asked for work: not its entry point, and not a
    /// copy, a release or a thunk the compiler wrote.
    static func asks(_ symbol: String) -> Bool {
        guard symbol != "main", symbol != "?", !symbol.hasSuffix("_main") else { return false }
        for made in ["outlined ", "initializeWithCopy ", "initializeWithTake ", "assignWithCopy ", "assignWithTake ", "destroy value witness",
                     "value witness", "type metadata", "__swift_", "block_copy_helper", "block_destroy_helper", "@objc completion handler"] {
            if symbol.hasPrefix(made) { return false }
        }
        return true
    }

    /// The stack as one line, innermost first: the frames under the signal handler dropped, the
    /// innermost `leafFrames` (what was running), then the app's own frames up to `appFrames`
    /// (who asked for it). A system frame is its library and its place in it (`UIKitCore+0x1a2b`),
    /// which the phone's symbol files on a Mac turn into a name (`atos -offset`); a phone knows the
    /// names of the functions a library exports only.
    static func line(_ all: [Frame]) -> String {
        let frames = held(all)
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
        for lead in ["protocol witness for ", "partial apply forwarder for ", "reabstraction thunk helper ", "merged ", "specialized "] {
            if text.hasPrefix(lead) { text.removeFirst(lead.count) }
        }
        // A copy the optimizer made for some arguments reads `function signature specialization
        // <Arg[1] = Dead> of NAME` (and one inside another): the function is what follows, and
        // the lead would use up the length a long name needs.
        for _ in 0..<4 {
            guard let lead = ["generic specialization ", "function signature specialization "].first(where: { text.hasPrefix($0) }) else { break }
            if let of = text.range(of: "> of ") {
                text.removeSubrange(text.startIndex..<of.upperBound)
            } else {
                text.removeFirst(lead.count)
            }
        }
        if text.count > 140 { text = String(text.prefix(137)) + "..." }
        return text
    }
}
#endif
