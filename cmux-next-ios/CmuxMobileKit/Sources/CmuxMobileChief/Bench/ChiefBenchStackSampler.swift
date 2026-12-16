#if os(iOS) && DEBUG
import Darwin
import Foundation
import MachO

/// Samples the main thread's call stack while a bench phase records, so a phase can say where
/// its main-thread time went beyond the sections the conversation times itself
/// (`ConversationBenchSections`): a layout pass, a Core Animation commit, a SwiftUI update.
///
/// A helper thread stops the main thread every two milliseconds, reads its program counter and
/// walks its frame records (each holds the caller's frame record and return address), and lets
/// it run again; the walk stays inside the main thread's own stack, and nothing is allocated
/// or locked while the main thread is stopped. Names are looked up when the phase ends.
///
/// The result is folded stacks, one per line, outermost first: `a;b;c 42` (42 samples ended in
/// `c` called from `b` called from `a`). Samples of a main thread waiting for work are left
/// out. `chief-bench.py --stacks` sums them by function.
///
/// It also says how much of the main thread's time was the UI test harness's own
/// (`takeFrame()`): a UI test drives the app through a library loaded into it
/// (XCTAutomationSupport), which reads the screen before each touch and follows every animation
/// to its end on the main thread. A finger does neither. In the bench's flings that library was
/// on the stack in 35 to 48% of the busy samples, and it was most of the one late frame at the
/// end of the keyboard's dismissal (2026-12-10).
///
/// A UI test also turns accessibility on in the app, as an assistive technology does: every
/// change to the transcript is then broadcast to the test runner (UIAccessibility's
/// notification broadcast, which also writes to the log stream the runner follows). With no
/// assistive technology and no test attached nothing is broadcast. That framework on the
/// stack is the harness's time too, only while the harness's library is loaded: 2 to 12% of
/// the busy samples of the phases that land messages or pages (38 of 518 ms while following
/// under pressure, 2026-12-10). The app's own calls that set a label pass through the same
/// framework and count with it (about 50 ms in 14.7 s of busy samples). A VoiceOver user
/// pays for the broadcast; the bench does not measure that.
///
/// arm64 only (every simulator host and phone the bench runs on); elsewhere it records nothing.
public final class ChiefBenchStackSampler: @unchecked Sendable {
    /// Frames kept per sample, from the innermost out.
    static let depth = 96
    /// Time between samples.
    static let intervalMicroseconds: UInt32 = 2000
    /// Samples kept per phase (a minute and a half at the interval above).
    static let capacity = 45_000
    /// Stacks written per phase, the most sampled first.
    public static let stacksWritten = 600

    private let target: thread_t
    private let stackLow: UInt
    private let stackHigh: UInt
    private let lock = NSLock()
    private var isRunning = false
    private var done: DispatchSemaphore?
    /// Samples end to end: a count, then that many addresses, innermost first.
    private var samples: [UInt] = []
    /// The UI test harness's code in this process, as address ranges: its library, and the
    /// accessibility framework that broadcasts to it. Empty when no UI test drives the app.
    private let harness: [Range<UInt>]
    /// Samples since `takeFrame()` was last asked, and those with the harness on the stack.
    private var samplesSinceAsked = 0
    private var harnessSamplesSinceAsked = 0
    /// Those samples themselves (as `samples`), at most `frameSamplesKept` of them: a frame that
    /// ran late says where it was (`ChiefBenchPhase.LateFrame.stacks`).
    private var frameSamples: [UInt] = []
    private var frameSamplesHeld = 0
    static let frameSamplesKept = 150

    /// Call on the main thread: it is the thread sampled.
    @MainActor
    public init() {
        target = mach_thread_self()
        let me = pthread_self()
        let top = UInt(bitPattern: pthread_get_stackaddr_np(me))
        stackHigh = top
        stackLow = top - UInt(pthread_get_stacksize_np(me))
        harness = Self.harnessRanges(codeRange: Self.codeRange(ofImageNamed:))
    }

    /// The harness's library, and what it switches on in the app.
    static let harnessLibrary = "XCTAutomationSupport"
    static let harnessDriven = ["UIAccessibility"]

    /// The address ranges that are the harness's time, given each loaded image's code range:
    /// none unless the harness's library is loaded (without a UI test, accessibility on is an
    /// assistive technology, and its time is the app's).
    static func harnessRanges(codeRange: (String) -> Range<UInt>?) -> [Range<UInt>] {
        guard let library = codeRange(harnessLibrary) else { return [] }
        return [library] + harnessDriven.compactMap(codeRange)
    }

    /// Whether a sampled stack (return addresses) has the harness on it.
    static func isHarness(_ frames: UnsafeBufferPointer<UInt>, in ranges: [Range<UInt>]) -> Bool {
        for range in ranges {
            for frame in frames where range.contains(frame) { return true }
        }
        return false
    }

    /// The address range of a loaded image's code (its `__TEXT` segment), by the image's file name.
    static func codeRange(ofImageNamed name: String) -> Range<UInt>? {
        for index in 0..<_dyld_image_count() {
            guard let path = _dyld_get_image_name(index), let header = _dyld_get_image_header(index),
                  (String(cString: path) as NSString).lastPathComponent == name else { continue }
            var size: UInt = 0
            let image = UnsafeRawPointer(header).assumingMemoryBound(to: mach_header_64.self)
            guard let text = getsegmentdata(image, "__TEXT", &size), size > 0 else { continue }
            let low = UInt(bitPattern: text)
            return low..<(low + size)
        }
        return nil
    }

    /// Since this was last asked (a display frame ago): the share of the samples that had the UI
    /// test harness on the main thread's stack (0 when no UI test drives the app, or nothing was
    /// sampled), and the samples themselves, for `folded(_:innermost:top:)`.
    public func takeFrame() -> (harnessShare: Double, samples: [UInt]) {
        lock.lock()
        defer { lock.unlock() }
        let share = samplesSinceAsked > 0 ? Double(harnessSamplesSinceAsked) / Double(samplesSinceAsked) : 0
        samplesSinceAsked = 0
        harnessSamplesSinceAsked = 0
        let taken = frameSamples
        frameSamples = []
        frameSamplesHeld = 0
        return (share, taken)
    }

    /// Starts sampling (a second start while one runs does nothing).
    public func start() {
        lock.lock()
        defer { lock.unlock() }
        guard !isRunning else { return }
        isRunning = true
        samples = []
        samplesSinceAsked = 0
        harnessSamplesSinceAsked = 0
        frameSamples = []
        frameSamplesHeld = 0
        let done = DispatchSemaphore(value: 0)
        self.done = done
        let thread = Thread { [self] in
            run()
            done.signal()
        }
        thread.name = "chief-bench-stacks"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// Stops sampling and returns the folded stacks, one per line; empty when nothing ran.
    public func stop() -> String {
        lock.lock()
        let wasRunning = isRunning
        isRunning = false
        let done = done
        self.done = nil
        lock.unlock()
        guard wasRunning else { return "" }
        done?.wait()
        lock.lock()
        let taken = samples
        samples = []
        lock.unlock()
        return Self.folded(taken)
    }

    private func run() {
        var frames = [UInt](repeating: 0, count: Self.depth)
        var local: [UInt] = []
        local.reserveCapacity(Self.capacity * 24)
        var taken = 0
        while taken < Self.capacity {
            let count = frames.withUnsafeMutableBufferPointer { capture(into: $0) }
            let inHarness = !harness.isEmpty && frames.withUnsafeBufferPointer {
                Self.isHarness(UnsafeBufferPointer(rebasing: $0[..<count]), in: harness)
            }
            lock.lock()
            let go = isRunning
            samplesSinceAsked += 1
            if inHarness { harnessSamplesSinceAsked += 1 }
            if go, count > 0, frameSamplesHeld < Self.frameSamplesKept {
                frameSamples.append(UInt(count))
                frameSamples.append(contentsOf: frames[0..<count])
                frameSamplesHeld += 1
            }
            lock.unlock()
            if !go { break }
            if count > 0 {
                local.append(UInt(count))
                local.append(contentsOf: frames[0..<count])
                taken += 1
            }
            usleep(Self.intervalMicroseconds)
        }
        lock.lock()
        samples = local
        lock.unlock()
    }

    /// One sample: the main thread's stack, innermost first. Returns how many frames it wrote.
    private func capture(into frames: UnsafeMutableBufferPointer<UInt>) -> Int {
        #if arch(arm64)
        guard thread_suspend(target) == KERN_SUCCESS else { return 0 }
        defer { thread_resume(target) }
        var state = arm_thread_state64_t()
        var count = mach_msg_type_number_t(MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &state) { pointer in
            pointer.withMemoryRebound(to: natural_t.self, capacity: Int(count)) { thread_get_state(target, ARM_THREAD_STATE64, $0, &count) }
        }
        guard result == KERN_SUCCESS else { return 0 }
        var written = 0
        frames[written] = UInt(state.__pc) & Self.addressMask
        written += 1
        // A frame record is two words on the stack: the caller's frame record, then the return
        // address. Only records inside the main thread's stack, each above the last, are read.
        var record = UInt(state.__fp)
        while written < frames.count, record >= stackLow, record &+ 16 <= stackHigh, record & 0x7 == 0 {
            guard let words = UnsafePointer<UInt>(bitPattern: record) else { break }
            let caller = words[0]
            let returnAddress = words[1] & Self.addressMask
            if returnAddress == 0 { break }
            frames[written] = returnAddress
            written += 1
            guard caller > record else { break }
            record = caller
        }
        return written
        #else
        return 0
        #endif
    }

    /// Keeps an address's 47 low bits (a pointer's signature, where there is one, is above them).
    private static let addressMask: UInt = 0x0000_7FFF_FFFF_FFFF

    // MARK: Names

    /// Folds samples into `outer;...;inner count` lines, the most sampled first, leaving out
    /// the samples of a main thread waiting for work. `innermost`: only that many frames of
    /// each stack, from the innermost out (a late frame's stacks, short enough for a result).
    public static func folded(_ samples: [UInt], innermost: Int? = nil, top: Int = stacksWritten) -> String {
        var names: [UInt: String] = [:]
        func name(_ address: UInt, isReturnAddress: Bool) -> String {
            // A return address is the instruction after the call: the call itself is one before.
            let lookup = isReturnAddress ? address &- 1 : address
            if let known = names[lookup] { return known }
            let found = symbol(lookup)
            names[lookup] = found
            return found
        }
        var counts: [String: Int] = [:]
        var index = 0
        while index < samples.count {
            let count = Int(samples[index])
            let start = index + 1
            index = start + count
            guard count > 0, index <= samples.count else { break }
            let leaf = name(samples[start], isReturnAddress: false)
            if isWaiting(leaf) { continue }
            var parts: [String] = []
            parts.reserveCapacity(count)
            for offset in stride(from: min(count, innermost ?? count) - 1, through: 1, by: -1) {
                parts.append(name(samples[start + offset], isReturnAddress: true))
            }
            parts.append(leaf)
            counts[parts.joined(separator: ";"), default: 0] += 1
        }
        return counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .prefix(top)
            .map { "\($0.key) \($0.value)" }
            .joined(separator: "\n")
    }

    /// The functions most often on the stack in `samples`, as `(name, samples)`, most first:
    /// where a frame's time went when no two of its samples share a whole stack (a frame that
    /// builds a screenful of cells is in a different leaf every 2 ms). The frames every sample
    /// of a main thread passes through (the run loop, the display's update cycle) are left out.
    public static func inclusive(_ samples: [UInt], top: Int) -> [(name: String, samples: Int)] {
        var names: [UInt: String] = [:]
        var counts: [String: Int] = [:]
        var index = 0
        while index < samples.count {
            let count = Int(samples[index])
            let start = index + 1
            index = start + count
            guard count > 0, index <= samples.count else { break }
            var seen = Set<String>()
            for offset in 0 ..< count {
                let lookup = offset == 0 ? samples[start] : samples[start + offset] &- 1
                let found = names[lookup] ?? symbol(lookup)
                names[lookup] = found
                if offset == 0, isWaiting(found) { seen.removeAll(); break }
                seen.insert(found)
            }
            for name in seen where !isPlumbing(name) { counts[name, default: 0] += 1 }
        }
        return counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .prefix(top).map { (name: $0.key, samples: $0.value) }
    }

    /// A frame under every piece of main-thread work: it says nothing about which work.
    static func isPlumbing(_ name: String) -> Bool {
        plumbing.contains { name.contains($0) }
    }

    private static let plumbing = [
        "CFRunLoop", "__CFRUNLOOP_IS_", "__CFMachPortPerform", "UIApplicationMain", "GSEventRun", "(dyld)", "main (",
        "UpdateCycle", "schedulerStep", "_UIUpdateSequence", "__setupUpdateSequence", "runUIKitApp", "static CmuxMobileApp",
        "static (extension in SwiftUI):SwiftUI.App.main", "SwiftUI.runApp", "KitRendererCommon", "block_destroy_helper",
        "__swift_closure_destructor", "CA11Transaction", "CA7Context18commit_transaction", "_UIApplicationFlushCATransaction",
        "? (", "partial apply", "reabstraction thunk",
    ]

    /// The time (ms) of the folded stacks that pass through a function whose name contains
    /// `name`: their samples, each one sampling interval long.
    static func milliseconds(in folded: String, under name: String) -> Double {
        var samples = 0
        for line in folded.split(separator: "\n") where line.contains(name) {
            guard let space = line.lastIndex(of: " "), let count = Int(line[line.index(after: space)...]) else { continue }
            samples += count
        }
        return Double(samples) * Double(intervalMicroseconds) / 1000
    }

    /// Whether a sample's innermost function is the main thread waiting for its next event.
    static func isWaiting(_ leaf: String) -> Bool {
        leaf.hasPrefix("mach_msg") || leaf.hasPrefix("__psynch_cvwait") || leaf.hasPrefix("__semwait_signal")
    }

    /// The function at `address`, as `name (image)`; `? (image)` or `?` when it has no name.
    static func symbol(_ address: UInt) -> String {
        var info = Dl_info()
        guard dladdr(UnsafeRawPointer(bitPattern: address), &info) != 0 else { return "?" }
        let image = info.dli_fname.map { (String(cString: $0) as NSString).lastPathComponent } ?? "?"
        guard let raw = info.dli_sname else { return "? (\(image))" }
        return "\(clean(demangled(String(cString: raw)))) (\(image))"
    }

    /// A Swift symbol in source form; any other name as it is.
    static func demangled(_ name: String) -> String {
        guard name.hasPrefix("$s") || name.hasPrefix("_$s") || name.hasPrefix("$S") else { return name }
        return name.withCString { mangled in
            guard let buffer = chiefBenchSwiftDemangle(mangled, UInt(strlen(mangled)), nil, nil, 0) else { return name }
            defer { free(buffer) }
            return String(cString: buffer)
        }
    }

    /// One line, no separator characters, at most 180 characters (generic SwiftUI names run to
    /// thousands).
    static func clean(_ name: String) -> String {
        var cleaned = ""
        cleaned.reserveCapacity(min(name.count, 180))
        var length = 0
        for character in name {
            if length == 180 {
                cleaned.append("…")
                break
            }
            cleaned.append(character == ";" || character.isNewline ? ":" : character)
            length += 1
        }
        return cleaned
    }
}

/// The Swift runtime's demangler: returns a `malloc`ed string for the caller to free, or nil.
@_silgen_name("swift_demangle")
private func chiefBenchSwiftDemangle(
    _ mangledName: UnsafePointer<CChar>?,
    _ mangledNameLength: UInt,
    _ outputBuffer: UnsafeMutablePointer<CChar>?,
    _ outputBufferSize: UnsafeMutablePointer<UInt>?,
    _ flags: UInt32
) -> UnsafeMutablePointer<CChar>?
#endif
