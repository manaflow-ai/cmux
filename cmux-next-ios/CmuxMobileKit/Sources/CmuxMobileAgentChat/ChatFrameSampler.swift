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
    static let isEnabled = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_BENCH_SAMPLE"] == "1"

    /// Deep enough to reach the app's own function under a SwiftUI update (the open bench's profile);
    /// 16 MB, held only while the sampler is on.
    private static let depth = 256
    private static let slots = 8192
    nonisolated(unsafe) private static let addresses = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: 8192 * 256)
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
            ChatFrameSampler.counts[slot] = backtrace(ChatFrameSampler.addresses + slot * 256, 256)
            ChatFrameSampler.written += 1
        }
        sigemptyset(&action.sa_mask)
        action.sa_flags = SA_RESTART
        sigaction(SIGPROF, &action, nil)
        let main = pthread_self()
        let thread = Thread {
            while true {
                usleep(1000)
                pthread_kill(main, SIGPROF)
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
        guard isEnabled, mainThread != nil else { return nil }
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
        var idle = 0
        for addresses in raw.stacks {
            let stack = addresses.map(name)
            if stack.contains(where: { $0.name == "mach_msg2_trap" || $0.name == "mach_msg_overwrite" || $0.name == "__CFRunLoopServiceMachPort" }) {
                idle += 1
                continue
            }
            // Under the handler and the trampoline: the first frame that is neither.
            let held = stack.drop { $0.name.contains("ChatFrameSampler.startIfRequested") || $0.name == "_sigtramp" || $0.name == "?" }
            let leaf = held.first { !$0.own }.map { short($0.name) } ?? "-"
            let own = held.filter { $0.own && $0.name != "main" }.prefix(5).map { short($0.name) }
            let system = held.filter { !$0.own }.dropFirst().prefix(own.isEmpty ? 6 : 0).map { short($0.name) }
            chains[([leaf] + own + system).joined(separator: " < "), default: 0] += 1
        }
        let ranked = chains.sorted { $0.value > $1.value }.prefix(top).map { "\($0.value) \($0.key)" }
        return ["samples": raw.stacks.count, "idle": idle, "top": ranked]
    }

    /// A window's samples added up for the open bench. Idle samples are left out of all of it.
    /// - `by`: each sample under the innermost of the app's functions on its stack (what the app
    ///   was doing, the system's work below it included); the samples with none are under
    ///   "(no app frame)" and the system landmark nearest the leaf. These add up to `busy`.
    /// - `own`: the samples with each of the app's functions anywhere on the stack (inclusive).
    /// - `system`: the same for the system's functions (a hosting view's layout, a commit).
    /// - `self`: the samples by the library the thread was in.
    @MainActor
    static func inclusive(_ raw: Raw, top: Int = 40) -> [String: Any] {
        // The frames every sample has (the run loop, the app's start) say nothing.
        let noise = ["CFRunLoop", "UIApplicationMain", "GSEventRun", "start_sim", "App.main", "runApp", "KitRendererCommon", "dyld"]
        var own: [String: Int] = [:], system: [String: Int] = [:], leaves: [String: Int] = [:], by: [String: Int] = [:]
        var idle = 0, busy = 0
        for addresses in raw.stacks {
            let stack = addresses.map(named)
            if stack.contains(where: { $0.full == "mach_msg2_trap" || $0.full == "mach_msg_overwrite" || $0.full == "__CFRunLoopServiceMachPort" }) {
                idle += 1
                continue
            }
            busy += 1
            // Under the handler and the trampoline.
            let held = stack.drop { $0.full.contains("ChatFrameSampler") || $0.full == "_sigtramp" || $0.full == "?" }
            if let leaf = held.first { leaves[leaf.own ? "app" : leaf.image, default: 0] += 1 }
            let real = held.filter { frame in frame.full != "main" && frame.full != "start" && !noise.contains { frame.full.contains($0) } }
            if let inner = real.first(where: { $0.own && !$0.runtime }) {
                by[inner.label, default: 0] += 1
            } else {
                let mark = real.first { frame in Self.landmarks.contains { frame.full.contains($0) } }
                by["(no app frame) " + (mark?.label ?? real.last?.label ?? "-"), default: 0] += 1
            }
            var seen: Set<String> = []
            for frame in real where seen.insert(frame.label).inserted {
                if frame.own { own[frame.label, default: 0] += 1 } else { system[frame.label, default: 0] += 1 }
            }
        }
        func ranked(_ counts: [String: Int], _ limit: Int) -> [String] {
            counts.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.prefix(limit).map { "\($0.value) \($0.key)" }
        }
        return ["samples": raw.stacks.count, "idle": idle, "busy": busy, "by": ranked(by, top), "own": ranked(own, top),
                "system": ranked(system, top), "self": ranked(leaves, 14)]
    }

    /// The samples with a function whose name has `marker` on the stack, added up by what ran
    /// inside it (inclusive, the app's functions and the system's alike): what one step is made of.
    @MainActor
    static func under(_ raw: Raw, _ marker: String, top: Int = 36) -> [String: Any] {
        var inner: [String: Int] = [:]
        var hits = 0
        for addresses in raw.stacks {
            let stack = addresses.map(named)
            guard let at = stack.firstIndex(where: { $0.full.contains(marker) }) else { continue }
            hits += 1
            var seen: Set<String> = []
            for frame in stack[..<at] where !frame.full.contains("ChatFrameSampler") && frame.full != "_sigtramp" && frame.full != "?" && seen.insert(frame.label).inserted {
                inner[frame.label, default: 0] += 1
            }
        }
        let ranked = inner.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.prefix(top).map { "\($0.value) \($0.key)" }
        return ["samples": hits, "inner": ranked]
    }

    @MainActor
    private static func named(_ address: UnsafeMutableRawPointer) -> Named {
        if let known = images[address] { return known }
        var info = Dl_info()
        var made = Named(full: "?", label: "?", own: false, image: "?")
        if dladdr(address, &info) != 0 {
            let path = info.dli_fname.map { String(cString: $0) } ?? "?"
            let image = (path as NSString).lastPathComponent
            let symbol = info.dli_sname.map { demangle(String(cString: $0)) } ?? image
            made = Named(full: symbol, label: label(symbol), own: path.contains("/\(Bundle.main.bundleURL.lastPathComponent)/"), image: image)
        }
        images[address] = made
        return made
    }

    private struct Named {
        var full: String
        var label: String
        var own: Bool
        var image: String
        /// The compiler's own helpers in the app's image (a type's metadata made on first use).
        var runtime: Bool { full.hasPrefix("__swift_") || full.hasPrefix("lazy protocol witness") || full.hasPrefix("type metadata") }
    }

    /// What names a sample that has none of the app's functions on its stack, nearest the leaf first.
    private static let landmarks = [
        "UICollectionView", "UITextView", "NSTextStorage", "UIKeyboard", "UIInputWindowController", "UINavigationController", "UINavigationBar",
        "_UIHostingView", "UIHostingController", "CA11Transaction6commit", "CA5Layer", "UIView(CALayerDelegate)", "UIGestureEnvironment",
        "ViewGraph", "GraphHost", "NSRunLoop.flushObservers",
    ]

    /// A symbol short enough to read: each closure with the function it is in, no result types.
    private static func label(_ symbol: String) -> String {
        var text = symbol
        for lead in ["function signature specialization <", "generic specialization <", "merged ", "partial apply forwarder for ", "specialized "] where text.hasPrefix(lead) {
            if lead.hasSuffix("<"), let end = text.range(of: "> of ") { text = String(text[end.upperBound...]) } else { text = String(text.dropFirst(lead.count)) }
        }
        text = text.components(separatedBy: " in ").map { piece in
            piece.range(of: " -> ").map { String(piece[..<$0.lowerBound]) } ?? piece
        }.joined(separator: " in ")
        for module in ["CmuxMobileAgentChat.", "Swift."] { text = text.replacingOccurrences(of: module, with: "") }
        return text.count > 150 ? String(text.prefix(147)) + "..." : text
    }

    @MainActor private static var images: [UnsafeMutableRawPointer: Named] = [:]

    /// A stretch's samples by the app's own functions: `count` samples (about a millisecond each)
    /// with the function anywhere on the stack, each function once a sample, the most first.
    /// `busy` is the samples the thread was not asleep in; `self` the app function innermost.
    @MainActor
    /// (The stream bench's; the open bench's `inclusive` splits the same samples another way.)
    static func inclusiveByApp(_ raw: Raw, top: Int = 28) -> [String: Any] {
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
        var under: [String: Int] = [:]
        var innermost: [String: Int] = [:]
        var leaves: [String: Int] = [:]
        var idle = 0
        for addresses in raw.stacks {
            let stack = addresses.map(name)
            if stack.contains(where: { $0.name == "mach_msg2_trap" || $0.name == "mach_msg_overwrite" || $0.name == "__CFRunLoopServiceMachPort" }) {
                idle += 1
                continue
            }
            let held = stack.drop { $0.name.contains("ChatFrameSampler.startIfRequested") || $0.name == "_sigtramp" || $0.name == "?" }
            var seen = Set<String>()
            var first = true
            for frame in held where frame.own && frame.name != "main" {
                let short = short(frame.name)
                if first { innermost[short, default: 0] += 1; first = false }
                if seen.insert(short).inserted { under[short, default: 0] += 1 }
            }
            if first { leaves[held.prefix(4).map { short($0.name) }.joined(separator: " < "), default: 0] += 1 }
        }
        func ranked(_ counts: [String: Int], _ top: Int) -> [String] {
            counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(top).map { "\($0.value) \($0.key)" }
        }
        return ["samples": raw.stacks.count, "idle": idle, "busy": raw.stacks.count - idle, "under": ranked(under, top),
                "self": ranked(innermost, 12), "system": ranked(leaves, 10)]
    }

    @MainActor private static var names: [UnsafeMutableRawPointer: (name: String, own: Bool)] = [:]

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
