import AppKit
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import CmuxNextCompat
import Foundation
import Testing

#if DEBUG || CMUX_BENCH_HOOKS
/// What a post of the page's rows costs the app in a long chat: reading it off the main thread
/// (``AgentPaneMetalPageFeed``), then the main thread's share, the change and the frame laid out after it
/// (``AgentPaneMetalPageRows/take(_:)``, `TranscriptViewport.frame`). The budget is 2 ms of the main thread a streamed
/// chunk, a quarter of a 120 Hz frame.
///
///     cmux-ci run --class exclusive --script scripts/measure/swift-test-bench.sh --ref SHA \
///       --arg Packages/macOS/CmuxNext --arg AgentPaneMetalPageRowsBench --arg config=release \
///       --arg enable=CMUX_METAL_ROWS_BENCH --artifact artifacts/swift-test-bench/output.txt
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["CMUX_METAL_ROWS_BENCH"] == "1"))
@MainActor
struct AgentPaneMetalPageRowsBench {
    /// The feed's changes, taken by the bench instead of the main queue.
    private nonisolated final class Updates: Sendable {
        private let held = Mutex<[AgentPaneMetalPageFeed.Update]>([])
        func add(_ update: AgentPaneMetalPageFeed.Update) { held.withLock { $0.append(update) } }
        func take() -> [AgentPaneMetalPageFeed.Update] { held.withLock { list in defer { list = [] }; return list } }
    }

    static let prose = """
    The north beds drain well, so the beans go there; the pond side stays wet until **June** and takes the irises.

    - Water the ferns before noon.
    - Leave the `gate` open for the hedgehogs.

    """

    /// A chat of `count` rows whose last turn streams: turns of a prompt, a line, six calls, a reply and its buttons.
    static func rows(_ count: Int) -> [[String: Any]] {
        var out: [[String: Any]] = []
        var turn = 0
        while out.count < count - 4 {
            turn += 1
            out.append(["id": "user-\(turn)", "v": 0, "k": "prompt", "text": "What about bed \(turn)?"])
            out.append(["id": "worked-\(turn)", "v": 0, "k": "head", "label": "Worked for \(turn % 50)s", "toggle": "toggle", "open": true])
            for call in 0..<6 {
                out.append(["id": "row:\(turn)-\(call)", "v": 0, "k": "line", "icon": "tool.shell", "label": "Ran sort bed-\(call).txt", "toggle": "toggle"])
            }
            out.append(["id": "assistant-\(turn)", "v": 0, "k": "text", "text": prose])
            out.append(["id": "footer-\(turn)", "v": 0, "k": "footer", "buttons": [["id": "copy", "icon": "action.copy", "label": "Copy"]]])
        }
        out.append(["id": "user-last", "v": 0, "k": "prompt", "text": "And the last one?"])
        out.append(["id": "reply", "v": 0, "k": "text", "text": "It starts"])
        out.append(["id": "live", "v": 0, "k": "live", "label": "Thinking", "state": "running"])
        out.append(["id": "end", "v": 0, "k": "end"])
        return out
    }

    static func ms(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    static func report(_ what: String, rows: Int, feed: [Double], main: [Double]) {
        func at(_ samples: [Double], _ part: Double) -> Double {
            let sorted = samples.sorted()
            return sorted[min(sorted.count - 1, Int(Double(sorted.count) * part))]
        }
        print(String(format: "METAL-ROWS rows=%d op=%@ n=%d feed_p50=%.3f feed_p95=%.3f main_p50=%.3f main_p95=%.3f main_max=%.3f over2ms=%d",
                     rows, what, main.count, at(feed, 0.5), at(feed, 0.95), at(main, 0.5), at(main, 0.95), main.max() ?? 0,
                     main.count { $0 > 2 }))
    }

    @Test(arguments: [1_000, 10_000])
    func whatAPostCostsTheMainThread(count: Int) async throws {
        let chat = try AgentPaneMetalPageReplay("stopped", size: NSSize(width: 1_600, height: 1_000))
        let viewport = chat.side.view.surface.viewport, updates = Updates()
        let feed = AgentPaneMetalPageFeed(snapshots: AgentPaneMetalRowSnapshots()) { updates.add($0) }
        var next = 0, size = 0

        /// Sends `ops` and times both halves.
        func post(_ ops: [[String: Any]], part: Bool = false) async throws -> (feed: Double, main: Double) {
            var batch: [String: Any] = ["s": chat.session, "g": 7, "n": next, "count": size, "ops": ops]
            if part { batch["part"] = true }
            next += 1
            let text = try AgentPaneMetalStreamReplay.frame(batch)
            let clock = ContinuousClock(), began = clock.now
            let lost = await feed.take(text, keeps: true)
            let read = clock.now
            #expect(!lost)
            for update in updates.take() { chat.side.rows.take(update) }
            _ = viewport.frame()
            return (Self.ms(read - began), Self.ms(clock.now - read))
        }

        /// Runs `ops` for `runs` posts, a main-queue turn apart as the page's are, and prints what they cost.
        func run(_ what: String, _ runs: Int, _ ops: (Int) -> [[String: Any]]) async throws {
            var feeds: [Double] = [], mains: [Double] = []
            for at in 0..<runs {
                let cost = try await post(ops(at))
                feeds.append(cost.feed)
                mains.append(cost.main)
                await chat.drawn()
            }
            Self.report(what, rows: size, feed: feeds, main: mains)
        }

        // The list itself, in the page's own slices.
        let rows = Self.rows(count)
        size = rows.count
        var first: (feed: Double, main: Double) = (0, 0)
        for at in stride(from: 0, to: rows.count, by: 120) {
            let slice = Array(rows[at..<min(at + 120, rows.count)])
            first = try await post([["op": "splice", "at": at, "remove": 0, "rows": slice]], part: at + 120 < rows.count)
        }
        Self.report("whole-list", rows: size, feed: [first.feed], main: [first.main])
        viewport.scrollToBottom()

        let reply = size - 3
        let words = [" and then the", " beans go in,", " two by two.\n\n", " **Water** them", " with the `can`"]
        try await run("text", 600) { at in [["op": "text", "at": reply, "id": "reply", "add": words[at % words.count]]] }
        try await run("live-line", 200) { at in
            [["op": "splice", "at": reply + 1, "remove": 1, "rows": [["id": "live", "v": at + 1, "k": "live", "label": "Reading bed \(at)", "state": "running"]]]]
        }
        // A finished call goes into the turn over the live line, then folds away again.
        try await run("call-in-and-out", 200) { at in
            let call: [String: Any] = ["id": "row:new-\(at)", "v": 0, "k": "line", "icon": "tool.shell", "label": "Ran sort new.txt"]
            return [["op": "splice", "at": reply + 1, "remove": 0, "rows": [call]], ["op": "splice", "at": reply + 1, "remove": 1, "rows": [Any]()]]
        }
        // A turn half way up the chat closes and opens: its six calls go and come back.
        let middle = size / 20 * 10 + 2
        try await run("fold-in-the-middle", 60) { _ in
            [["op": "splice", "at": middle, "remove": 6, "rows": [Any]()],
             ["op": "splice", "at": middle, "remove": 0, "rows": Array(rows[middle..<(middle + 6)])]]
        }
        #expect(chat.document.items.count == size)
    }
}
#endif
