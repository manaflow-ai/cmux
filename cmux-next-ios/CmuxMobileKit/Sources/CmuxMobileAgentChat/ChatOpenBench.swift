// DEBUG and Demo builds only (compiled out of Release): what the main thread does while a chat opens.
#if DEBUG && os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import Darwin
import Foundation
import QuartzCore
import UIKit

/// `CMUX_MOBILE_CHAT_OPEN_BENCH=N` (with `CMUX_MOBILE_STRESS_MOCK=M`): opens the stress chats one
/// after another, N times in all, and says what the main thread spent on each open, on each
/// composer change in the open chat (focus, the slash list, clearing, blur) and on leaving it.
/// The first open of a chat is cold (its store is made and its history arrives); with N over M
/// the later ones are reopens of a chat whose store is kept.
///
/// The numbers are the main thread's own CPU time between two display-link ticks
/// (`ChatOpenTrace.threadCPU`): a frame that used 120 ms of it was on screen for at least 120 ms,
/// whatever else the host ran. Wall-clock frame times are reported beside it and are only as good
/// as the host was quiet (`load`). With `CMUX_MOBILE_CHAT_BENCH_SAMPLE=1` each window also names
/// its functions from the main thread's sampled stacks (`ChatFrameSampler`); that run's CPU
/// numbers carry the sampler's cost and are not evidence.
///
/// One `CHATOPEN {json}` line per window, then `CHATOPEN done`, in `Documents/chat-open-bench.log`.
@MainActor
public final class ChatOpenBench: NSObject {
    public static let cycles = Int(ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_OPEN_BENCH"] ?? "") ?? 0
    public static var isRequested: Bool { cycles > 0 }
    private static var running: ChatOpenBench?

    /// `open(cycle)` opens that cycle's chat as a tap on its row does and returns its name (nil:
    /// there is none); `close()` leaves it as Back does.
    public static func run(open: @escaping @MainActor (Int) -> String?, close: @escaping @MainActor () -> Void) {
        guard isRequested, running == nil else { return }
        let bench = ChatOpenBench(open: open, close: close)
        running = bench
        Task { @MainActor in await bench.run() }
    }

    private struct Frame {
        var at: Double
        var wall: Double
        var cpu: Double
        var named: Double
        var spans: [String: Double]
        var counts: [String: Double]
    }

    private let open: @MainActor (Int) -> String?
    private let close: @MainActor () -> Void
    private let logPaths: [String]
    private let openSeconds: Double
    private let composer: Bool
    /// `CMUX_MOBILE_CHAT_OPEN_BENCH_UNDER=NAME;NAME`: with the sampler on, what ran inside each function named.
    private let under: [String]
    /// `CMUX_MOBILE_CHAT_OPEN_BENCH_PUSH=1`: where the pushed screen is drawn in each of a window's first frames.
    private let probesPush: Bool
    /// `CMUX_MOBILE_CHAT_OPEN_BENCH_STRAIGHT=1`: the first open starts at once, as a launch that
    /// restores into a chat does: no wait for the launch or the warm-up, whose line comes last.
    private let straight: Bool
    /// `CMUX_MOBILE_CHAT_OPEN_BENCH_MEM=S`: after each chat is left, once the main thread is quiet
    /// and S seconds later (the same wait every time), one `CHATOPEN mem {json}` line: the app's
    /// footprint, its malloc heap, and how many of the chat's own objects are alive (`LiveCount`).
    private let memSeconds: Double
    /// `CMUX_MOBILE_CHAT_OPEN_BENCH_ONE=1`: every cycle opens the first chat (the `other` step, the second).
    private let one: Bool
    /// `CMUX_MOBILE_CHAT_OPEN_BENCH_AFTER=step;step`: after the last cycle, each with its own `mem`
    /// line: `warning` (a memory warning; the bench waits for one from outside, `CHATOPEN await
    /// warning`, and posts its own if none comes), `restN` (N seconds on the Workspaces list),
    /// `other` (the second chat opened and left), `reopen` (the first again), `background` (waits
    /// for the app to be sent to the background and brought back, `CHATOPEN await background`).
    private let after: [String]
    private var warned = false
    private weak var navigation: UINavigationController?
    private weak var pushed: UIView?
    private var push: [[Double]] = []
    private var link: CADisplayLink?
    private var frames: [Frame] = []
    private var measuring = false
    private var windowStart: CFTimeInterval = 0
    private var lastTick: CFTimeInterval = 0
    private var lastCPU = 0.0
    private var quietRun = 0
    private var perf: [String: Double] = [:]
    private var events: [String] = []
    private var seen: Set<String> = []

    private init(open: @escaping @MainActor (Int) -> String?, close: @escaping @MainActor () -> Void) {
        self.open = open
        self.close = close
        let environment = ProcessInfo.processInfo.environment
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        logPaths = [documents?.appending(path: "chat-open-bench.log").path(percentEncoded: false),
                    environment["CMUX_LIVE_CODE_DIR"].map { $0 + "/live-code.log" }].compactMap { $0 }
        openSeconds = Double(environment["CMUX_MOBILE_CHAT_OPEN_BENCH_WINDOW"] ?? "") ?? 2.5
        composer = environment["CMUX_MOBILE_CHAT_OPEN_BENCH_COMPOSER"] != "0"
        under = (environment["CMUX_MOBILE_CHAT_OPEN_BENCH_UNDER"] ?? "").split(separator: ";").map(String.init)
        probesPush = environment["CMUX_MOBILE_CHAT_OPEN_BENCH_PUSH"] == "1"
        straight = environment["CMUX_MOBILE_CHAT_OPEN_BENCH_STRAIGHT"] == "1"
        memSeconds = Double(environment["CMUX_MOBILE_CHAT_OPEN_BENCH_MEM"] ?? "") ?? 0
        one = environment["CMUX_MOBILE_CHAT_OPEN_BENCH_ONE"] == "1"
        after = (environment["CMUX_MOBILE_CHAT_OPEN_BENCH_AFTER"] ?? "").split(separator: ";").map(String.init)
        super.init()
        if let first = logPaths.first { FileManager.default.createFile(atPath: first, contents: Data()) }
    }

    private func run() async {
        ChatFrameSampler.startIfRequested()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(perfCount(_:)), name: ChatPerfSignal.countName, object: nil)
        center.addObserver(self, selector: #selector(perfEvent(_:)), name: ChatPerfSignal.eventName, object: nil)
        center.addObserver(self, selector: #selector(keyboard(_:)), name: UIResponder.keyboardWillShowNotification, object: nil)
        center.addObserver(self, selector: #selector(keyboard(_:)), name: UIResponder.keyboardWillHideNotification, object: nil)
        center.addObserver(self, selector: #selector(memoryWarning(_:)), name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
        emit("waiting")
        // The launch's own work is not an open's.
        if !straight { try? await Task.sleep(for: .seconds(3)) }
        // The warm-up first (`ChatOpenWarmUp`): a first open is measured after it, never during it.
        let waitStart = CACurrentMediaTime()
        while !straight, !ChatOpenWarmUp.isDone, CACurrentMediaTime() - waitStart < 60 {
            try? await Task.sleep(for: .milliseconds(50))
        }
        if !straight { emitWarm(waitStart) }
        for cycle in 0..<Self.cycles {
            var before = await quiet()
            var name: String?
            await measure(seconds: openSeconds) { name = self.open(self.one ? 0 : cycle) }
            guard let name else {
                emit("error no chat to open (CMUX_MOBILE_STRESS_MOCK unset?)")
                break
            }
            let cold = seen.insert(name).inserted
            var base: [String: Any] = ["cycle": cycle, "chat": name, "cold": cold]
            report("open", base, before)
            if composer, let surface = ChatOpenTrace.surface {
                let steps: [(String, @MainActor () -> Void)] = [
                    ("focus", { surface.composerFocused = true }),
                    ("slash", { surface.text = "/" }),
                    ("clear", { surface.text = "" }),
                    ("blur", { surface.composerFocused = false }),
                ]
                for (step, action) in steps {
                    before = await quiet()
                    await measure(seconds: 1.2, action)
                    report(step, base, before)
                }
            } else if composer {
                base["noSurface"] = true
            }
            before = await quiet()
            await measure(seconds: 1.2) { self.close() }
            report("close", base, before)
            if memSeconds > 0 { await mem("pop", cycle) }
        }
        for step in after { await runAfter(step) }
        if ChatReopenKeep.isOn {
            // What the kept page holds: the app's footprint before and after it is let go.
            _ = await quiet()
            let before = ChatOpenWarmUp.footprintMB
            let had = ChatReopenKeep.shared.release()
            try? await Task.sleep(for: .seconds(2))
            let after = ChatOpenWarmUp.footprintMB
            let held: [String: Any] = ["had": had, "beforeMB": Self.round(before), "afterMB": Self.round(after),
                                       "heldMB": Self.round(before - after), "counts": ChatReopenKeep.shared.counts]
            emit("keep " + Self.line(held))
        }
        if straight {
            // What the warm-up did after a launch that went straight into a chat.
            let waitStart = CACurrentMediaTime()
            while !ChatOpenWarmUp.isDone, CACurrentMediaTime() - waitStart < 30 {
                try? await Task.sleep(for: .milliseconds(50))
            }
            emitWarm(waitStart)
        }
        link.invalidate()
        emit("done")
    }

    /// The app's memory once a chat was left: after the main thread went quiet and `memSeconds`
    /// more (the same wait every time). The footprint, the malloc heap (a footprint that grows
    /// while the heap in use stays is not the heap's objects), the instances alive and ever made
    /// of the chat's own classes, and the turns each store alive holds.
    private func mem(_ step: String, _ cycle: Int) async {
        let before = await quiet()
        try? await Task.sleep(for: .seconds(memSeconds > 0 ? memSeconds : 2))
        let heap = LiveCount.heap
        var out: [String: Any] = ["step": step, "cycle": cycle, "quiet": before, "footMB": Self.round(ChatOpenWarmUp.footprintMB),
                                  "heapMB": Self.round(heap.inUseMB), "heapHeldMB": Self.round(heap.heldMB), "blocks": heap.blocks,
                                  "live": LiveCount.counts, "made": LiveCount.totals, "planted": LiveCount.plantedCount]
        out["stores"] = AgentChatStore.debugLive.allObjects.map { $0.turns.count }.sorted()
        if ChatReopenKeep.isOn { out["keep"] = ChatReopenKeep.shared.counts }
        emit("mem " + Self.line(out))
    }

    @objc private func memoryWarning(_ note: Notification) { warned = true }

    /// One step after the last cycle and its `mem` line: what frees what the reopens left.
    private func runAfter(_ step: String) async {
        let app = UIApplication.shared
        func wait(_ seconds: Double, until done: () -> Bool) async {
            let start = CACurrentMediaTime()
            while !done(), CACurrentMediaTime() - start < seconds { try? await Task.sleep(for: .milliseconds(100)) }
        }
        switch step {
        case "warning":
            warned = false
            emit("await warning")
            await wait(90) { warned }
            let how = warned ? "system" : "posted"
            if !warned { NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: app) }
            await mem("warning-" + how, Self.cycles)
        case "background":
            emit("await background")
            await wait(180) { app.applicationState == .background }
            let left = app.applicationState == .background
            if left { await wait(600) { app.applicationState == .active } }
            await mem(left ? "background" : "background-missed", Self.cycles)
        case "other", "reopen":
            var name: String?
            var before = await quiet()
            await measure(seconds: openSeconds) { name = self.open(step == "other" ? 1 : 0) }
            let base: [String: Any] = ["cycle": Self.cycles, "chat": name ?? "-", "cold": name.map { seen.insert($0).inserted } ?? false, "step": step]
            report("open", base, before)
            before = await quiet()
            await measure(seconds: 1.2) { self.close() }
            report("close", base, before)
            await mem(step, Self.cycles)
        default:
            guard step.hasPrefix("rest"), let seconds = Double(step.dropFirst(4)) else {
                emit("error unknown step \(step)")
                return
            }
            try? await Task.sleep(for: .seconds(seconds))
            await mem(step, Self.cycles)
        }
    }

    /// What the launch made ready for the first open, and what that cost.
    private func emitWarm(_ waitStart: CFTimeInterval) {
        var warm: [String: Any] = ChatOpenWarmUp.report.mapValues(Self.round)
        // The switches this launch runs with, as the app reads them (the arm, read back), and the trial's gauge.
        warm["switches"] = UserDefaults.standard.dictionaryRepresentation()
            .filter { $0.key.hasPrefix("devswitch.") || $0.key == "cmuxMobile.zeroTrial.applied" }.mapValues { "\($0)" }
        warm["zeroFixes"] = ZeroTrial.fixesOn()
        warm["mode"] = ChatOpenWarmUp.mode.rawValue
        warm["done"] = ChatOpenWarmUp.isDone
        warm["waitedMs"] = Self.round((CACurrentMediaTime() - waitStart) * 1000)
        warm["composerOnce"] = ComposerSuggestionsLayout.measuresOnce
        warm["reduceMotion"] = UIAccessibility.isReduceMotionEnabled
        warm["footMB"] = Self.round(ChatOpenWarmUp.footprintMB)
        warm["straight"] = straight
        // The launch, for a warm-up that must not slow it: each mark's wall ms since the process
        // started and the main thread's CPU ms by then.
        warm["launch"] = Dictionary(LaunchMarks.shared.marks.map { ($0.name, Self.round($0.ms)) }, uniquingKeysWith: { first, _ in first })
        warm["launchCpu"] = LaunchMarks.shared.mainCPU.mapValues(Self.round)
        emit("warm " + Self.line(warm))
    }

    // MARK: The pushed screen's place

    /// The navigation controller with a screen pushed on it, under the window's root (a tab bar
    /// controller's selected tab only).
    private func findNavigation() -> UINavigationController? {
        if let navigation, navigation.view.window != nil, navigation.viewControllers.count > 1 { return navigation }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let root = scenes.flatMap(\.windows).first(where: \.isKeyWindow)?.rootViewController else { return nil }
        var queue = [root]
        var visited = 0
        while !queue.isEmpty, visited < 400 {
            let next = queue.removeFirst()
            visited += 1
            if let found = next as? UINavigationController, found.isViewLoaded, found.view.window != nil, found.viewControllers.count > 1 {
                navigation = found
                return found
            }
            if let tabs = next as? UITabBarController, let selected = tabs.selectedViewController {
                queue.append(selected)
            } else {
                queue.append(contentsOf: next.children)
            }
        }
        return nil
    }

    /// Where the render server draws the pushed screen now: when the frame began, the screen's
    /// left edge in the window and its opacity, from the presentation layers up to the window.
    private func samplePush(at: Double) {
        if pushed == nil, let navigation = findNavigation() { pushed = navigation.topViewController?.viewIfLoaded }
        guard let view = pushed, view.window != nil else {
            push.append([Self.round(at), -1, -1])
            return
        }
        var x = 0.0, alpha = 1.0
        var layer: CALayer? = view.layer
        while let current = layer, !(current.delegate is UIWindow) {
            let shown = current.presentation() ?? current
            x += Double(shown.frame.minX)
            alpha *= Double(shown.opacity)
            if let parent = current.superlayer { x -= Double((parent.presentation() ?? parent).bounds.minX) }
            layer = current.superlayer
        }
        push.append([Self.round(at), Self.round(x), (alpha * 100).rounded() / 100])
    }

    // MARK: Measuring

    @objc private func tick(_ link: CADisplayLink) {
        let now = CACurrentMediaTime(), cpu = ChatOpenTrace.threadCPU
        defer {
            lastTick = now
            lastCPU = cpu
        }
        quietRun = cpu - lastCPU < 2 ? quietRun + 1 : 0
        guard measuring else { return }
        if probesPush, frames.count < 48 { samplePush(at: (lastTick - windowStart) * 1000) }
        let taken = ChatOpenTrace.takeFrame()
        frames.append(Frame(at: (lastTick - windowStart) * 1000, wall: (now - lastTick) * 1000, cpu: cpu - lastCPU, named: taken.named, spans: taken.spans, counts: taken.counts))
    }

    /// Waits until the main thread has been idle for half a second of frames (at most 8 s), so one
    /// window's late work is not the next one's. Returns how long that took and what it cost.
    private func quiet() async -> [String: Any] {
        let start = CACurrentMediaTime(), cpu = ChatOpenTrace.threadCPU
        quietRun = 0
        while quietRun < 30, CACurrentMediaTime() - start < 8 {
            try? await Task.sleep(for: .milliseconds(50))
        }
        return ["ms": Self.round((CACurrentMediaTime() - start) * 1000), "cpuMs": Self.round(ChatOpenTrace.threadCPU - cpu), "reached": quietRun >= 30]
    }

    private var windowEnd: CFTimeInterval = 0
    private var windowTrace: (spans: [String: [Double]], counts: [String: Double]) = ([:], [:])
    private var windowNotes: [String] = []

    private func measure(seconds: Double, _ action: @MainActor () -> Void) async {
        perf = [:]
        events = []
        frames = []
        push = []
        // A window that leaves follows the screen that is on top now; one that opens, the one pushed.
        pushed = nil
        if probesPush, let navigation = findNavigation() { pushed = navigation.topViewController?.viewIfLoaded }
        ChatOpenTrace.begin()
        windowStart = CACurrentMediaTime()
        lastTick = windowStart
        lastCPU = ChatOpenTrace.threadCPU
        measuring = true
        let mark = ChatOpenTrace.mark()
        action()
        ChatOpenTrace.end("bench.action", mark)
        try? await Task.sleep(for: .seconds(seconds))
        measuring = false
        windowEnd = CACurrentMediaTime()
        windowNotes = ChatOpenTrace.notes
        windowTrace = ChatOpenTrace.finish()
    }

    private func report(_ phase: String, _ base: [String: Any], _ before: [String: Any]) {
        var out = base
        out["phase"] = phase
        out["before"] = before
        var load = [Double](repeating: 0, count: 3)
        getloadavg(&load, 3)
        out["load"] = Self.round(load[0])
        out["sampled"] = ChatFrameSampler.isEnabled
        out["reduceMotion"] = UIAccessibility.isReduceMotionEnabled
        out["footMB"] = Self.round(ChatOpenWarmUp.footprintMB)
        // The turns each chat alive holds: an open whose chat holds none measured an empty page,
        // whatever history was asked for (a stress Mac still writing it).
        out["turns"] = AgentChatStore.debugLive.allObjects.map { $0.turns.count }.sorted()
        if ChatReopenKeep.isOn { out["keep"] = ChatReopenKeep.shared.counts }
        if probesPush { out["push"] = push }
        out["frames"] = frames.count
        out["cpuMs"] = Self.round(frames.reduce(0) { $0 + $1.cpu })
        out["namedMs"] = Self.round(frames.reduce(0) { $0 + $1.named })
        out["maxFrameCpu"] = Self.round(frames.map(\.cpu).max() ?? 0)
        out["maxFrameWall"] = Self.round(frames.map(\.wall).max() ?? 0)
        out["cpuOver16"] = frames.count { $0.cpu > 16.7 }
        out["cpuOver33"] = frames.count { $0.cpu > 33.4 }
        out["cpuOver50"] = frames.count { $0.cpu > 50 }
        out["cpuOver100"] = frames.count { $0.cpu > 100 }
        out["wallOver33"] = frames.count { $0.wall > 33.4 }
        out["wallOver50"] = frames.count { $0.wall > 50 }
        out["wallOver100"] = frames.count { $0.wall > 100 }
        // The push's own frames: what the person watches move.
        let early = frames.filter { $0.at < 500 }
        out["early"] = ["cpuMs": Self.round(early.reduce(0) { $0 + $1.cpu }), "maxFrameCpu": Self.round(early.map(\.cpu).max() ?? 0),
                        "over16": early.count { $0.cpu > 16.7 }, "over33": early.count { $0.cpu > 33.4 }, "over50": early.count { $0.cpu > 50 },
                        "lostMs": Self.round(early.reduce(0) { $0 + max(0, $1.cpu - 16.7) })]
        // Settled: the end of the last frame that did real work.
        if let last = frames.lastIndex(where: { $0.cpu > 4 }) {
            out["settleMs"] = Self.round(frames[last].at + frames[last].wall)
            out["settleCpu"] = Self.round(frames[...last].reduce(0) { $0 + $1.cpu })
        }
        // Every frame that did work, in order: when it began, its CPU, its length.
        out["busy"] = frames.filter { $0.cpu >= 2 }.prefix(80).map { [Self.round($0.at), Self.round($0.cpu), Self.round($0.wall)] }
        let heavy = frames.sorted { $0.cpu > $1.cpu }.prefix(4).filter { $0.cpu >= 8 }
        out["heavy"] = heavy.map { frame -> [String: Any] in
            var entry: [String: Any] = ["at": Self.round(frame.at), "cpu": Self.round(frame.cpu), "wall": Self.round(frame.wall), "named": Self.round(frame.named),
                                        "spans": frame.spans.mapValues(Self.round), "counts": frame.counts]
            let from = windowStart + frame.at / 1000
            if let raw = ChatFrameSampler.take(from: from, to: from + frame.wall / 1000) { entry["profile"] = ChatFrameSampler.inclusive(raw, top: 28) }
            return entry
        }
        // The frame the action ran in: what the tap itself waits for before anything moves.
        if let first = frames.first {
            out["frame0"] = ["cpu": Self.round(first.cpu), "wall": Self.round(first.wall), "spans": first.spans.mapValues(Self.round), "counts": first.counts] as [String: Any]
        }
        out["spans"] = windowTrace.spans
        out["counts"] = windowTrace.counts
        out["perf"] = perf.mapValues(Self.round)
        out["events"] = Array(events.prefix(40)) + events.dropFirst(40).filter { $0.contains(" chat.stale ") || $0.contains(" chat.backFirst ") }
        if !windowNotes.isEmpty { out["seq"] = windowNotes }
        if let raw = ChatFrameSampler.take(from: windowStart, to: windowEnd) {
            out["profile"] = ChatFrameSampler.inclusive(raw, top: 60)
            if !under.isEmpty { out["under"] = Dictionary(uniqueKeysWithValues: under.map { ($0, ChatFrameSampler.under(raw, $0)) }) }
        }
        emit(Self.line(out))
    }

    @objc private func perfCount(_ note: Notification) {
        guard measuring, let name = note.userInfo?["name"] as? String, let by = note.userInfo?["by"] as? Double else { return }
        perf[name, default: 0] += by
    }

    @objc private func perfEvent(_ note: Notification) {
        guard measuring, let name = note.userInfo?["name"] as? String, let detail = note.userInfo?["detail"] as? String else { return }
        // The stale watch's lines are read whole (what a frame was behind on).
        let keep = name.hasPrefix("chat.stale") || name.hasPrefix("chat.back") ? 320 : 90
        events.append("\(Int((CACurrentMediaTime() - windowStart) * 1000)) \(name) \(detail.prefix(keep))")
    }

    @objc private func keyboard(_ note: Notification) {
        guard measuring else { return }
        events.append("\(Int((CACurrentMediaTime() - windowStart) * 1000)) \(note.name == UIResponder.keyboardWillShowNotification ? "keyboardWillShow" : "keyboardWillHide")")
    }

    // MARK: Output

    private static func round(_ value: Double) -> Double { (value * 10).rounded() / 10 }

    private static func line(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    private func emit(_ text: String) {
        let line = "CHATOPEN " + text
        NSLog("%@", line.count > 900 ? String(line.prefix(900)) : line)
        let data = Data((line + "\n").utf8)
        for path in logPaths {
            if let handle = FileHandle(forWritingAtPath: path) {
                handle.seekToEndOfFile()
                handle.write(data)
                try? handle.close()
            } else {
                FileManager.default.createFile(atPath: path, contents: data)
            }
        }
    }
}
#endif
