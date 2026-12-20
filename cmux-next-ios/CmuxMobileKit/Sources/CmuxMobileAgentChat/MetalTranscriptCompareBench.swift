// DEBUG and Demo builds only: the Metal transcript measured the way the UIKit transcript's baseline was
// (`ChatScrollBench` on branch feat-cmux-next-metal-transcript-ios-baseline), so the two tables compare row by row.
#if DEBUG && os(iOS)
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import Darwin
import QuartzCore
import UIKit

/// `CMUX_METAL_TRANSCRIPT_COMPARE=mixed-1k,mixed-10k,mixed-100k,markdown-huge-10mb,markdown-huge,code-huge,diff-huge,stream`
/// runs, per fixture, the baseline's phases on the phone's Metal chat view:
/// - `open`: `setItems` to the end of the first frame's work (the baseline's `appearToRowsMs`, its TTFF less the push).
/// - `fling`: a constant 8000 pt/s up from the newest row for at most 45 s (or to the top), 1.5 s still, then back down.
/// - `stream` (on mixed-1k): the `stream` fixture appended to a new answer in 40-byte pieces, at 30 pieces a second and
///   as a firehose (pieces 1 ms apart, 40 KB/s), each 12 s following the newest row, then the reader two screens up for
///   12 s (`readShiftWorstPt`: how far the row under the reader moved without the reader scrolling).
/// Every display-link tick records its interval and the main thread's own CPU time since the previous tick
/// (`CLOCK_THREAD_CPUTIME_ID`, as the baseline). Each phase prints `METALCOMPARE {json}`; the run goes to
/// `Documents/metal-compare.json`. The appearance comes from `CMUX_METAL_TRANSCRIPT_APPEARANCE`.
final class MetalTranscriptCompareController: UIViewController {
    private let fixtures: [String]
    private var transcript: MetalTranscriptUIView?
    private var started = false
    private var results: [[String: Any]] = []

    init(fixtures: [String]) {
        self.fixtures = fixtures
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    static var outputURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("metal-compare.json")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        guard let transcript = MetalChatLook.makeView() else {
            NSLog("%@", "METALCOMPARE error no Metal device")
            return
        }
        self.transcript = transcript
        transcript.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(transcript)
        NSLayoutConstraint.activate([
            transcript.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            transcript.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            transcript.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            transcript.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard let transcript, !started else { return }
        started = true
        let appearance = traitCollection.userInterfaceStyle == .dark ? "dark" : "light"
        NSLog("%@", "METALCOMPARE start \(fixtures.joined(separator: ",")) appearance=\(appearance) "
            + "maxFPS=\(UIScreen.main.maximumFramesPerSecond) system=\(UIDevice.current.systemVersion)")
        try? FileManager.default.removeItem(at: Self.outputURL)
        Task { @MainActor in
            let run = CompareRun(host: transcript, appearance: appearance) { [weak self] result in
                self?.record(result)
            }
            for fixture in fixtures { await run.fixture(fixture) }
            NSLog("%@", "METALCOMPARE done \(Self.outputURL.path)")
        }
    }

    private func record(_ result: [String: Any]) {
        results.append(result)
        if let data = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]),
           let line = String(data: data, encoding: .utf8) {
            NSLog("%@", "METALCOMPARE \(line)")
        }
        if let data = try? JSONSerialization.data(withJSONObject: results, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: Self.outputURL)
        }
    }
}

/// Per-tick frame intervals and main-thread CPU, summarized as the baseline's table columns.
@MainActor
private final class TickStats {
    private var intervals: [Double] = []
    private var cpu: [Double] = []
    private var lastTime: CFTimeInterval?
    private var lastCpu = 0.0
    var refreshMs = 1000.0 / 60

    static func threadCpuMs() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e6 }

    func tick(_ link: CADisplayLink) {
        let now = Self.threadCpuMs()
        if let lastTime {
            intervals.append((link.timestamp - lastTime) * 1000)
            cpu.append(now - lastCpu)
        }
        refreshMs = (link.targetTimestamp - link.timestamp) * 1000
        lastTime = link.timestamp
        lastCpu = now
    }

    private static func percentile(_ values: [Double], _ p: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        return sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded()))]
    }

    private static func round(_ value: Double, _ places: Double = 2) -> Double {
        let scale = pow(10, places)
        return (value * scale).rounded() / scale
    }

    func summary() -> [String: Any] {
        let refresh = refreshMs
        let hitchMs = intervals.filter { $0 > refresh * 1.5 }.reduce(0) { $0 + ($1 - refresh) }
        let seconds = intervals.reduce(0, +) / 1000
        return [
            "frames": intervals.count,
            "p50": Self.round(Self.percentile(intervals, 0.5)),
            "p95": Self.round(Self.percentile(intervals, 0.95)),
            "p99": Self.round(Self.percentile(intervals, 0.99)),
            "max": Self.round(intervals.max() ?? 0),
            "over8ms": intervals.filter { $0 > 8.34 }.count,
            "over16ms": intervals.filter { $0 > 16.7 * 1.5 }.count,
            "hitchRatioMsPerS": Self.round(seconds > 0 ? hitchMs / seconds : 0),
            "refreshMs": Self.round(refresh, 3),
            "mainCpu": [
                "frames": cpu.count,
                "p50": Self.round(Self.percentile(cpu, 0.5)),
                "p95": Self.round(Self.percentile(cpu, 0.95)),
                "p99": Self.round(Self.percentile(cpu, 0.99)),
                "max": Self.round(cpu.max() ?? 0),
                "over8ms": cpu.filter { $0 > 8.33 }.count,
                "over16ms": cpu.filter { $0 > 16.67 }.count,
            ] as [String: Any],
        ]
    }
}

@MainActor
private final class CompareRun {
    private let host: MetalTranscriptUIView
    private let appearance: String
    private let record: ([String: Any]) -> Void

    init(host: MetalTranscriptUIView, appearance: String, record: @escaping ([String: Any]) -> Void) {
        self.host = host
        self.appearance = appearance
        self.record = record
    }

    private var device: String {
        #if targetEnvironment(simulator)
        "iPhone simulator (\(UIScreen.main.maximumFramesPerSecond) Hz)"
        #else
        "\(UIDevice.current.model) (\(UIScreen.main.maximumFramesPerSecond) Hz)"
        #endif
    }

    private func base(_ fixture: String, _ phase: String) -> [String: Any] {
        let document = host.surface.document
        return ["fixture": fixture, "phase": phase, "appearance": appearance, "engine": "metal", "device": device,
                "os": "iOS \(UIDevice.current.systemVersion)", "memMB": (transcriptFootprintMB() * 10).rounded() / 10,
                "items": document.items.count, "blocks": document.blockCount,
                "contentHeightPt": document.totalHeight.rounded()]
    }

    func fixture(_ name: String) async {
        let streaming = name == "stream"
        let (setName, size): (String, Int?) = switch name {
        case "stream": ("mixed-1k", nil)
        case "markdown-huge-10mb": ("markdown-huge", 10_000_000)
        default: (name, nil)
        }
        guard let set = TranscriptFixtures.Set(name: setName, size: size) else {
            NSLog("%@", "METALCOMPARE unknown fixture \(name)")
            return
        }
        let label = streaming ? "stream-on-mixed-1k" : name
        NSLog("%@", "METALCOMPARE fixture \(label)")
        let items = TranscriptFixtures.items(set)
        await open(label, items: items)
        if streaming {
            // Enough text that the firehose (40 KB/s for 24 s) does not run out.
            let text = TranscriptFixtures.items(.stream(bytes: 1_000_000))[0].text
            await stream(label, rate: "30 cps", text: text, bytesPerSecond: nil)
            await stream(label, rate: "firehose", text: text, bytesPerSecond: 40_000)
        } else {
            await fling(label)
        }
        host.setItems([])
        await frames(3)
    }

    private func frames(_ count: Int) async {
        var remaining = count
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            host.onTick = { [weak self] _ in
                remaining -= 1
                if remaining <= 0 {
                    self?.host.onTick = nil
                    continuation.resume()
                }
            }
        }
    }

    /// Runs `step(seconds since start)` on every tick, recording the tick, until it returns false.
    private func drive(_ stats: TickStats, _ step: @escaping (Double) -> Bool) async {
        var start: CFTimeInterval?
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            host.onTick = { [weak self] link in
                stats.tick(link)
                if start == nil { start = link.timestamp }
                if !step(link.timestamp - (start ?? link.timestamp)) {
                    self?.host.onTick = nil
                    continuation.resume()
                }
            }
        }
    }

    private func open(_ fixture: String, items: [TranscriptItem]) async {
        await frames(2)
        let started = CACurrentMediaTime()
        host.setItems(items)
        host.scrollToBottom()
        await frames(1)
        // The tick after setItems drew the newest rows; the next tick starts after that frame's work.
        await frames(1)
        let ttff = (CACurrentMediaTime() - started) * 1000
        await frames(30)
        var result = base(fixture, "open")
        result["ttffMs"] = (ttff * 10).rounded() / 10
        result["notes"] = "ttffMs: setItems (scan, estimates) to the end of the first frame with the newest rows; "
            + "compare with the baseline's appearToRowsMs (its TTFF less the navigation push)"
        record(result)
    }

    private func fling(_ fixture: String) async {
        let viewport = host.surface.viewport
        let speed = 8000.0
        let distance = min(viewport.maxOffset, speed * 45)
        let leg = distance / speed
        let bottom = viewport.maxOffset
        let stats = TickStats()
        host.surface.stats.begin()
        await drive(stats) { [weak self] t in
            guard let self else { return false }
            if t <= leg {
                self.host.benchSetOffset(bottom - speed * t)
            } else if t <= leg + 1.5 {
                self.host.benchSetOffset(bottom - distance)
            } else if t <= 2 * leg + 1.5 {
                self.host.benchSetOffset(bottom - distance + speed * (t - leg - 1.5))
            } else {
                self.host.benchSetOffset(bottom)
                return false
            }
            return true
        }
        let presented = host.surface.stats.end(refreshInterval: host.refreshInterval)
        var result = base(fixture, "fling")
        result.merge(stats.summary()) { $1 }
        result["blankFrames"] = presented.blankFrames
        result["traveledPt"] = (distance * 2).rounded()
        result["reachedEdge"] = [distance >= bottom - 0.5, true]
        result["readShiftWorstPt"] = 0
        result["notes"] = "constant 8000 pt/s up from the newest row for at most 45 s (or to the first turn), 1.5 s still, "
            + "then down; frame intervals are display-link intervals; mainCpu is the main thread's CPU time per tick"
        record(result)
    }

    private func stream(_ fixture: String, rate: String, text: [UInt8], bytesPerSecond: Double?) async {
        host.surface.append([TranscriptItem(id: "compare-stream-\(rate)", role: .assistant, kind: .text, text: [])])
        host.scrollToBottom()
        await frames(3)
        var cursor = 0
        var lastPiece = -1.0
        var owed = 0.0
        let piece = 40
        let feed: (Double, Double) -> Void = { [weak self] t, dt in
            guard let self, cursor < text.count else { return }
            var take = 0
            if let bytesPerSecond {
                owed += bytesPerSecond * dt
                take = Int(owed / Double(piece)) * piece
                owed -= Double(take)
            } else if t - lastPiece >= 1.0 / 30 {
                take = piece
                lastPiece = t
            }
            guard take > 0 else { return }
            let end = min(text.count, cursor + take)
            self.host.appendText(Array(text[cursor..<end]))
            cursor = end
        }
        // Following the newest row.
        let following = TickStats()
        var last = 0.0
        await drive(following) { t in
            guard t < 12 else { return false }
            feed(t, t - last)
            last = t
            return true
        }
        var result = base(fixture, "stream-\(rate == "30 cps" ? "30cps" : rate)")
        result.merge(following.summary()) { $1 }
        result["readShiftWorstPt"] = 0
        result["notes"] = "\(cursor) bytes streamed in 40-byte pieces, following the newest row"
        record(result)

        // The reader two screens up, still streaming.
        let viewport = host.surface.viewport
        host.benchSetOffset(max(0, viewport.maxOffset - viewport.height * 2))
        await frames(3)
        let document = host.surface.document
        let anchor = viewport.anchorBlock
        let anchorY = document.top(of: anchor) - viewport.offset
        var shift = 0.0
        let reading = TickStats()
        let readStart = cursor
        last = 0
        lastPiece = -1
        await drive(reading) { t in
            guard t < 12 else { return false }
            feed(t, t - last)
            last = t
            shift = max(shift, abs(document.top(of: anchor) - viewport.offset - anchorY))
            return true
        }
        var readResult = base(fixture, "stream-reading (\(rate))")
        readResult.merge(reading.summary()) { $1 }
        readResult["readShiftWorstPt"] = (shift * 10).rounded() / 10
        readResult["notes"] = "\(cursor - readStart) bytes streamed with the reader two screens up"
        record(readResult)
    }
}
#endif
