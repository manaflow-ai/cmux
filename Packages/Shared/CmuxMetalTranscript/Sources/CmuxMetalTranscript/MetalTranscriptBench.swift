import CmuxMetalTranscriptCore
import Foundation
import QuartzCore

/// What the bench needs from a host view (the Mac's NSView, the phone's UIView).
public protocol TranscriptBenchHost: AnyObject {
    var surface: TranscriptSurface { get }
    var refreshInterval: CFTimeInterval { get }
    var onTick: ((CADisplayLink) -> Void)? { get set }
    func setItems(_ items: [TranscriptItem])
    func appendText(_ text: [UInt8])
    func scrollToBottom()
    /// Moves the transcript as a reader's scroll would (the phone moves its scroll view, so UIKit's path runs).
    func benchSetOffset(_ offset: Double)
}

#if os(macOS)
extension MetalTranscriptNSView: TranscriptBenchHost {
    public func benchSetOffset(_ offset: Double) {
        surface.setOffset(offset, byReader: true)
        setNeedsRedraw()
    }
}
#elseif os(iOS)
extension MetalTranscriptUIView: TranscriptBenchHost {
    public func benchSetOffset(_ offset: Double) {
        scrollView.contentOffset.y = CGFloat(offset)
    }
}
#endif

/// The Metal transcript's bench: the same fixtures and phases as the old views' benches (open, fling top to bottom
/// and back, streaming at 30 chunks a second, a firehose, and a reader scrolled up while the answer streams), with
/// the same numbers (presented frame intervals, missed frames, hitch ratio, time to first frame, footprint).
///
/// `CMUX_METAL_TRANSCRIPT_BENCH=mixed-1k,mixed-10k,mixed-100k,markdown-huge,diff-huge,code-huge` starts it from the
/// debug screen; each phase prints one `METALBENCH {json}` line, and the whole run goes to `outputURL`.
@MainActor
public final class MetalTranscriptBench {
    public struct Result: Codable, Sendable {
        public var fixture: String
        public var phase: String
        public var engine = "metal"
        public var platform: String
        public var ttffMs: Double?
        public var scanMs: Double?
        public var memMB: Double
        public var anchorDriftPt: Double?
        public var items: Int
        public var blocks: Int
        public var documentHeight: Double
        public var frames: FrameStats.Summary?
        public var notes: String?
    }

    public struct Options: Sendable {
        /// The old views' fling (baseline-mac.md): a constant 24,000 pt/s, up for at most 15 s, then back down.
        public var flingSpeed: Double = 24_000
        public var maxFlingSeconds: Double = 15
        /// The old views' streams (baseline-mac.md): 30 chunks/s of 40 B for 10 s; a firehose of 2 KB a frame
        /// (the baseline's 2 KB every 8 ms) for 5 s, about 1.2 MB.
        public var streamSeconds: Double = 10
        public var firehoseSeconds: Double = 5
        public var firehoseBytesPerFrame = 2048
        public var chunkBytes = 40
        public var markdownHugeBytes = 100_000_000
        public init() {}
    }

    private let host: TranscriptBenchHost
    private let options: Options
    private(set) public var results: [Result] = []
    public var log: (String) -> Void = { print($0) }

    public init(host: TranscriptBenchHost, options: Options = Options()) {
        self.host = host
        self.options = options
    }

    public static var platform: String {
        #if os(macOS)
        return "macOS"
        #else
        return "iOS"
        #endif
    }

    public func run(fixtures: [String]) async -> [Result] {
        // Enough text for a 5 s firehose at 120 Hz (2 KB a frame: 1.23 MB), so no stream runs dry.
        let stream = TranscriptFixtures.items(.stream(bytes: 1_400_000))[0].text
        for name in fixtures {
            let size = name == "markdown-huge" ? options.markdownHugeBytes : nil
            guard let set = TranscriptFixtures.Set(name: name, size: size) else {
                log("METALBENCH unknown fixture \(name)")
                continue
            }
            let generated = CACurrentMediaTime()
            let items = TranscriptFixtures.items(set)
            let generateMs = (CACurrentMediaTime() - generated) * 1000
            await open(name, items: items, generateMs: generateMs)
            await fling(name)
            await streamPhase(name, phase: "stream-30cps", text: stream, bytesPerTick: nil, reading: false)
            await streamPhase(name, phase: "stream-firehose", text: stream, bytesPerTick: options.firehoseBytesPerFrame,
                              reading: false)
            await streamPhase(name, phase: "stream-reading", text: stream, bytesPerTick: options.firehoseBytesPerFrame,
                              reading: true)
            host.setItems([])
            await nextFrames(3)
        }
        log("METALBENCH done")
        return results
    }

    private func record(_ result: Result) {
        results.append(result)
        if let data = try? JSONEncoder().encode(result), let line = String(data: data, encoding: .utf8) {
            log("METALBENCH \(line)")
        }
    }

    private func base(_ fixture: String, _ phase: String) -> Result {
        let document = host.surface.document
        return Result(fixture: fixture, phase: phase, platform: Self.platform, memMB: transcriptFootprintMB(),
                      items: document.items.count, blocks: document.blockCount, documentHeight: document.totalHeight)
    }

    /// Waits for `count` display-link ticks.
    private func nextFrames(_ count: Int) async {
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

    /// Runs `step` on every tick (with seconds since start) until it returns false.
    private func drive(_ step: @escaping (Double) -> Bool) async {
        var start: CFTimeInterval?
        host.surface.inMotion = true
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            host.onTick = { [weak self] link in
                let now = link.timestamp
                if start == nil { start = now }
                if !step(now - (start ?? now)) {
                    self?.host.onTick = nil
                    continuation.resume()
                }
            }
        }
        host.surface.inMotion = false
    }

    private func open(_ fixture: String, items: [TranscriptItem], generateMs: Double) async {
        await nextFrames(2)
        let stats = host.surface.stats
        stats.begin()
        let started = CACurrentMediaTime()
        host.setItems(items)
        let scanMs = host.surface.document.stats.scanMs
        // The first tick after setItems draws the newest rows.
        await nextFrames(1)
        let ttff = (CACurrentMediaTime() - started) * 1000
        // Frames for 1.5 s after the first, as the baseline counts them; every tick draws (the background is still
        // laying out the screens around the viewport).
        await drive { t in t < 1.5 }
        var result = base(fixture, "open")
        result.frames = stats.end(refreshInterval: host.refreshInterval)
        result.ttffMs = ttff
        result.scanMs = scanMs
        result.notes = "fixture generation \(Int(generateMs)) ms not counted; ttff = setItems (scan + estimates) "
            + "to the end of the first frame's CPU work; frames: 1.5 s after it"
        record(result)
    }

    private func fling(_ fixture: String) async {
        let viewport = host.surface.viewport
        let stats = host.surface.stats
        stats.begin()
        let speed = options.flingSpeed
        let limit = options.maxFlingSeconds
        // Bottom to top at a constant `speed` for at most `limit` seconds (or to the top), then back down.
        let distance = min(viewport.maxOffset, speed * limit)
        let rate = speed
        let leg = distance / rate
        let bottom = viewport.maxOffset
        await drive { [weak self] t in
            guard let self else { return false }
            if t <= leg {
                self.host.benchSetOffset(bottom - rate * t)
                return true
            }
            if t <= 2 * leg {
                self.host.benchSetOffset(bottom - distance + rate * (t - leg))
                return true
            }
            return false
        }
        await nextFrames(3)
        var result = base(fixture, "fling")
        result.frames = stats.end(refreshInterval: host.refreshInterval)
        result.notes = "\(Int(rate)) pt/s over \(Int(distance)) pt each way"
        record(result)
    }

    private func streamPhase(_ fixture: String, phase: String, text: [UInt8], bytesPerTick: Int?, reading: Bool) async {
        // Each stream phase starts a new answer, like a new turn.
        host.surface.append([TranscriptItem(id: "stream-\(phase)", role: .assistant, kind: .text, text: [])])
        host.scrollToBottom()
        await nextFrames(3)
        let viewport = host.surface.viewport
        let document = host.surface.document
        var anchorDrift = 0.0
        var anchorIndex = 0
        var anchorScreenY = 0.0
        if reading {
            // A reader one and a half screens up from the bottom, reading.
            host.benchSetOffset(max(0, viewport.maxOffset - viewport.height * 1.5))
            await nextFrames(3)
            anchorIndex = viewport.anchorBlock
            anchorScreenY = document.top(of: anchorIndex) - viewport.offset
        }
        let stats = host.surface.stats
        stats.begin()
        var cursor = 0
        var lastChunk = -1.0
        let seconds = bytesPerTick == nil ? options.streamSeconds : options.firehoseSeconds
        let chunk = options.chunkBytes
        await drive { [weak self] t in
            guard let self, t < seconds, cursor < text.count else { return false }
            var take = 0
            if let bytesPerTick {
                take = bytesPerTick
            } else if t - lastChunk >= 1.0 / 30 {
                take = chunk
                lastChunk = t
            }
            if take > 0 {
                let end = min(text.count, cursor + take)
                self.host.appendText(Array(text[cursor..<end]))
                cursor = end
            }
            if reading {
                let y = document.top(of: anchorIndex) - viewport.offset
                anchorDrift = max(anchorDrift, abs(y - anchorScreenY))
            }
            return true
        }
        await nextFrames(3)
        var result = base(fixture, phase)
        result.frames = stats.end(refreshInterval: host.refreshInterval)
        result.notes = "\(cursor) bytes streamed" + (reading ? "; reader 1.5 screens up" : "; following the bottom")
        if reading { result.anchorDriftPt = anchorDrift }
        record(result)
    }

    public static func write(_ results: [Result], to url: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(results) { try? data.write(to: url) }
    }
}
