#if os(iOS)
import CmuxMobileDesign
@testable import CmuxMobileMarkdown
import Darwin
import SwiftUI
import Synchronization
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// Chat math scrolls in the way the Feed's does (`FeedWebScrollFrameTests`), frame by frame from the display link as
/// listperf's autoscroll moves a list, but in the kit and through the real transcript (`ChatTranscriptController`):
/// each math row (an inline-math paragraph, a display block) is a SwiftUI row whose body the web renderer draws.
/// Once the transcript rests, every math body on screen shows its drawing, never its TeX source; and no frame the
/// transcript moves in changes the height of a row on screen or moves the rows the reader sees (a body measured while
/// the reader scrolls waits for the rest, then all go in together). Scrolled up, back through the chat: a row that
/// comes in at the top and changes height there pushes every row under it.
@MainActor @Suite(.serialized) struct ChatMathScrollFrameTests {
    /// A turn whose answer has inline math and a display block, different for every `salt` (bodies the renderer
    /// has not measured).
    static func mathTurn(_ n: Int, salt: String) -> [AgentSessionEvent] {
        let at = SmoothChatTests.at
        let answer = "Answer **\(n)**\(salt)\n\nRetry \(n)\(salt) backs off by $d_n = \\min(d_{\\max}, d_0 2^n)$ with jitter, so it waits "
            + "about $\(n % 9 + 1)\\,\\text{s}$ before the next one.\n\n$$\n\\frac{a_{\(n)}}{b_{\(n)}} = \\sum_{k=0}^{\(n % 7 + 2)} 2^{-k}\n$$\n\n"
            + "Then it tries again.\n"
        return [
            .userMessage(text: "prompt \(n)", promptId: "p\(n)", turnId: "t\(n)", attachments: [], at: at),
            .turnStarted(turnId: "t\(n)", at: at),
            .update(.agentMessageChunk(text: answer, messageId: "m\(n)")),
            .turnResult(turnId: "t\(n)", status: .completed, errorText: nil, at: at),
        ]
    }

    /// A turn whose answer is sixteen short paragraphs of inline math (a derivation): a dense transcript, more math
    /// bodies on screen than the renderer's cap, so bodies on screen wait for a web view.
    static func denseTurn(_ n: Int, salt: String) -> [AgentSessionEvent] {
        let at = SmoothChatTests.at
        var answer = "Steps **\(n)**\(salt)\n\n"
        for k in 0 ..< 16 { answer += "$x_{\(n),\(k)} = \(k + 1)\\,y$\n\n" }
        return [
            .userMessage(text: "prompt \(n)", promptId: "p\(n)", turnId: "t\(n)", attachments: [], at: at),
            .turnStarted(turnId: "t\(n)", at: at),
            .update(.agentMessageChunk(text: answer, messageId: "m\(n)")),
            .turnResult(turnId: "t\(n)", status: .completed, errorText: nil, at: at),
        ]
    }

    /// listperf's chat-200 turn (`MockStressContent`): a prompt, and an answer with a code block, a table and a
    /// list. No math.
    static func plainTurn(_ n: Int, salt: String) -> [AgentSessionEvent] {
        let at = SmoothChatTests.at
        return [
            .userMessage(text: MockStressContent.prompt(n), promptId: "p\(n)", turnId: "t\(n)", attachments: [], at: at),
            .turnStarted(turnId: "t\(n)", at: at),
            .update(.agentMessageChunk(text: MockStressContent.answer(n), messageId: "m\(n)")),
            .turnResult(turnId: "t\(n)", status: .completed, errorText: nil, at: at),
        ]
    }

    @MainActor struct Rig {
        let controller: ChatTranscriptController
        let scroll: UICollectionView
        let window: UIWindow
    }

    /// A transcript of `turns` math turns (`turn`), read from two screens above its newest turn, at rest.
    static func rig(turns: Int, salt: String, turn: @MainActor (Int, String) -> [AgentSessionEvent] = mathTurn, dense: Bool = false) async throws -> Rig {
        let store = AgentChatStore(source: SmoothChatTests.Silent())
        store.nextFrame = nil
        store.apply(.batch((0 ..< turns).flatMap { turn($0, salt) }))
        let controller = ChatTranscriptController(
            placement: .owned, surface: AgentChatSurface(), store: store,
            empty: AnyView(EmptyView()), dock: AnyView(Color.clear.frame(height: 96)), jump: nil
        )
        let scene = UIApplication.shared.connectedScenes.lazy.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: .zero)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        let scroll = try #require(controller.view.subviews.lazy.compactMap { $0 as? ChatTranscriptCollectionView }.first)
        // The list lays its rows out over later turns of the run loop.
        await wait(seconds: 10, in: window) { scroll.contentSize.height >= 8000 }
        try #require(scroll.contentSize.height >= 8000, "content measured \(scroll.contentSize.height)")
        // Two screens up from the newest turn (a reader going back through the chat), no longer following it.
        controller.scrollTranscript(toContentY: scroll.contentSize.height - 2 * scroll.bounds.height, animated: false)
        let rig = Rig(controller: controller, scroll: scroll, window: window)
        if dense { await settle(rig, seconds: 10) } else { await rest(rig, seconds: 10) }
        return rig
    }

    // MARK: Waiting

    /// Lets `n` display frames go by, laying the window out in each.
    static func frames(_ window: UIWindow, _ n: Int) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            var left = n
            var token: FrameClock.Token?
            token = FrameClock.shared.subscribe { _ in
                window.layoutIfNeeded()
                left -= 1
                guard left <= 0, let current = token else { return }
                FrameClock.shared.unsubscribe(current)
                token = nil
                done.resume()
            }
        }
    }

    /// Waits up to `seconds` for `done`, checking it every display frame.
    static func wait(seconds: Double, in window: UIWindow, until done: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            window.layoutIfNeeded()
            if done() { return }
            await frames(window, 1)
        }
    }

    /// Until every math body on screen shows its drawing and the rows on screen have kept their heights for ten
    /// frames.
    static func rest(_ rig: Rig, seconds: Double) async {
        var last: [Int: CGFloat] = [:]
        var steady = 0
        await wait(seconds: seconds, in: rig.window) {
            let heights = rowHeights(rig.scroll)
            steady = heights == last ? steady + 1 : 0
            last = heights
            return steady >= 10 && mathOnScreen(rig).allSatisfy(\.isPainted)
        }
    }

    /// Until the rows on screen have kept their heights, and the bodies holding a web view stayed the same and
    /// showed their drawings, for ten frames (a dense transcript: more bodies on screen than web views).
    static func settle(_ rig: Rig, seconds: Double) async {
        var lastHeights: [Int: CGFloat] = [:]
        var lastHolders: Set<ObjectIdentifier> = []
        var steady = 0
        await wait(seconds: seconds, in: rig.window) {
            let heights = rowHeights(rig.scroll)
            let shown = webHosts(in: rig.scroll).filter(\.isShowing)
            let holders = Set(shown.map(ObjectIdentifier.init))
            steady = heights == lastHeights && holders == lastHolders && shown.allSatisfy(\.isPainted) ? steady + 1 : 0
            lastHeights = heights
            lastHolders = holders
            return steady >= 10
        }
    }

    // MARK: Reading the screen

    /// The height of each row the transcript shows on screen, by row.
    static func rowHeights(_ scroll: UICollectionView) -> [Int: CGFloat] { rowFrames(scroll).mapValues(\.height) }

    /// Where each row the transcript shows on screen is, in its content, by row.
    static func rowFrames(_ scroll: UICollectionView) -> [Int: CGRect] {
        var frames: [Int: CGRect] = [:]
        for indexPath in scroll.indexPathsForVisibleItems {
            guard let cell = scroll.cellForItem(at: indexPath), !cell.isHidden, cell.frame.intersects(scroll.bounds) else { continue }
            frames[indexPath.item] = cell.frame
        }
        return frames
    }

    /// The height of each math body on screen, by body.
    static func bodyHeights(_ rig: Rig) -> [ObjectIdentifier: CGFloat] {
        Dictionary(mathOnScreen(rig).map { (ObjectIdentifier($0), $0.bounds.height) }, uniquingKeysWith: { a, _ in a })
    }

    /// Math bodies on screen that do not fit their row: drawn past the row's end, or over the next row.
    static func cut(_ rig: Rig) -> [String] {
        let scroll = rig.scroll
        var out: [String] = []
        for host in mathOnScreen(rig) {
            guard let cell = sequence(first: host as UIView, next: { $0.superview }).first(where: { $0 is UICollectionViewCell }) else { continue }
            let body = host.convert(host.bounds, to: scroll)
            if body.maxY > cell.frame.maxY + 0.5 {
                out.append("body \(Int(body.minY))..\(Int(body.maxY)) past row \(Int(cell.frame.minY))..\(Int(cell.frame.maxY)) drawn=\(host.isPainted)")
            }
        }
        return out
    }

    static func webHosts(in view: UIView) -> [WebMarkdownUIView] {
        if let host = view as? WebMarkdownUIView { return [host] }
        return view.subviews.flatMap(webHosts)
    }

    /// The math bodies on screen: in the rig's window, shown (no hidden cell), meeting the transcript's visible part.
    static func mathOnScreen(_ rig: Rig) -> [WebMarkdownUIView] {
        let visible = rig.scroll.convert(rig.scroll.bounds, to: rig.window).intersection(rig.window.bounds)
        return webHosts(in: rig.scroll).filter { host in
            guard host.window === rig.window, host.bounds.width > 0, host.bounds.height > 0 else { return false }
            guard !sequence(first: host as UIView, next: { $0.superview }).contains(where: \.isHidden) else { return false }
            return host.convert(host.bounds, to: rig.window).intersects(visible)
        }
    }

    // MARK: Driving

    /// One display frame of a driven scroll.
    struct Frame {
        var index: Int
        var intervalMs: Double
        var nominalMs: Double
        /// The main thread's CPU time since the last frame (ms).
        var cpuMs: Double
        /// The transcript moved in this frame.
        var moving: Bool
        /// Rows on screen in this frame and the last whose height changed.
        var resized: Int
        /// Math bodies on screen in this frame and the last whose height changed.
        var bodiesResized: Int
        /// Rows on screen in this frame and the last whose place on screen moved by other than the scroll's step (a
        /// row above them changed height and the offset did not follow): what the reader sees jumped.
        var jumped: Int
        /// Math bodies on screen showing their text, and showing their drawing.
        var text: Int
        var drawn: Int
        /// Math bodies that came on screen in this frame (off it in the last), and those of them showing their text
        /// (the TeX source) rather than their drawing.
        var entered: Int
        var enteredAsText: Int
        /// Drawings revealed in this frame (the paint signal's answers; nil: not counted at this commit).
        var reveals: Int?
        /// The paint signal's main-thread time in this frame (ms; nil: not counted).
        var paintMs: Double?
        /// Math bodies that took a web view in this frame (lent, handed over or made), and that gave theirs up.
        var took = 0
        var gave = 0
        /// Web views alive after this frame, and math bodies on screen holding none (waiting for one).
        var live = 0
        var waitingOnScreen = 0
        /// The main thread's retired instructions and cycles in this frame, and its CPU time (ms) on each kind of
        /// core (performance level 0 the fastest); nil and empty where the kernel does not count them.
        var instructions: UInt64?
        var cycles: UInt64?
        var cpuMsByLevel: [Double] = []
        /// The frame's main-thread work (ms) at this run's own pace (`calibrated`); its CPU time where no
        /// instructions were counted.
        var workMs: Double = 0
    }

    /// The main thread's counters from the kernel (`proc_pidinfo` `PROC_PIDTHREADCOUNTS`, macOS 14 / iOS 17).
    struct ThreadCounts {
        var instructions: UInt64
        var cycles: UInt64
        var cpuMsByLevel: [Double]
        static func - (now: ThreadCounts, then: ThreadCounts) -> ThreadCounts {
            ThreadCounts(instructions: now.instructions &- then.instructions, cycles: now.cycles &- then.cycles,
                         cpuMsByLevel: zip(now.cpuMsByLevel, then.cpuMsByLevel).map { $0 - $1 })
        }
    }

    private typealias ProcPidInfo = @convention(c) (Int32, Int32, UInt64, UnsafeMutableRawPointer?, Int32) -> Int32
    /// `proc_pidinfo` from libSystem (the iOS SDK declares no libproc.h); `RTLD_DEFAULT` is -2.
    private static let procPidInfo: ProcPidInfo? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "proc_pidinfo")
        .map { unsafeBitCast($0, to: ProcPidInfo.self) }
    private static let msPerTick: Double = {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        return Double(timebase.numer) / Double(timebase.denom) / 1_000_000
    }()

    /// The calling thread's counters; nil where the kernel counts no instructions for it.
    static func mainThreadCounts() -> ThreadCounts? {
        guard let procPidInfo else { return nil }
        var thread: UInt64 = 0
        pthread_threadid_np(nil, &thread)
        // struct proc_threadcounts: a 16-bit length and 6 reserved bytes, then for each performance level five
        // UInt64: instructions, cycles, user and system time (mach ticks), energy (nJ).
        let header = 8, stride = 40, levels = 4
        var buffer = [UInt8](repeating: 0, count: header + levels * stride)
        let size = buffer.withUnsafeMutableBytes { procPidInfo(getpid(), 34 /* PROC_PIDTHREADCOUNTS */, thread, $0.baseAddress, Int32($0.count)) }
        guard size >= Int32(header + stride) else { return nil }
        let counted = min((Int(size) - header) / stride, levels)
        return buffer.withUnsafeBytes { bytes in
            func word(_ level: Int, _ field: Int) -> UInt64 { bytes.loadUnaligned(fromByteOffset: header + level * stride + field * 8, as: UInt64.self) }
            let counts = ThreadCounts(instructions: (0 ..< counted).map { word($0, 0) }.reduce(0, &+),
                                      cycles: (0 ..< counted).map { word($0, 1) }.reduce(0, &+),
                                      cpuMsByLevel: (0 ..< counted).map { Double(word($0, 2) &+ word($0, 3)) * msPerTick })
            return counts.instructions > 0 ? counts : nil
        }
    }

    /// Each frame's main-thread work (ms) at this run's own pace: its retired instructions over the rate the main
    /// thread retired them at in this run (instructions a CPU-ms, the median over frames of at least 2 ms). A host
    /// that starves the thread (moves it to a slower core, shares its caches, slows its clock) makes the same
    /// instructions take more CPU time; counted this way that frame costs the app's work, not the host's, and the
    /// 16.7 ms budget stays 16.7 ms of this run's own frames. Where the kernel counts no instructions (fewer than 20
    /// such frames), a frame's work is its CPU time. Returns the rate (nil: CPU time).
    static func calibrated(_ frames: [Frame]) -> (frames: [Frame], instructionsPerMs: Double?) {
        let rates = frames.compactMap { f in f.instructions.flatMap { f.cpuMs >= 2 && $0 > 0 ? Double($0) / f.cpuMs : nil } }
        guard rates.count >= 20 else {
            return (frames.map { var f = $0; f.workMs = f.cpuMs; return f }, nil)
        }
        let rate = percentile(rates, 0.5)
        return (frames.map { var f = $0; f.workMs = f.instructions.map { Double($0) / rate } ?? f.cpuMs; return f }, rate)
    }

    /// Proof twins, off here: `stallTwin` burns 200 ms of main-thread CPU in each settle pass that has bodies to
    /// fill (the budget must catch it); `hogTwin` keeps every core busy beside the run, a starved host (the budget
    /// must not count it as the app's work).
    static let stallTwin = false, hogTwin = false
    static var burnSink: UInt64 = 0

    static func burn(ms: Double) {
        let until = mainThreadCPUSeconds() + ms / 1000
        var x = burnSink | 1
        while mainThreadCPUSeconds() < until {
            for _ in 0 ..< 10_000 { x = x &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407 }
        }
        burnSink = x
    }

    static func mainThreadCPUSeconds() -> Double {
        let thread = mach_thread_self()
        defer { mach_port_deallocate(mach_task_self_, thread) }
        var info = thread_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count) }
        }
        guard result == KERN_SUCCESS else { return 0 }
        func seconds(_ value: time_value_t) -> Double { Double(value.seconds) + Double(value.microseconds) / 1_000_000 }
        return seconds(info.user_time) + seconds(info.system_time)
    }

    /// Moves the transcript `step()` points in each of `frames` display frames (0 holds it still), from the display
    /// link as an autoscroll does, and records each frame.
    static func drive(_ rig: Rig, frames: Int, step: @escaping () -> CGFloat) async -> [Frame] {
        let scroll = rig.scroll
        var recorded: [Frame] = []
        recorded.reserveCapacity(frames)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            var lastTimestamp: CFTimeInterval?
            var lastCPU = mainThreadCPUSeconds()
            var lastCounts = mainThreadCounts()
            var lastHeights = rowHeights(scroll)
            var lastFrames = rowFrames(scroll)
            var lastOffset = scroll.contentOffset.y
            var lastBodies = bodyHeights(rig)
            var lastShown = Set(mathOnScreen(rig).map(ObjectIdentifier.init))
            var lastPaint = ChatMathShim.paint()
            // Every body seen (weak): one that left the view tree still counts when it gives its web view up.
            let seen = NSHashTable<WebMarkdownUIView>.weakObjects()
            webHosts(in: scroll).forEach(seen.add)
            var lastHolding = Set(seen.allObjects.filter(\.isShowing).map(ObjectIdentifier.init))
            var lastStep: CGFloat = 0
            var token: FrameClock.Token?
            token = FrameClock.shared.subscribe { frame in
                let cpu = mainThreadCPUSeconds()
                let counts = mainThreadCounts()
                let rows = rowFrames(scroll)
                let heights = rows.mapValues(\.height)
                let bodies = bodyHeights(rig)
                let paint = ChatMathShim.paint()
                webHosts(in: scroll).forEach(seen.add)
                let holding = Set(seen.allObjects.filter(\.isShowing).map(ObjectIdentifier.init))
                if let lastTimestamp {
                    let resized = heights.filter { row, height in lastHeights[row].map { abs($0 - height) > 0.5 } ?? false }.count
                    // On screen: a row's top less the offset; the scroll moved it by the step, nothing else may.
                    let jumped = rows.filter { row, frame in
                        lastFrames[row].map { old in abs((frame.minY - scroll.contentOffset.y) - (old.minY - lastOffset) + lastStep) > 0.5 } ?? false
                    }.count
                    let bodiesResized = bodies.filter { body, height in lastBodies[body].map { abs($0 - height) > 0.5 } ?? false }.count
                    let shown = mathOnScreen(rig)
                    let drawn = shown.filter(\.isPainted).count
                    let entered = shown.filter { !lastShown.contains(ObjectIdentifier($0)) }
                    var recordedFrame = Frame(index: recorded.count, intervalMs: (frame.timestamp - lastTimestamp) * 1000,
                                          nominalMs: max(frame.nominal, 1.0 / 120) * 1000, cpuMs: (cpu - lastCPU) * 1000,
                                          moving: lastStep != 0, resized: resized, bodiesResized: bodiesResized, jumped: jumped, text: shown.count - drawn, drawn: drawn,
                                          entered: entered.count, enteredAsText: entered.filter { !$0.isPainted }.count,
                                          reveals: paint.flatMap { now in lastPaint.map { now.answers - $0.answers } },
                                          paintMs: paint.flatMap { now in lastPaint.map { (now.seconds - $0.seconds) * 1000 } },
                                          took: holding.subtracting(lastHolding).count, gave: lastHolding.subtracting(holding).count,
                                          live: WebMarkdownRenderer.shared.census.live, waitingOnScreen: shown.filter { !$0.isShowing }.count)
                    if let counts, let lastCounts {
                        let spent = counts - lastCounts
                        recordedFrame.instructions = spent.instructions
                        recordedFrame.cycles = spent.cycles
                        recordedFrame.cpuMsByLevel = spent.cpuMsByLevel
                    }
                    recordedFrame.workMs = recordedFrame.cpuMs
                    recorded.append(recordedFrame)
                }
                lastHolding = holding
                lastTimestamp = frame.timestamp
                lastHeights = heights
                lastFrames = rows
                lastOffset = scroll.contentOffset.y
                lastBodies = bodies
                lastShown = Set(mathOnScreen(rig).map(ObjectIdentifier.init))
                lastPaint = paint
                guard recorded.count < frames else {
                    if let token { FrameClock.shared.unsubscribe(token) }
                    token = nil
                    return done.resume()
                }
                let dy = step()
                let maxY = scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom
                let y = min(max(scroll.contentOffset.y + dy, -scroll.adjustedContentInset.top), maxY)
                lastStep = y - scroll.contentOffset.y
                if lastStep != 0 { scroll.contentOffset.y = y }
                // The frame's own bookkeeping is not the app's work.
                lastCPU = mainThreadCPUSeconds()
                lastCounts = mainThreadCounts()
            }
        }
        return recorded
    }

    static func tsv(_ frames: [Frame]) -> String {
        var tsv = "frame\tinterval_ms\tnominal_ms\tcpu_ms\tmoving\tresized\tbodies_resized\tjumped\tentered\tentered_as_text\ttext\tdrawn\treveals\tpaint_ms\ttook\tgave\tlive\twaiting_on_screen\twork_ms\tinstructions\tcycles\tcpu_ms_by_level\n"
        for f in frames {
            tsv += "\(f.index)\t\(String(format: "%.2f", f.intervalMs))\t\(String(format: "%.2f", f.nominalMs))\t\(String(format: "%.2f", f.cpuMs))\t"
                + "\(f.moving)\t\(f.resized)\t\(f.bodiesResized)\t\(f.jumped)\t\(f.entered)\t\(f.enteredAsText)\t\(f.text)\t\(f.drawn)\t\(f.reveals.map(String.init) ?? "-")\t\(f.paintMs.map { String(format: "%.3f", $0) } ?? "-")\t"
                + "\(f.took)\t\(f.gave)\t\(f.live)\t\(f.waitingOnScreen)\t\(String(format: "%.2f", f.workMs))\t\(f.instructions.map(String.init) ?? "-")\t"
                + "\(f.cycles.map(String.init) ?? "-")\t\(f.cpuMsByLevel.map { String(format: "%.2f", $0) }.joined(separator: ","))\n"
        }
        return tsv
    }

    static func percentile(_ values: [Double], _ p: Double) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        return sorted[min(sorted.count - 1, max(0, Int((p * Double(sorted.count)).rounded(.up)) - 1))]
    }

    // MARK: The check

    /// A reader's drag up a math transcript with short rests: 24 frames at 25 pt a frame (1,500 pt/s at 60 Hz),
    /// then still until every math body on screen shows its drawing and the rows keep their heights (at most two
    /// seconds), eight times, and a last burst. Every rest ends drawn (no TeX source on screen, no body past its
    /// row), and no moving frame changes the height of a row on screen or moves the rows on screen.
    ///
    /// Each rest has two seconds of the main thread and the process's math web views, so it runs only in a run of
    /// its own (`CMUX_KIT_MEASURED_ALONE=1`, scripts/ci/ios_kit_measured_alone.py). Beside the other `@MainActor`
    /// suites of CmuxMobileAgentChatTests, which take the same main thread and renderer pool, every rest of a
    /// whole-kit run still showed TeX source at two seconds (4 of 5 runs, "rest 0: 2 bodies as text"); alone it
    /// passed (T54).
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CMUX_KIT_MEASURED_ALONE"] == "1",
                   "gives each rest two seconds of the main thread and the math web views: runs alone, CMUX_KIT_MEASURED_ALONE=1"))
    func mathScrollsInDrawnAndNoRowResizesWhileTheTranscriptMoves() async throws {
        let salt = " (\(UUID().uuidString.prefix(8)))"
        // Every math body this transcript made (weak): other suites' views in the same process are not counted.
        let mine = NSHashTable<WebMarkdownUIView>.weakObjects()
        weak var closed: ChatTranscriptController?
        do {
            let rig = try await Self.rig(turns: 40, salt: salt)
            closed = rig.controller
            try await run(rig, mine: mine)
            // The transcript goes (its screen closed), and its bodies' web views with it. UIKit can keep the closed
            // collection view and its cells a while (a WebKit page proxy refers to it), so the bodies must give their
            // web views back on their own (`WebMarkdownUIView.screenClosed`).
            rig.window.rootViewController = nil
            rig.window.isHidden = true
        }
        await Self.wait(seconds: 8, in: UIWindow(frame: .zero)) { closed == nil && mine.allObjects.allSatisfy { !$0.isShowing } }
        let held = mine.allObjects.filter(\.isShowing)
        let needs = held.map { "need=\(ChatMathShim.need($0)) window=\($0.window != nil)" }
        Attachment.record("CHATMATH-TEARDOWN held=\(held.count) \(needs)", named: "chatmath-teardown.txt")
        #expect(closed == nil, "the closed transcript's controller is still alive")
        #expect(held.isEmpty, "\(held.count) of the transcript's math bodies hold a web view with no transcript: \(needs)")
    }

    /// A height a math body's page draws while the transcript moves waits until the transcript rests, then goes in:
    /// no row on screen changes height under the reader's finger. The height is the page's own message for the
    /// body's current render (its web view's `onHeight`), sent in a frame the transcript moves in, so the check does
    /// not depend on when a page happens to report: `mathScrollsInDrawnAndNoRowResizesWhileTheTranscriptMoves` sees
    /// a body resize while moving only if a page reports mid-drag, which a fast host may never do (a SwiftUI body
    /// that took its height while moving went unnoticed there).
    @Test func aHeightDrawnWhileTheTranscriptMovesWaitsUntilItRests() async throws {
        let rig = try await Self.rig(turns: 40, salt: " (\(UUID().uuidString.prefix(8)))")
        defer {
            rig.window.rootViewController = nil
            rig.window.isHidden = true
        }
        // A math body on screen, away from the edges, holding its web view.
        let middle = rig.scroll.convert(rig.scroll.bounds, to: rig.window).midY
        let host = try #require(Self.mathOnScreen(rig).filter { $0.heldWebView != nil }
            .min { abs($0.convert($0.bounds, to: rig.window).midY - middle) < abs($1.convert($1.bounds, to: rig.window).midY - middle) },
            "no math body on screen holds a web view")
        let web = try #require(host.heldWebView)
        // The test is the page from here on: the real page's own reports are cut off, so only the height below
        // reaches the body. Before, the real page could post a height of its own for the same render mid-drag (its
        // layout settling on a busy simulator), and that one replaced the test's held height (pr pipeline / ios,
        // cmux#83274 and base batch ticks 2026-12-13/14: waiting 82.0, expected 148.0).
        let report = try #require(web.onHeight, "the body's web view has no height handler")
        web.onHeight = nil
        let drawn = host.drawnBodyHeight ?? host.bounds.height
        let height = drawn + 40
        // What the body's owner is given, and whether the transcript moved in that turn: the moment the height goes
        // in is the one that matters, not a later read (giving it resizes the row, which can move the offset again).
        var given: [(height: CGFloat, moving: Bool)] = []
        let owner = host.onHeight
        host.onHeight = { value in
            given.append((value, WebMarkdownPlaces.shared.isMoving(host.scroller)))
            owner?(value)
        }
        // The reader's finger is on the transcript and moves it 2 pt a frame (`benchTracking`, as the scroll bench
        // drags it): it reads as moving for as long as the finger is down. Before, only the offset's last change said
        // so, for `WebMarkdownPlaces.rest` (0.15 s) of wall clock, and one late frame on a busy simulator outlasted
        // that between two steps: "the transcript did not read as moving" (base, pr pipeline / ios 2026-12-15).
        let transcript = try #require(rig.scroll as? ChatTranscriptCollectionView, "the transcript is not its own collection view")
        transcript.benchTracking = true
        defer { transcript.benchTracking = false }
        func step() async {
            rig.scroll.contentOffset.y -= 2
            await Self.frames(rig.window, 1)
        }
        for _ in 0 ..< 3 { await step() }
        try #require(WebMarkdownPlaces.shared.isMoving(host.scroller), "the transcript did not read as moving")
        // The page reports its body's new height in a frame the transcript moves in.
        report(height)
        #expect(host.waitingHeight == height, "a height drawn while the transcript moved went in at once (waiting: \(String(describing: host.waitingHeight)))")
        for _ in 0 ..< 3 { await step() }
        #expect(host.waitingHeight == height, "a height drawn while the transcript moved went in before it rested")
        #expect(given.isEmpty, "the body's owner was given a height while the transcript moved: \(given)")
        // The finger lifts. Still: it goes in once the transcript has rested (`WebMarkdownPlaces.rest`).
        transcript.benchTracking = false
        await Self.wait(seconds: 2, in: rig.window) { host.waitingHeight == nil }
        #expect(host.waitingHeight == nil, "the held height did not go in once the transcript rested")
        #expect(given.count == 1 && given.first?.height == height, "the held height went in once: \(given)")
        #expect(given.first?.moving == false, "the held height went in while the transcript still read as moving")
    }

    /// The renderer's whole cap in use and bodies on screen waiting for a web view, through drags at listperf's
    /// speed (40 pt a frame, 2,400 pt/s) and rests: no math body takes a web view in a frame the transcript moves in
    /// (one coming on screen keeps its text; a hand-off re-parents a web view and renders, most of a frame), and no
    /// frame it moves in takes more than a 60 Hz frame of main-thread time. Once it rests, the bodies on screen
    /// take the web views the bodies that left gave back, a few a frame, and no frame that does takes more than a
    /// 60 Hz frame either; at rest every web view is on screen (a body there waits only when more show than the cap).
    ///
    /// A frame's cost is the main thread's work between two frames: its retired instructions at this run's own
    /// pace (`calibrated`), so a host that starves the thread does not read as the app's work; the wall interval
    /// stays in the log only to tell the two apart. That work (as its CPU time, `mainThreadCPUSeconds`) counts
    /// every other `@MainActor` suite's work on that thread in the same frame, so it runs only in a run of its own
    /// (`CMUX_KIT_MEASURED_ALONE=1`, scripts/ci/ios_kit_measured_alone.py). Beside `ChatFollowMotionTests` in one
    /// process (2026-12-06), one settling frame read 24.6 ms against the 16.7 ms budget (T54).
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CMUX_KIT_MEASURED_ALONE"] == "1",
                   "counts the main thread's CPU time per frame: runs alone, CMUX_KIT_MEASURED_ALONE=1"))
    func denseMathTakesNoWebViewAndNoFrameOverBudgetWhileTheTranscriptMoves() async throws {
        let salt = " (\(UUID().uuidString.prefix(8)))"
        let rig = try await Self.rig(turns: 40, salt: salt, turn: Self.denseTurn, dense: true)
        defer {
            rig.window.rootViewController = nil
            rig.window.isHidden = true
        }
        let budgetMs = 1000.0 / 60, step: CGFloat = 40
        let burst = 24, pauses = 8, restLimit = 2.0
        // The limit is this many frames too: a starved host can draw 4 frames in 2 s, and the bodies fill a few a frame.
        let restFrames = 120
        var phase = 0, inPhase = 0
        var restStarted: Date?
        var steady = 0
        var lastHeights: [Int: CGFloat] = [:]
        var lastHolders: Set<ObjectIdentifier> = []
        var rests: [(frames: Int, live: Int, waiting: Int, drawnOnScreen: Int, drawnHolders: Bool)] = []
        let total = (burst + 240) * pauses + burst
        var stopped = false
        #if DEBUG
        if Self.stallTwin { WebMarkdownPlaces.settleWillTake = { Self.burn(ms: 200) } }
        defer { WebMarkdownPlaces.settleWillTake = nil }
        #endif
        let hog = Self.hogTwin ? ChatMathHog(threads: ProcessInfo.processInfo.activeProcessorCount) : nil
        let driven = await Self.drive(rig, frames: total) {
            if stopped { return 0 }
            inPhase += 1
            if phase % 2 == 0 {
                if inPhase <= burst { return -step }
                if phase >= pauses * 2 {
                    stopped = true
                    return 0
                }
                phase += 1
                inPhase = 1
                restStarted = Date()
                steady = 0
                lastHeights = [:]
                lastHolders = []
                return 0
            }
            // Resting: until the rows and the bodies holding web views stay the same, drawn, or the limit.
            let heights = Self.rowHeights(rig.scroll)
            let shown = Self.webHosts(in: rig.scroll).filter(\.isShowing)
            let holders = Set(shown.map(ObjectIdentifier.init))
            steady = heights == lastHeights && holders == lastHolders && shown.allSatisfy(\.isPainted) ? steady + 1 : 0
            lastHeights = heights
            lastHolders = holders
            let timedOut = inPhase >= restFrames && Date().timeIntervalSince(restStarted ?? Date()) > restLimit
            guard steady >= 10 || timedOut else { return 0 }
            let census = WebMarkdownRenderer.shared.census
            let onScreen = Self.mathOnScreen(rig)
            let waiting = onScreen.filter { !$0.isShowing }.count
            rests.append((inPhase, census.live, waiting, onScreen.filter(\.isShowing).count, shown.allSatisfy(\.isPainted)))
            phase += 1
            inPhase = 1
            return -step
        }
        hog?.stop()
        let (frames, instructionsPerMs) = Self.calibrated(driven)
        await Self.settle(rig, seconds: 10)
        Attachment.record(Self.tsv(frames), named: "chatmath-dense-frames.tsv")

        let cap = WebMarkdownRenderer.engineCap
        let moving = frames.filter(\.moving)
        let still = frames.filter { !$0.moving }
        // The case the bound is for: every web view the renderer may have is alive and bodies on screen wait.
        let pressed = moving.filter { $0.live >= cap && $0.waitingOnScreen > 0 }
        // A frame after a stall longer than the settle time (`WebMarkdownPlaces.rest`) follows a rest by the rule, so a
        // body may take a web view in it; its work still counts against the budget.
        let stalls = moving.filter { $0.intervalMs > ChatMathShim.rest * 1000 }
        let takingMoving = moving.filter { $0.took > 0 && $0.intervalMs <= ChatMathShim.rest * 1000 }
        let overBudgetMoving = moving.filter { $0.workMs > budgetMs }
        let overBudgetStill = still.filter { $0.workMs > budgetMs }
        // The frames that fill the waiting bodies once the transcript rests (`settle`, a few a frame).
        let overBudgetSettle = still.filter { $0.took > 0 && $0.workMs > budgetMs }
        let movingCPU = moving.map(\.cpuMs), stillCPU = still.map(\.cpuMs)
        func describe(_ f: Frame) -> String {
            "#\(f.index) work=\(String(format: "%.1f", f.workMs))ms cpu=\(String(format: "%.1f", f.cpuMs))ms "
                + "cpuByLevel=\(f.cpuMsByLevel.map { String(format: "%.1f", $0) }) interval=\(String(format: "%.1f", f.intervalMs))ms took=\(f.took) gave=\(f.gave) live=\(f.live) waiting=\(f.waitingOnScreen) entered=\(f.entered)"
        }
        let settleWork = still.filter { $0.took > 0 }.map(\.workMs)
        let line = "CHATMATH-DENSE measure=\(instructionsPerMs.map { String(format: "instructions@%.0f/ms", $0) } ?? "cpu") "
            + "stallTwin=\(Self.stallTwin) hogTwin=\(Self.hogTwin) settleWork mean=\(String(format: "%.2f", settleWork.reduce(0, +) / Double(max(settleWork.count, 1)))) "
            + "max=\(String(format: "%.2f", settleWork.max() ?? 0)) frames=\(frames.count) moving=\(moving.count) pressed=\(pressed.count) rests=\(rests.count) "
            + "restLive=\(rests.map(\.live)) restDrawnOnScreen=\(rests.map(\.drawnOnScreen)) restWaiting=\(rests.map(\.waiting)) restFrames=\(rests.map(\.frames)) "
            + "stalls=\(stalls.count) tookInStalls=\(stalls.map(\.took).reduce(0, +)) "
            + "tookMoving=\(moving.map(\.took).reduce(0, +)) gaveMoving=\(moving.map(\.gave).reduce(0, +)) "
            + "tookStill=\(still.map(\.took).reduce(0, +)) gaveStill=\(still.map(\.gave).reduce(0, +)) "
            + "movingCPU p50=\(String(format: "%.2f", Self.percentile(movingCPU, 0.5))) p99=\(String(format: "%.2f", Self.percentile(movingCPU, 0.99))) max=\(String(format: "%.2f", movingCPU.max() ?? 0)) "
            + "stillCPU p50=\(String(format: "%.2f", Self.percentile(stillCPU, 0.5))) p99=\(String(format: "%.2f", Self.percentile(stillCPU, 0.99))) max=\(String(format: "%.2f", stillCPU.max() ?? 0)) "
            + "overBudgetMoving=\(overBudgetMoving.count) overBudgetStill=\(overBudgetStill.count) overBudgetSettle=\(overBudgetSettle.count) "
            + "settleTakesMax=\(still.map(\.took).max() ?? 0) settleCPUMax=\(String(format: "%.2f", still.filter { $0.took > 0 }.map(\.cpuMs).max() ?? 0)) \(ChatMathShim.settleSummary()) "
            + "takingMoving=\(takingMoving.prefix(4).map(describe)) overMoving=\(overBudgetMoving.prefix(4).map(describe)) overStill=\(overBudgetStill.prefix(4).map(describe))"
        print(line)
        Attachment.record(line, named: "chatmath-dense.txt")
        #expect(moving.count >= burst * (pauses + 1) - 2, "the transcript moved in \(moving.count) frames, not \(burst * (pauses + 1))")
        #expect(rests.count == pauses, "\(rests.count) rests, not \(pauses)")
        #expect(pressed.count >= burst, "only \(pressed.count) moving frames had all \(cap) web views alive and bodies on screen waiting")
        // At rest every web view is on screen: a body there waits only when more math bodies show than the cap.
        let rested = rests.filter { $0.waiting > 0 && $0.drawnOnScreen < cap }
        #expect(rested.isEmpty, "at rest, bodies on screen waited while fewer than \(cap) on screen held a web view: \(rested)")
        #expect(takingMoving.isEmpty, "\(takingMoving.count) moving frames gave a math body a web view: \(takingMoving.prefix(4).map(describe).joined(separator: "; "))")
        #expect(overBudgetSettle.isEmpty, "\(overBudgetSettle.count) frames that gave waiting bodies web views at rest took more than \(String(format: "%.1f", budgetMs)) ms of main-thread work: \(overBudgetSettle.prefix(4).map(describe).joined(separator: "; "))")
        #expect(overBudgetMoving.isEmpty, "\(overBudgetMoving.count) moving frames took more than \(String(format: "%.1f", budgetMs)) ms of main-thread work: \(overBudgetMoving.prefix(4).map(describe).joined(separator: "; "))")
    }

    /// A transcript with no math (listperf's chat-200) never reaches the web renderer: opening it and scrolling it
    /// makes no web body, no web view, and installs no placement observer (`WebMarkdownPlaces`: it starts with
    /// the first web body that follows its place, and goes with the last).
    @Test func aMathFreeTranscriptMakesNoWebViewAndNoPlacementObserver() async throws {
        let before = ChatMathShim.observer()
        let madeBefore = PooledWebView.made.load(ordering: .relaxed)
        let rig = try await Self.rig(turns: 200, salt: "", turn: Self.plainTurn)
        defer {
            rig.window.rootViewController = nil
            rig.window.isHidden = true
        }
        let openedObserver = ChatMathShim.observer()
        let opened = (hosts: Self.webHosts(in: rig.scroll).count, made: PooledWebView.made.load(ordering: .relaxed) - madeBefore)
        // Up through the transcript, a few screens, as listperf's pass does.
        _ = await Self.drive(rig, frames: 120) { -40 }
        await Self.rest(rig, seconds: 5)
        let hosts = Self.webHosts(in: rig.scroll).count
        let made = PooledWebView.made.load(ordering: .relaxed) - madeBefore
        let after = ChatMathShim.observer()
        let line = "CHATMATH-PLAIN turns=200 content=\(Int(rig.scroll.contentSize.height)) before{followed=\(before.followed) observing=\(before.observing)} "
            + "opened{hosts=\(opened.hosts) followed=\(openedObserver.followed) observing=\(openedObserver.observing) made=\(opened.made)} "
            + "scrolled{hosts=\(hosts) followed=\(after.followed) observing=\(after.observing) made=\(made)} \(WebMarkdownRenderer.shared.census)"
        print(line)
        Attachment.record(line, named: "chatmath-plain.txt")
        #expect(opened.hosts == 0 && hosts == 0, "the math-free transcript made \(max(opened.hosts, hosts)) web bodies")
        #expect(opened.made == 0 && made == 0, "opening and scrolling the math-free transcript made \(made) web views")
        #expect(after.followed == before.followed, "the placement observer follows \(after.followed - before.followed) more hosts")
        if !before.observing {
            #expect(!openedObserver.observing && !after.observing, "the placement observer was installed for a transcript with no math")
        }
    }

    private func run(_ rig: Rig, mine: NSHashTable<WebMarkdownUIView>) async throws {
        let burst = 24, pauses = 8, restLimit = 2.0
        var phase = 0, inPhase = 0
        var restStarted: Date?
        var steady = 0
        var lastHeights: [Int: CGFloat] = [:]
        var rests: [(drawn: Bool, text: Int, frames: Int)] = []
        var cuts: [String] = []
        let total = (burst + 240) * pauses + burst
        var stopped = false
        let frames = await Self.drive(rig, frames: total) {
            Self.webHosts(in: rig.scroll).forEach(mine.add)
            if stopped { return 0 }
            inPhase += 1
            if phase % 2 == 0 {
                if inPhase <= burst { return -25 }
                if phase >= pauses * 2 {
                    stopped = true
                    return 0
                }
                phase += 1
                inPhase = 1
                restStarted = Date()
                steady = 0
                lastHeights = [:]
                return 0
            }
            // Resting: until drawn and steady, or the limit.
            let heights = Self.rowHeights(rig.scroll)
            steady = heights == lastHeights ? steady + 1 : 0
            lastHeights = heights
            let shown = Self.mathOnScreen(rig)
            let drawn = steady >= 10 && shown.allSatisfy(\.isPainted)
            let timedOut = Date().timeIntervalSince(restStarted ?? Date()) > restLimit
            guard drawn || timedOut else { return 0 }
            rests.append((drawn, shown.filter { !$0.isPainted }.count, inPhase))
            cuts.append(contentsOf: Self.cut(rig).map { "rest \(rests.count - 1): \($0)" })
            phase += 1
            inPhase = 1
            return -25
        }
        await Self.rest(rig, seconds: 10)

        let moving = frames.filter(\.moving)
        // A frame that comes after the main thread stalled for longer than the settle time (`WebMarkdownPlaces.rest`)
        // follows a rest by the rule: the transcript stood still that long, and the heights held for it may go in.
        // Such stalls (a loaded host) are counted and reported, not judged as moving frames.
        let stalls = moving.filter { $0.intervalMs > ChatMathShim.rest * 1000 }
        let resizedMoving = moving.filter { $0.intervalMs <= ChatMathShim.rest * 1000 && ($0.resized > 0 || $0.bodiesResized > 0 || $0.jumped > 0) }
        let undrawnRests = rests.enumerated().filter { !$0.element.drawn }
        // Bodies that scrolled onto the screen while the transcript moved, and those of them that came in as their
        // TeX source (reported, not checked: the transcript makes a row's cell, and so its body, only as it comes on
        // screen, so no body is drawn ahead; it shows its text until it draws).
        let enteredMoving = moving.map(\.entered).reduce(0, +)
        let enteredAsTextMoving = moving.map(\.enteredAsText).reduce(0, +)
        let cpu = moving.map(\.cpuMs)
        let movingReveals = moving.compactMap(\.reveals).reduce(0, +)
        let allReveals = frames.compactMap(\.reveals).reduce(0, +)
        let paint = frames.compactMap(\.paintMs)
        let paintMoving = moving.compactMap(\.paintMs)
        Attachment.record(Self.tsv(frames), named: "chatmath-frames.tsv")
        func describe(_ f: Frame) -> String {
            "#\(f.index) cpu=\(String(format: "%.1f", f.cpuMs))ms resized=\(f.resized) bodiesResized=\(f.bodiesResized) jumped=\(f.jumped) text=\(f.text) drawn=\(f.drawn)"
        }
        let line = "CHATMATH frames=\(frames.count) moving=\(moving.count) rests=\(rests.count) undrawnRests=\(undrawnRests.count) "
            + "stalls=\(stalls.count) stallChanges=\(stalls.filter { $0.resized > 0 || $0.bodiesResized > 0 || $0.jumped > 0 }.map(\.index)) "
            + "resizedMoving=\(resizedMoving.count) rowsResizedMoving=\(resizedMoving.map(\.resized).reduce(0, +)) "
            + "bodiesResizedMoving=\(resizedMoving.map(\.bodiesResized).reduce(0, +)) jumpedMoving=\(resizedMoving.map(\.jumped).reduce(0, +)) "
            + "rowsResizedAll=\(frames.map(\.resized).reduce(0, +)) jumpedAll=\(frames.map(\.jumped).reduce(0, +)) "
            + "bodiesResizedAll=\(frames.map(\.bodiesResized).reduce(0, +)) "
            + "textFramesMoving=\(moving.filter { $0.text > 0 }.count) enteredMoving=\(enteredMoving) enteredAsTextMoving=\(enteredAsTextMoving) "
            + "movingCPU p50=\(String(format: "%.2f", Self.percentile(cpu, 0.5))) p99=\(String(format: "%.2f", Self.percentile(cpu, 0.99))) max=\(String(format: "%.2f", cpu.max() ?? 0)) "
            + "reveals=\(allReveals) movingReveals=\(movingReveals) "
            + "paintMs total=\(String(format: "%.3f", paint.reduce(0, +))) maxFrame=\(String(format: "%.3f", paint.max() ?? 0)) movingMaxFrame=\(String(format: "%.3f", paintMoving.max() ?? 0)) "
            + "\(ChatMathShim.paintSummary()) cuts=\(cuts.count) \(cuts.prefix(3))"
        print(line)
        Attachment.record(line, named: "chatmath.txt")
        #expect(moving.count >= burst * (pauses + 1) - 2, "the transcript moved in \(moving.count) frames, not \(burst * (pauses + 1))")
        #expect(rests.count == pauses, "\(rests.count) rests, not \(pauses)")
        #expect(enteredMoving > 20, "only \(enteredMoving) math bodies scrolled onto the screen")
        let undrawnList = undrawnRests.map { "rest \($0.offset): \($0.element.text) bodies as text" }.joined(separator: "; ")
        #expect(cuts.isEmpty, "math bodies past their row's end once the transcript rested: \(cuts.prefix(4))")
        #expect(undrawnRests.isEmpty, "math showed as its TeX source after the transcript rested \(restLimit) s: \(undrawnList)")
        let resizedList = resizedMoving.prefix(4).map(describe).joined(separator: "; ")
        #expect(resizedMoving.isEmpty, "\(resizedMoving.count) frames changed the height of a row or math body on screen, or moved rows on screen, while the transcript moved: \(resizedList)")
    }
}

/// Every core busy beside a run (`ChatMathScrollFrameTests.hogTwin`): a starved host, from inside the process.
final class ChatMathHog: @unchecked Sendable {
    private let running = Atomic<Bool>(true)

    init(threads: Int) {
        for _ in 0 ..< threads {
            let thread = Thread { [self] in
                var x: UInt64 = 1
                while running.load(ordering: .relaxed) { x = x &* 3 &+ 1 }
                withExtendedLifetime(x) {}
            }
            thread.qualityOfService = .userInteractive
            thread.start()
        }
    }

    func stop() { running.store(false, ordering: .relaxed) }
}
#endif
