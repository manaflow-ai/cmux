// DEBUG and Demo builds only (compiled out of Release): what the main thread ran in one frame of the scroll bench.
#if DEBUG && os(iOS)
import Darwin
import Foundation

/// The main thread's stack every millisecond, kept for the last few seconds, so the scroll bench
/// can say what a slow frame was made of (`CMUX_MOBILE_CHAT_BENCH_SAMPLE=1`). The bench's own
/// counters name about half of a heavy frame's main-thread time; a host-side `sample` names all of
/// it but adds it up over the whole run, and one frame of 30 ms in a run of 200 s is lost in that.
///
/// A thread signals the main thread, whose handler writes the time and its return addresses into
/// a ring made beforehand (nothing else: it runs in a signal handler). Names are looked up when
/// the bench asks for a frame's samples. A run with it on is not timing evidence: each sample
/// costs the main thread a backtrace.
enum ChatFrameSampler {
    static let benchSamples = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_BENCH_SAMPLE"] == "1"
    static let isEnabled = benchSamples || stallDump != nil

    /// `CMUX_MOBILE_STALL_DUMP=PATH` (a UI test's own file): when the main thread has not gone to sleep for
    /// `stallSeconds` (one long call, or turn after turn of work), the stacks it ran in that time are added up and appended to PATH, once per
    /// stall, from the sampling thread (the main thread is the one stuck). A UI test reads the file after an
    /// app stopped answering it (`ChatJumpTopRapidUITests`).
    static let stallDump = ProcessInfo.processInfo.environment["CMUX_MOBILE_STALL_DUMP"].flatMap { $0.isEmpty ? nil : $0 }
    private static let stallSeconds = 1.0
    /// When the main run loop last went to sleep or woke (`mach_absolute_time`), written on the main thread.
    nonisolated(unsafe) private static var mainBeat: UInt64 = 0
    /// The main run loop is asleep (between its `beforeWaiting` and `afterWaiting`): idle, not stalled.
    nonisolated(unsafe) private static var mainAsleep = false

    private static let depth = 64
    private static let slots = 8192
    nonisolated(unsafe) private static let addresses = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: 8192 * 64)
    nonisolated(unsafe) private static let counts = UnsafeMutablePointer<Int32>.allocate(capacity: 8192)
    nonisolated(unsafe) private static let times = UnsafeMutablePointer<UInt64>.allocate(capacity: 8192)
    nonisolated(unsafe) private static var written = 0
    nonisolated(unsafe) private static var mainThread: pthread_t?

    @MainActor
    static func startIfRequested() {
        guard isEnabled, mainThread == nil else { return }
        counts.update(repeating: 0, count: slots)
        times.update(repeating: 0, count: slots)
        // The first call binds `backtrace` itself: never from the signal handler.
        _ = backtrace(addresses, Int32(depth))
        mainThread = pthread_self()
        var action = sigaction()
        action.__sigaction_u.__sa_handler = { _ in
            // Async-signal context: the clock and a backtrace into the ring, nothing else.
            let slot = ChatFrameSampler.written % 8192
            ChatFrameSampler.times[slot] = mach_absolute_time()
            ChatFrameSampler.counts[slot] = backtrace(ChatFrameSampler.addresses + slot * 64, 64)
            ChatFrameSampler.written += 1
        }
        sigemptyset(&action.sa_mask)
        action.sa_flags = SA_RESTART
        sigaction(SIGPROF, &action, nil)
        let main = pthread_self()
        if stallDump != nil {
            mainBeat = mach_absolute_time()
            let beat = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.afterWaiting.rawValue, true, 0) { _, activity in
                ChatFrameSampler.mainBeat = mach_absolute_time()
                ChatFrameSampler.mainAsleep = activity == .beforeWaiting
            }
            CFRunLoopAddObserver(CFRunLoopGetMain(), beat, .commonModes)
        }
        let thread = Thread {
            var timebase = mach_timebase_info_data_t()
            mach_timebase_info(&timebase)
            let scale = Double(timebase.numer) / Double(timebase.denom) / 1e9
            var dumpedBeat: UInt64 = 0
            while true {
                usleep(1000)
                pthread_kill(main, SIGPROF)
                guard let path = stallDump, !mainAsleep else { continue }
                let beat = mainBeat
                let stalled = Double(mach_absolute_time() &- beat) * scale
                if stalled >= stallSeconds, beat != dumpedBeat {
                    dumpedBeat = beat
                    writeStall(to: path, since: beat, seconds: stalled, scale: scale)
                }
            }
        }
        thread.name = "cmux.chat-frame-sampler"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// One frame's samples as taken: return addresses only, innermost first.
    struct Raw {
        fileprivate var stacks: [[UnsafeMutableRawPointer]]
    }

    /// The samples taken between two times (`CACurrentMediaTime`), copied out of the ring. Cheap:
    /// only the newest slots are read, back to the first one before `from`, and no name is looked
    /// up (`summary` does that, once the phase is over and nothing is being timed).
    @MainActor
    static func take(from: CFTimeInterval, to: CFTimeInterval) -> Raw? {
        // The bench's frames are sampled only when it asks (`CMUX_MOBILE_CHAT_BENCH_SAMPLE`), not for a stall dump alone.
        guard benchSamples, mainThread != nil else { return nil }
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let scale = Double(timebase.numer) / Double(timebase.denom) / 1e9
        var stacks: [[UnsafeMutableRawPointer]] = []
        var back = written - 1
        let oldest = max(0, written - slots)
        while back >= oldest {
            let slot = back % slots
            back -= 1
            let at = Double(times[slot]) * scale
            if at > to { continue }
            if at < from { break }
            guard counts[slot] > 0 else { continue }
            stacks.append((0..<Int(counts[slot])).compactMap { addresses[slot * depth + $0] })
        }
        return stacks.isEmpty ? nil : Raw(stacks: stacks)
    }

    /// A frame's samples added up by what the app was doing: `count` samples (about a millisecond
    /// each) under each chain of the app's own functions, innermost first, after the system
    /// function the thread was in. Idle samples (the run loop asleep) are counted apart.
    @MainActor
    static func summary(_ raw: Raw, top: Int = 8) -> [String: Any] {
        let app = "/\(Bundle.main.bundleURL.lastPathComponent)/"
        func name(_ address: UnsafeMutableRawPointer) -> (name: String, own: Bool) {
            if let known = names[address] { return known }
            var info = Dl_info()
            var made: (name: String, own: Bool) = ("?", false)
            if dladdr(address, &info) != 0 {
                let path = info.dli_fname.map { String(cString: $0) } ?? "?"
                let symbol = info.dli_sname.map { demangle(String(cString: $0)) } ?? (path as NSString).lastPathComponent
                made = (symbol, path.contains(app))
            }
            names[address] = made
            return made
        }
        var chains: [String: Int] = [:]
        // Each function's inclusive count (the samples it was on the stack for): what a frame was made of,
        // where the chains above split one cost over many leaves (glyphs drawn at commit, a layout's text).
        var inclusive: [String: Int] = [:]
        var idle = 0
        for addresses in raw.stacks {
            let stack = addresses.map(name)
            if stack.contains(where: { $0.name == "mach_msg2_trap" || $0.name == "mach_msg_overwrite" || $0.name == "__CFRunLoopServiceMachPort" }) {
                idle += 1
                continue
            }
            for function in Set(stack.map { short($0.name) }) { inclusive[function, default: 0] += 1 }
            // Under the handler and the trampoline: the first frame that is neither.
            let held = stack.drop { $0.name.contains("ChatFrameSampler.startIfRequested") || $0.name == "_sigtramp" || $0.name == "?" }
            let leaf = held.first { !$0.own }.map { short($0.name) } ?? "-"
            let own = held.filter { $0.own && $0.name != "main" }.prefix(5).map { short($0.name) }
            let system = held.filter { !$0.own }.dropFirst().prefix(own.isEmpty ? 6 : 0).map { short($0.name) }
            chains[([leaf] + own + system).joined(separator: " < "), default: 0] += 1
        }
        let ranked = chains.sorted { $0.value > $1.value }.prefix(top).map { "\($0.value) \($0.key)" }
        let ignored: Set<String> = ["?", "main", "start", "UIApplicationMain", "_sigtramp", "__CFRunLoopRun", "CFRunLoopRunSpecific",
                                    "GSEventRunModal", "__CFRunLoopDoObservers", "__CFRUNLOOP_IS_CALLING_OUT_TO_AN_OBSERVER_CALLBACK_FUNCTION__"]
        let heaviest = inclusive.filter { !ignored.contains($0.key) && !$0.key.contains("ChatFrameSampler") }
            .sorted { $0.value > $1.value || ($0.value == $1.value && $0.key < $1.key) }.prefix(40).map { "\($0.value) \($0.key)" }
        return ["samples": raw.stacks.count, "idle": idle, "top": ranked, "inclusive": heaviest]
    }

    @MainActor private static var names: [UnsafeMutableRawPointer: (name: String, own: Bool)] = [:]

    /// From the sampling thread: the samples since `since` added up by their app frames (up to 14, innermost
    /// first), appended to `path`. Names are looked up here, with no cache: this runs once per stall.
    private static func writeStall(to path: String, since: UInt64, seconds: Double, scale: Double) {
        let app = "/\(Bundle.main.bundleURL.lastPathComponent)/"
        var chains: [String: Int] = [:]
        var taken = 0
        var back = written - 1
        let oldest = max(0, written - slots)
        while back >= oldest, taken < 2000 {
            let slot = back % slots
            back -= 1
            if times[slot] < since { break }
            let count = Int(counts[slot])
            guard count > 0 else { continue }
            taken += 1
            var frames: [String] = []
            var leaf: String?
            for index in 0..<count {
                guard let address = addresses[slot * depth + index] else { continue }
                var info = Dl_info()
                guard dladdr(address, &info) != 0 else { continue }
                let file = info.dli_fname.map { String(cString: $0) } ?? "?"
                let symbol = info.dli_sname.map { short(demangle(String(cString: $0))) } ?? "?"
                if symbol.contains("ChatFrameSampler") || symbol == "_sigtramp" { continue }
                if file.contains(app) {
                    if frames.count < 14 { frames.append(symbol) }
                } else if leaf == nil, frames.isEmpty {
                    leaf = symbol
                }
            }
            chains[([leaf ?? "-"] + frames).joined(separator: "\n    < "), default: 0] += 1
        }
        var text = String(format: "STALL main thread busy, no sleep for %.2f s, %d samples\n", seconds, taken)
        for (chain, count) in chains.sorted(by: { $0.value > $1.value }).prefix(6) {
            text += "  \(count) samples:\n    \(chain)\n"
        }
        guard let data = text.data(using: .utf8) else { return }
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            FileManager.default.createFile(atPath: path, contents: data)
        }
    }

    private static func short(_ symbol: String) -> String {
        var text = symbol
        for lead in ["function signature specialization <", "generic specialization <", "merged ", "partial apply forwarder for ", "specialized "] where text.hasPrefix(lead) {
            if lead.hasSuffix("<"), let end = text.range(of: "> of ") { text = String(text[end.upperBound...]) } else { text = String(text.dropFirst(lead.count)) }
        }
        text = text.replacingOccurrences(of: "CmuxMobileAgentChat.", with: "")
        if let arrow = text.range(of: " -> ") { text = String(text[..<arrow.lowerBound]) }
        return text.count > 110 ? String(text.prefix(107)) + "..." : text
    }

    private typealias Demangle = @convention(c) (UnsafePointer<CChar>?, Int, UnsafeMutablePointer<CChar>?, UnsafeMutablePointer<Int>?, UInt32) -> UnsafeMutablePointer<CChar>?

    private static let swiftDemangle: Demangle? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "swift_demangle") else { return nil }
        return unsafeBitCast(symbol, to: Demangle.self)
    }()

    private static func demangle(_ name: String) -> String {
        guard name.hasPrefix("$s") || name.hasPrefix("_$s"), let swiftDemangle else { return name }
        return name.withCString { raw in
            guard let result = swiftDemangle(raw, strlen(raw), nil, nil, 0) else { return name }
            defer { free(result) }
            return String(cString: result)
        }
    }
}
#endif
