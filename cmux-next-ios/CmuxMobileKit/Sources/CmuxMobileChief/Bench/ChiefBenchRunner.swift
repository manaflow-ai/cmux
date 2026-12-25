#if os(iOS) && DEBUG
import CmuxConversationCore
import CmuxConversationUI
import Foundation
import QuartzCore
import UIKit

/// Runs the conversation bench inside the app (`cmux-next-ios/verify/chief-bench.md`): the UI
/// test `ChiefBenchUITests` appends one JSON command per line to `<channel>.cmd` and posts a
/// Darwin notification; the runner does each in order (opens Chief, starts streams and bursts on
/// the bench Chief, scrolls, opens and closes measured phases), writes `<channel>.state` after
/// each, and on `finish` writes every phase to `<channel>.json`. Real touches (flings, the
/// keyboard) stay the test's; the runner only records around them.
///
/// On with `CMUX_MOBILE_CHIEF_BENCH_CHANNEL=/tmp/<name>` beside `CMUX_MOBILE_CHIEF_BENCH`
/// (``ChiefBenchConfig``) and `-cmux-mobile-demo chief-bench`.
@MainActor
public final class ChiefBenchRunner {
    public static let shared = ChiefBenchRunner()
    public static let channelKey = "CMUX_MOBILE_CHIEF_BENCH_CHANNEL"
    public static let notification = "dev.cmux.mobile.chief-bench.command"

    private let recorder = ChiefBenchRecorder()
    private var channel: String?
    private var consumed = 0
    private var phases: [ChiefBenchPhase] = []
    private var running: [Task<Void, Never>] = []
    private var working = false
    private var openChief: (@MainActor () -> Void)?
    private var closeChief: (@MainActor () -> Void)?

    private var backend: ChiefBenchBackend? { ChiefSession.shared.backend as? ChiefBenchBackend }
    private var controller: ConversationViewController? { ChiefDemoHook.shared.controller }

    /// Starts listening (once). `open` shows the Chief conversation (its tab), `close` leaves it
    /// for another tab.
    public func start(open: @escaping @MainActor () -> Void, close: @escaping @MainActor () -> Void) {
        guard channel == nil, let path = ProcessInfo.processInfo.environment[Self.channelKey], !path.isEmpty else { return }
        channel = path
        openChief = open
        closeChief = close
        recorder.kept = { ChiefSession.transcripts.heldMessageCount }
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), nil, { _, _, _, _, _ in
            Task { @MainActor in ChiefBenchRunner.shared.pump() }
        }, Self.notification as CFString, nil, .deliverImmediately)
        writeState(ack: 0)
        pump()
    }

    /// Runs every command not yet run, in order.
    private func pump() {
        guard !working, channel != nil else { return }
        working = true
        Task {
            while let command = nextCommand() {
                await run(command)
                writeState(ack: command["id"] as? Int ?? consumed, head: await backend?.head())
            }
            working = false
        }
    }

    private func nextCommand() -> [String: Any]? {
        guard let channel, let text = try? String(contentsOfFile: channel + ".cmd", encoding: .utf8) else { return nil }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        guard consumed < lines.count else { return nil }
        let line = lines[consumed]
        consumed += 1
        return (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] ?? [:]
    }

    private func run(_ command: [String: Any]) async {
        func int(_ key: String, _ fallback: Int) -> Int { command[key] as? Int ?? fallback }
        func flag(_ key: String) -> Bool { command[key] as? Bool ?? false }
        switch command["op"] as? String ?? "" {
        case "begin":
            // What changed the scroll indicator before the phase is not the phase's.
            _ = controller?.benchKnobTakeEvents()
            recorder.begin(command["name"] as? String ?? "phase", still: flag("still"), traced: flag("trace"))
        case "end":
            await drain()
            guard var phase = recorder.end() else { return }
            // Behind: only when the window ends at the conversation's newest message. A reader far
            // up in history holds an older stretch on purpose (the newest side left memory).
            if controller?.benchIsAtNewest != false, let head = await backend?.head(), let newest = phase.newestSeqEnd {
                phase.behindAtEnd = max(0, head - newest)
            }
            phases.append(phase)
            if let channel, !recorder.stacks.isEmpty {
                try? recorder.stacks.write(toFile: "\(channel).\(phase.name).stacks.txt", atomically: true, encoding: .utf8)
            }
            if let channel, !recorder.trace.isEmpty {
                try? recorder.trace.joined(separator: "\n").write(toFile: "\(channel).\(phase.name).trace.jsonl", atomically: true, encoding: .utf8)
            }
        case "open":
            recorder.openRequestedAt = CACurrentMediaTime()
            openChief?()
        case "close":
            closeChief?()
        case "stream":
            guard let backend else { return }
            let runs = int("runs", 1), words = int("words", 300), rate = int("wps", 300)
            let task = Task { await backend.stream(runs: runs, words: words, wordsPerSecond: rate) }
            if flag("wait") { await task.value } else { running.append(task) }
        case "burst":
            guard let backend else { return }
            let count = int("count", 50), times = int("times", 1), gap = int("gapMs", 100)
            let task = Task {
                for index in 0..<times {
                    await backend.burst(count)
                    if index + 1 < times { try? await Task.sleep(for: .milliseconds(gap)) }
                }
            }
            if flag("wait") { await task.value } else { running.append(task) }
        case "drain":
            await drain()
        case "scroll":
            // A scripted reader: `screens` viewports at a time (negative: older), `times` times.
            let screens = command["screens"] as? Double ?? -1, animated = flag("animated")
            for _ in 0..<int("times", 1) {
                recorder.scriptedScrollUntil = CACurrentMediaTime() + (animated ? 0.7 : 0.05)
                controller?.benchScroll(byScreens: screens, animated: animated)
                try? await Task.sleep(for: .milliseconds(int("gapMs", animated ? 700 : 30)))
            }
        case "deep":
            await deep(pages: int("pages", 20), newer: flag("newer"))
        case "toptaps":
            // Taps on the status bar as fast as a thumb makes them (`benchStatusBarTap`): `count` taps `gapMs` apart,
            // each on its own turn of the main queue; `gapMs` 0 makes them all in one turn.
            let count = int("count", 10), gap = int("gapMs", 60)
            for index in 0..<count {
                controller?.benchStatusBarTap()
                if gap > 0, index + 1 < count { try? await Task.sleep(for: .milliseconds(gap)) }
            }
        case "bottom":
            // The newest message at once, as a send brings the reader there.
            recorder.scriptedScrollUntil = CACurrentMediaTime() + 0.1
            controller?.benchJumpToNewest()
        case "type":
            // Typed in the app, a key at a time: XCTest's own typing snapshots the app between
            // keys, on the main thread the phase measures.
            guard let field = ChiefDemoHook.shared.container?.composerTextView else { return }
            for character in command["text"] as? String ?? "" {
                field.insertText(String(character))
                try? await Task.sleep(for: .milliseconds(int("keyMs", 40)))
            }
        case "clear":
            guard let field = ChiefDemoHook.shared.container?.composerTextView else { return }
            field.text = ""
            field.delegate?.textViewDidChange?(field)
        case "focus":
            // The composer takes the keyboard as a tap on it does. A tap from XCTest snapshots
            // the app first, on the main thread the phase measures (a quarter of the busy time
            // of a keyboard coming up, by the stack samples).
            ChiefDemoHook.shared.container?.composerTextView?.becomeFirstResponder()
        case "endEditing":
            controller?.view.endEditing(true)
        case "knob":
            // Whose scroll indicator shows (`mode`: app, system) and which way of placing it is
            // drawn (`kind`), for a recording of each.
            controller?.benchKnobUse(mode: command["mode"] as? String, kind: command["kind"] as? String, stay: flag("stay"))
        case "flash":
            controller?.benchKnobFlash()
        case "seek":
            // The indicator dragged to `place` of the conversation, held there until the rows
            // reach it (pages land on the way) or `tries` run out.
            let place = CGFloat(command["place"] as? Double ?? 0)
            for _ in 0..<int("tries", 400) {
                guard let controller, controller.benchKnobSeek(place) else { break }
                try? await Task.sleep(for: .milliseconds(30))
            }
        case "wait":
            try? await Task.sleep(for: .milliseconds(int("ms", 500)))
        case "finish":
            await drain()
            writeResult()
        default:
            break
        }
    }

    private func drain() async {
        let tasks = running
        running = []
        for task in tasks { await task.value }
    }

    /// Reads `pages` pages into history as fast as they land: to the loaded window's edge, wait
    /// until the transcript shows the page, again. `newer`: back toward the newest message the
    /// same way. Ends early at the conversation's first or newest message.
    private func deep(pages: Int, newer: Bool) async {
        for _ in 0..<pages {
            guard let controller else { return }
            let before = controller.benchFrame()
            if newer ? controller.benchIsAtNewest && before.gapToBottom < 1 : before.rowsOldestSeq == 1 { return }
            // The page is in the store before its measured rows are applied, and a scroll made
            // while they are measured asks for nothing: scroll to the edge until the rows move.
            let deadline = CACurrentMediaTime() + 3
            var moved = false
            while !moved, CACurrentMediaTime() < deadline {
                recorder.scriptedScrollUntil = CACurrentMediaTime() + 0.05
                controller.benchScroll(byScreens: newer ? 1_000_000 : -1_000_000, animated: false)
                try? await Task.sleep(for: .milliseconds(16))
                let now = controller.benchFrame()
                moved = newer ? now.rowsNewestSeq != before.rowsNewestSeq : now.rowsOldestSeq != before.rowsOldestSeq
                if newer, controller.benchIsAtNewest, now.gapToBottom < 1 { break }
            }
            if !moved { return }
        }
    }

    /// `head`: the number of the bench Chief's newest message.
    private func writeState(ack: Int, head: Int? = nil) {
        guard let channel else { return }
        let frame = controller?.benchFrame()
        var state: [String: Any] = ["ack": ack, "phases": phases.count, "recording": recorder.isRecording,
                                    "footprintMB": ChiefBenchRecorder.footprintMB()]
        if let frame {
            state["messages"] = frame.messageCount
            state["rows"] = frame.rows.count
            state["pinned"] = frame.isPinnedToBottom
            state["positioned"] = frame.hasPositioned
            if let oldest = frame.oldestSeq { state["oldest"] = oldest }
            if let newest = frame.newestSeq { state["newest"] = newest }
            // Where the reader is in what is loaded, and the oldest message the rows show (a
            // landed page is in the store before its measured rows are on screen).
            state["topGap"] = Double(frame.topGap)
            state["viewport"] = Double(frame.viewportHeight)
            if let rowsOldest = frame.rowsOldestSeq { state["rowsOldest"] = rowsOldest }
        }
        if let controller {
            state["atNewest"] = controller.benchIsAtNewest
            // The header's bottom edge on screen, and the room the transcript keeps under it for a
            // host's pinned row (Chief's bar): none while no bar shows.
            state["headerBottom"] = Double(controller.view.convert(CGPoint(x: 0, y: controller.headerMaxY), to: nil).y)
            state["headerRoom"] = Double(controller.headerAccessoryRoom)
            // The scroll indicator: each way's bar on its track, the bar the app draws and the
            // one UIKit draws on screen, and the stretch of the conversation reached.
            var knob: [String: [Double]] = [:]
            for reading in controller.benchKnobReadings() { knob[reading.kind] = [Double(reading.top), Double(reading.length)] }
            state["knob"] = knob
            let bars = controller.benchKnobBars()
            func rect(_ rect: CGRect, _ alpha: CGFloat) -> [Double] {
                [Double(rect.minX), Double(rect.minY), Double(rect.width), Double(rect.height), Double(alpha)]
            }
            if let own = bars.own { state["knobOwn"] = rect(own, bars.ownAlpha) }
            if let system = bars.system { state["knobSystem"] = rect(system, bars.systemAlpha) }
            if let track = controller.benchKnobTrack() { state["knobTrack"] = [Double(track.top), Double(track.length)] }
            state["knobScroll"] = controller.benchKnobScroll.map { Double($0) }
            if let known = controller.benchKnobKnown {
                state["knownOldest"] = known.oldest
                state["knownNewest"] = known.newest
                state["knobAll"] = Double(known.all)
            }
        }
        if let head { state["head"] = head }
        guard let data = try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]) else { return }
        try? data.write(to: URL(fileURLWithPath: channel + ".state"), options: .atomic)
    }

    private struct Result: Encodable {
        var schema = 2
        var config: [String: Int]
        var device: [String: String]
        var limits: [String: Int]
        var phases: [ChiefBenchPhase]
    }

    private func writeResult() {
        guard let channel else { return }
        let config = backend?.config ?? ChiefBenchConfig()
        let screen = controller?.view.window?.screen
        let result = Result(
            config: ["history": config.history, "seed": Int(config.seed), "pageDelayMs": config.pageDelayMs, "fresh": config.fresh ? 1 : 0],
            device: [
                "model": ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? UIDevice.current.model,
                "system": "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)",
                "scale": String(format: "%.0f", Double(screen?.scale ?? 0)),
                "maxFPS": "\(screen?.maximumFramesPerSecond ?? 0)",
                "simulator": ProcessInfo.processInfo.environment["SIMULATOR_UDID"] == nil ? "no" : "yes",
            ],
            limits: ChiefBenchRunner.limits,
            phases: phases
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(result) else { return }
        try? data.write(to: URL(fileURLWithPath: channel + ".json"), options: .atomic)
    }

    /// The caps the conversation promises, written beside the numbers so the summary can hold
    /// the run to them.
    static var limits: [String: Int] {
        // The window: its trim threshold, plus the page that lands before the trim that follows it
        // (and the same again for a page already on its way), plus the newest messages kept aside,
        // which join the page that reaches them. The kept-history copies: the window,
        // the newest messages kept beside it, the batch the cache lets go at a time, and the
        // snapshot a relaunch shows.
        let page = ChiefSession.shared.store.pageSize
        return [
            "windowTrimThreshold": ConversationStore.windowTrimThreshold,
            "windowKeepCount": ConversationStore.windowKeepCount,
            "windowCap": ConversationStore.windowTrimThreshold,
            "windowSlack": 2 * page + 2 * ConversationStore.newestKeptCount,
            "keptCap": ConversationStore.windowTrimThreshold + 2 * page + 4 * ConversationStore.newestKeptCount
                + ConversationTranscriptCache.writtenSlack + ConversationTranscriptCache.limit,
        ]
    }
}
#endif
