// DEBUG and Demo builds only: the flood benchmark is never compiled into Production.
#if os(iOS) && DEBUG
import CmuxMobileArtifacts
import CmuxMobileTerminal
import CmuxMobileTransport
import Darwin
import Foundation
import QuartzCore
import SwiftUI

/// DEBUG only. Launch with `-CmuxMobileFloodBench` to measure the terminal under an
/// output flood through the real pipeline: `DaemonClient` and
/// `DaemonTerminalSession` (JSON lines, base64, the input lane) and the real
/// terminal screen and Ghostty renderer. Only the Mac is faked: a daemon that
/// answers `attach-surface` and `send`, echoes keystrokes, and streams output
/// at a fixed rate in `output` events.
///
/// Options (launch arguments, `-Key value`):
/// - `-CmuxMobileFloodBenchMbps 10`: flood rate in Mbit/s of terminal bytes.
/// - `-CmuxMobileFloodBenchChunk 4096`: bytes per `output` event.
/// - `-CmuxMobileFloodBenchFile /path`: recorded PTY output to replay (looped);
///   default: generated 999-column lines like `verify/terminal-input-lane.md`'s flood.
/// - `-CmuxMobileFloodBenchMode topline`: instead, rewrite the top row 100 times a second.
/// - `-CmuxMobileFloodBenchMode agent`: instead, an agent CLI's screen the way Claude Code
///   (Ink) draws it: its live area (spinner, the streaming reply, the input box) erased and
///   redrawn 30 times a second, a finished paragraph committed above it every 1.5 s, and each
///   keystroke echoed as a redraw of the live area with the typed text in the box. Keys go
///   through the native keyboard path (`insertText`, as the software keyboard calls it), 8 a
///   second, and each key's main-thread time is measured.
/// - `-CmuxMobileFloodBenchLiveRows 24`: rows of the agent's live area.
/// - `-CmuxMobileFloodBenchAgentStyle codex` (agent): the screen the way Codex CLI draws it
///   instead. Its live area stands on the last rows of the screen and is drawn with absolute
///   cursor moves; lines above it go in through a scroll region from the screen's first row
///   (`ESC[1;Nr`, a move to row N, `\r\n` and the line for each, `ESC[r`, a move back).
///   Every eighth such frame reaches the phone in three pieces, a render apart, cut after
///   each change of the region (a PTY read ends anywhere): the cursor stands at the screen's
///   home between them.
/// - `-CmuxMobileFloodBenchAgentStyle stream` (agent): a program that prints in bursts, as a
///   busy agent's tool output comes: a heading, then 3 to 120 numbered lines 4 to 30 ms apart,
///   then a pause of 50 ms to 1.2 s, and again. Plain lines at the prompt's place, most of them
///   longer than a phone's row, and no live area. The same lines on every run.
/// - `-CmuxMobileFloodBenchNoFocus`: the agent workload types without giving the terminal the
///   keyboard (no software keyboard, no input delegate).
/// - `-CmuxMobileFloodBenchPrefillRows 14000` (agent): a long session. That many lines of tool
///   output are written before the run, so the flood takes Ghostty's scrollback to its limit
///   (8 MiB, about 17,000 of these rows): from then on new rows prune old ones, a page at a time.
/// - `-CmuxMobileFloodBenchAgentLines 6`, `-CmuxMobileFloodBenchAgentHz 60`: a busy agent: the
///   agent workload also writes this many lines of tool output above its live area on every
///   render, this many renders a second (default 0 lines, 30 renders: Claude Code thinking).
/// - `-CmuxMobileFloodBenchScroll script`: a person scrolling while it streams
///   (verify/terminal-scroll-flood.md): the page is flung up slowly and fast, rests on the rows
///   it reached, and is sent back with Jump to bottom, during the flood and once more after it;
///   no keys are typed. `TerminalScrollProbe` measures every frame (hitches per phase, frames
///   placed where their rows do not belong, a reader's rows moving, blank rows, how far the page
///   is behind while it follows) and the summary gets `scroll`. `touch` measures the same with
///   no script, for gestures from outside (a finger, a UI test). `far` (with a history): the
///   page is flung to the oldest row held, again and again, until older rows are asked for
///   with the page 10,000 rows above the newest: the bench taps Jump to bottom itself 150 ms
///   later, so their replay lands in the glide. Then the page is flung up again until it rests
///   that far up, the phase label reads `far-2` and the bench waits for Jump to bottom (a UI
///   test's tap on the pill); and once more (`far-3`), with the phone's copy full by then
///   (with `-CmuxMobileOlderRowsByPlace`: 2,000 rows a fetch, so the copy has room for the
///   first jump's). `mark` (with a history):
///   for a finger's fling that crosses a rebuild. The phase label reads `pull` (the phone holds
///   the screen alone: a flick up there brings the first older rows), then three times the page
///   is put a page below where older rows are asked for and the label reads `mark-N`:
///   a flick up from outside crosses that line, and the rows arrive in its deceleration
///   (with `-CmuxMobileOlderRowsByPlace`: asked by the page's speed, the bench's own flings to
///   that place bring the rows before the flick).
///   `-CmuxMobileFloodBenchScrollTrackTop`: the probe also reads the line at the top of the page
///   on every frame of a deceleration (`fling` in the report).
///   `-CmuxMobileFloodBenchMidReplayReport`: after a replay's last batch (the first one's apart)
///   the screen hears a row count taken inside it first (7/8 of its rows), as the renderer's
///   report can come.
///   `-CmuxMobileFloodBenchMidReplay type` (or `jump`): once, while older rows come in under a reader
///   at rest, the person types (or taps Jump to bottom).
///   `-CmuxMobileFloodBenchReportsFirst`: after each rebuild under a reader, the viewport of their
///   rows is reported 50 ms before Ghostty has it: the frames drawn before it come behind its report.
/// - `-CmuxMobileFloodBenchPrunesLate`: the oldest rows dropped under a page away from the prompt are
///   heard of 60 ms late: the viewports asked for meanwhile go by numbers Ghostty no longer has. The
///   script's Jump to bottom waits for the moment the next rows are dropped as its glide arrives.
/// - `-CmuxMobileFloodBenchSeconds 10`: flood length (26 with a scroll script).
/// - `-CmuxMobileFloodBenchIdleSeconds 12`: the idle phase's length (3), and the phase label
///   reads `ready` once it began (the history is in, nothing arrives): time for a gesture from
///   outside before the flood.
/// - `-CmuxMobileFloodBenchHost tab`: host the terminal as a workspace tab does (`TerminalTabPage`),
///   not on the DEBUG screen under a navigation bar.
/// - `-CmuxMobileFloodBenchHistoryRows 9000` (agent): a session that was long before the phone
///   opened it. The fake Mac holds that many rows of scrollback and answers as the real daemon
///   does (`attach-replay-history-rows-v1`): the first attach gets the screen alone, each older
///   fetch a second attach whose replay holds the rows asked for, and a resize a replay of the
///   whole history (or of the window, for a phone that declares
///   `attach-replay-history-window-v1`). The summary gets `history`: every attach and resize
///   the fake answered. `-CmuxMobileFloodBenchLinkMs 25`: each answer waits this long (a link's
///   round trip).
/// - `-CmuxMobileFloodBenchAgentStyle wide` (agent): tool output as wide as a build log's (a
///   path, timings, a list of steps): each line wraps to three rows at a phone's width, as the
///   lines of a session a person reads on the phone do, and a replay of 2,000 rows is several
///   hundred kilobytes, parsed over more than one display frame. The fake's history is counted
///   in rows then, as the daemon counts it.
/// - `-CmuxMobileFloodBenchThumb 1` (with `-CmuxMobileFloodBenchScroll touch`): the scroll
///   indicator's thumb, as `x y width height` in screen points, in the label `flood-bench.thumb`,
///   for a UI test that drags it.
/// - `-CmuxMobileFloodBenchHold 1` (with `-CmuxMobileFloodBenchScroll touch`): the label
///   `flood-bench.hold` shows once output waited for a reader near the oldest rows of a full copy,
///   and reads `first row` once the page came to rest on the oldest itself.
/// - `-CmuxMobileFloodBenchButtons 1` (agent, with a history): four buttons above the page, for a
///   UI test: `flood-bench.key` types one letter as the software keyboard does, `flood-bench.send`
///   is the composer's Send of a draft (the fake Mac says it pastes drafts itself, as the daemon
///   does: `send-expect-agent-v1`), `flood-bench.clear` is the page menu's Clear. The fake Mac
///   answers that as the daemon does: the screen's rows scrolled away and the scrollback erased,
///   in the attached view's output. `flood-bench.row` hides Jump to bottom and shows it in one step.
///
/// Phases: 3 s idle, the flood, 6 s after it. Each second it logs the main
/// thread's CPU time (thread_info) and the whole app's (getrusage), main-queue latency (a ping from a
/// background thread every 10 ms, a proxy for touch delivery), keystroke
/// echo latency (keystroke on a background timer every 200 ms → first frame
/// presented after Ghostty processed its echo), frames presented and the
/// bytes Ghostty processed. The summary goes to `Documents/flood-bench.json`
/// and the log (`[flood-bench]`).
public struct TerminalFloodBenchRoot: View {
    @State private var bench = TerminalFloodBench()

    public init() {}

    public static var isRequested: Bool { CommandLine.arguments.contains("-CmuxMobileFloodBench") }

    /// `-CmuxMobileFloodBenchHost tab`: the terminal as a workspace tab hosts it.
    static var hostsAsTab: Bool { UserDefaults.standard.string(forKey: "CmuxMobileFloodBenchHost") == "tab" }

    public var body: some View {
        Group {
            if Self.hostsAsTab {
                TerminalFloodBenchTabPage(model: bench.model)
            } else {
                NavigationStack {
                    TerminalScreen(model: bench.model)
                        // The page is on screen for the whole run, as a tab page says it is (TerminalTabPage):
                        // a page that never says so gives its size claim up after a second, and an attach
                        // slower than that held the Mac's grid as if hidden for the whole run (nothing drawn).
                        .onAppear { bench.model.setPageShown(true) }
                        .onDisappear { bench.model.setPageShown(false) }
                }
            }
        }
        .overlay(alignment: .top) {
            // Where the run is (idle, flood, after), for a UI test that acts in a phase
            // (TerminalScrollWhileStreamingUITests' finger).
            Text(bench.phase)
                .accessibilityIdentifier("flood-bench.phase")
                .accessibilityLabel(bench.phase)
                .opacity(0.01)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .top) {
            // Where the scroll indicator's thumb is, for a UI test that drags it (`-CmuxMobileFloodBenchThumb`).
            if !bench.thumb.isEmpty {
                Text(bench.thumb)
                    .accessibilityIdentifier("flood-bench.thumb")
                    .accessibilityLabel(bench.thumb)
                    .opacity(0.01)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .top) {
            if !bench.hold.isEmpty {
                Text(bench.hold)
                    .accessibilityIdentifier("flood-bench.hold")
                    .opacity(0.01)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .topLeading) {
            if FloodDaemon.answersButtons {
                HStack(spacing: 8) {
                    Button("Key") { bench.tapKey() }.accessibilityIdentifier("flood-bench.key")
                    Button("Send") { bench.sendDraft() }.accessibilityIdentifier("flood-bench.send")
                    Button("Clear") { bench.model.clearScreenAndScrollback() }.accessibilityIdentifier("flood-bench.clear")
                    Button("Row") { bench.model.hideAndShowJumpRow() }.accessibilityIdentifier("flood-bench.row")
                }
                .frame(height: 44)
                .padding(.leading, 16)
            }
        }
        .overlay(alignment: .top) {
            // Only once the bench is done: the UI test (TerminalTypingWhileStreamingUITests) waits for it.
            if !bench.result.isEmpty {
                Text(bench.result)
                    .lineLimit(2)
                    .accessibilityIdentifier("flood-bench.result")
                    .accessibilityLabel(bench.result)
                    .opacity(0.01)
                    .allowsHitTesting(false)
            }
        }
        .task { await bench.run() }
    }
}

/// The terminal hosted as the app hosts it: a workspace tab's page (`TerminalTabPage`, the
/// controller embedded, laid out full screen with the bar's and the screen's insets handed to
/// it), with no navigation stack around it. `TerminalScreen`, the other host, is a DEBUG screen
/// under a system navigation bar: on a 120 Hz iPhone that bar's own SwiftUI views were laid out
/// again the first time the page left the bottom, 13 to 27 ms inside the drag's frames, which no
/// terminal in the app pays (verify/terminal-scroll-flood.md).
private struct TerminalFloodBenchTabPage: View {
    @State private var host: TerminalTabHost

    init(model: TerminalModel) {
        _host = State(initialValue: TerminalTabHost(model: model))
    }

    var body: some View {
        GeometryReader { geometry in
            let safe = geometry.safeAreaInsets
            // TabsKit's bar is 44 pt under the status bar.
            TerminalTabPage(host: host,
                            insets: EdgeInsets(top: safe.top + 44, leading: safe.leading, bottom: safe.bottom, trailing: safe.trailing),
                            isInteractive: true)
                .ignoresSafeArea()
        }
        .background(Color.black)
    }
}

@MainActor @Observable
final class TerminalFloodBench {
    /// The summary as one line of JSON, once the run is done (the result label's text).
    private(set) var result = ""
    /// `idle`, `flood` or `after`.
    private(set) var phase = "idle"
    /// The scroll indicator's thumb, `x y width height` in screen points (`-CmuxMobileFloodBenchThumb`).
    private(set) var thumb = ""
    /// `held` once output waited for a reader in this run, `first row` once the page then came to
    /// rest on the oldest row (`-CmuxMobileFloodBenchHold`).
    private(set) var hold = ""
    let model: TerminalModel
    private let daemon: FloodDaemon
    private let probe = TerminalBenchProbe()
    private let sampler = MainThreadSampler()
    /// The agent CLI workload (`-CmuxMobileFloodBenchMode agent`): native-path keys.
    private let agent: Bool
    /// Main-thread milliseconds of each native-path keystroke since the last second's row.
    private var keyMainMs: [Double] = []
    private var keyIndex = 0
    /// `-CmuxMobileFloodBenchScroll`: `script`, `touch` or nil.
    private let scrollMode: String?
    private let scrollProbe = TerminalScrollProbe()
    /// Where each scripted gesture left the page, and where it should have.
    private var scrollSteps: [[String: Any]] = []

    init() {
        let defaults = UserDefaults.standard
        let mbps = defaults.double(forKey: "CmuxMobileFloodBenchMbps")
        let chunk = defaults.integer(forKey: "CmuxMobileFloodBenchChunk")
        let file = defaults.string(forKey: "CmuxMobileFloodBenchFile")
        let mode = defaults.string(forKey: "CmuxMobileFloodBenchMode")
        let topline = mode == "topline"
        let isAgent = mode == "agent"
        agent = isAgent
        let liveRows = defaults.integer(forKey: "CmuxMobileFloodBenchLiveRows")
        scrollMode = defaults.string(forKey: "CmuxMobileFloodBenchScroll")
        let corpus = file.flatMap { FileManager.default.contents(atPath: $0) } ?? FloodDaemon.generatedCorpus()
        daemon = FloodDaemon(
            corpus: corpus,
            bytesPerSecond: (mbps > 0 ? mbps : 10) * 1_000_000 / 8,
            chunk: chunk > 0 ? chunk : 4096,
            topline: topline,
            agentLiveRows: isAgent ? (liveRows > 0 ? liveRows : 24) : 0,
            agentLines: defaults.integer(forKey: "CmuxMobileFloodBenchAgentLines"),
            agentHz: defaults.integer(forKey: "CmuxMobileFloodBenchAgentHz"),
            agentCodex: defaults.string(forKey: "CmuxMobileFloodBenchAgentStyle") == "codex",
            agentWide: defaults.string(forKey: "CmuxMobileFloodBenchAgentStyle") == "wide",
            agentStream: defaults.string(forKey: "CmuxMobileFloodBenchAgentStyle") == "stream",
            historyRows: isAgent ? defaults.integer(forKey: "CmuxMobileFloodBenchHistoryRows") : 0,
            linkDelay: defaults.double(forKey: "CmuxMobileFloodBenchLinkMs") / 1000
        )
        daemon.probe = probe
        let daemon = daemon
        let session = DaemonTerminalSession(
            surface: 1,
            open: { DaemonClient(channel: daemon.openAttach(), eventCapacity: BoundedDaemonEventBuffer.defaultCapacity) },
            openInput: { DaemonClient(channel: daemon.openLane(), eventCapacity: BoundedDaemonEventBuffer.defaultCapacity) }
        )
        model = TerminalModel(session: session, artifactSource: MockArtifactSource(), title: "flood bench")
    }

    private func log(_ text: String) {
        NSLog("[flood-bench] %@", text)
    }

    /// The Key button: a key the timer did not count.
    func tapKey() {
        probe.keystroke(at: CACurrentMediaTime())
        typeKey()
    }

    func sendDraft() {
        model.composerText = "Now run the tests"
        model.send()
    }

    /// One key of a person typing a prompt: letters, a space now and then.
    func typeKey() {
        let letters = Array("the quick brown fox jumps over the lazy dog ")
        let key = String(letters[keyIndex % letters.count])
        keyIndex += 1
        if let ms = model.benchTypeNativeKey(key) { keyMainMs.append(ms) }
    }

    func run() async {
        // Claimed here, not in init: SwiftUI evaluates `@State`'s initial value
        // on every rebuild of the root view and drops the extra instances, and
        // each one's init took the shared probe away from the bench that runs
        // (fleet runs, 2026-10-26: 0 bytes processed, 0 frames, no echo seen).
        TerminalBenchProbe.shared = probe
        let clock = ContinuousClock()
        let seconds = UserDefaults.standard.integer(forKey: "CmuxMobileFloodBenchSeconds")
        let floodSeconds = seconds > 0 ? seconds : scrollMode == nil ? 10 : 30
        // Wait for the attach and the first frames.
        while !model.connectionState.isAttached { try? await clock.sleep(for: .milliseconds(50)) }
        // The agent workload types into the terminal itself: it takes the keyboard first, and the
        // keyboard's animation ends in the settle below.
        // A person who scrolls is not typing: a key brings the prompt back.
        let focuses = agent && scrollMode == nil && !CommandLine.arguments.contains("-CmuxMobileFloodBenchNoFocus")
        if focuses { model.benchFocusTerminal() }
        try? await clock.sleep(for: .seconds(2))
        // A long session's history, once the phone's size claim and its replay are done (output
        // sent before the replay is replaced by it): the run starts when Ghostty has parsed it all.
        let prefill = UserDefaults.standard.integer(forKey: "CmuxMobileFloodBenchPrefillRows")
        if agent, prefill > 0 {
            let before = probe.take().processed
            let bytes = daemon.prefill(rows: prefill)
            let deadline = clock.now + .seconds(60)
            while probe.take().processed - before < bytes, clock.now < deadline { try? await clock.sleep(for: .milliseconds(50)) }
            log("prefilled \(prefill) rows: \(probe.take().processed - before) of \(bytes) bytes parsed")
            try? await clock.sleep(for: .seconds(1))
        }
        sampler.start()
        let keys = KeystrokeTimer(probe: probe, every: agent ? .milliseconds(125) : .milliseconds(200)) { [weak self] in
            guard let self else { return }
            guard self.agent else {
                self.model.composerText = "k"
                self.model.sendWithoutReturn()
                return
            }
            self.typeKey()
        }
        if scrollMode == nil { keys.start() }
        if scrollMode != nil {
            // This run's frames only (the log appends across launches), and no result of an
            // earlier run for a script that waits for this one's file (a phone).
            if let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                try? FileManager.default.removeItem(at: documents.appendingPathComponent("frame-log.ndjson"))
                try? FileManager.default.removeItem(at: documents.appendingPathComponent("flood-bench.json"))
            }
            TerminalScrollProbe.shared = scrollProbe
            // `-CmuxMobileFloodBenchScrollNoRows`: frame times only, no pixel read per frame (a hitch run on a phone).
            let readRows = !CommandLine.arguments.contains("-CmuxMobileFloodBenchScrollNoRows")
            scrollProbe.sample = { [weak model] in model?.benchScrollSample(readRows: readRows) }
            scrollProbe.tracksTop = CommandLine.arguments.contains("-CmuxMobileFloodBenchScrollTrackTop")
            scrollProbe.midReplayReports = CommandLine.arguments.contains("-CmuxMobileFloodBenchMidReplayReport")
            scrollProbe.midReplay = UserDefaults.standard.string(forKey: "CmuxMobileFloodBenchMidReplay")
            scrollProbe.reportsFirst = CommandLine.arguments.contains("-CmuxMobileFloodBenchReportsFirst")
            scrollProbe.prunesLate = CommandLine.arguments.contains("-CmuxMobileFloodBenchPrunesLate")
            scrollProbe.start()
        }
        let thumbs = scrollMode != nil && UserDefaults.standard.bool(forKey: "CmuxMobileFloodBenchThumb") ? Task { [weak self] in
            while !Task.isCancelled, let self {
                if let frame = self.model.benchScrollThumbFrame() {
                    let text = String(format: "%.1f %.1f %.1f %.1f", frame.minX, frame.minY, frame.width, frame.height)
                    if text != self.thumb { self.thumb = text }
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        } : nil
        defer { thumbs?.cancel() }
        let holds = scrollMode != nil && UserDefaults.standard.bool(forKey: "CmuxMobileFloodBenchHold") ? Task { [weak self] in
            while !Task.isCancelled, let self, self.hold != "first row" {
                let now = self.scrollProbe.restedAtHeldFirstRow ? "first row" : self.scrollProbe.heldOutput ? "held" : ""
                if now != self.hold { self.hold = now }
                try? await Task.sleep(for: .milliseconds(100))
            }
        } : nil
        defer { holds?.cancel() }
        var rows: [[String: Any]] = []
        var phases: [String: [[String: Any]]] = [:]
        _ = probe.take()
        var last = probe.take()
        var lastProcessCPU = processCPUSeconds()
        func second(_ phase: String, _ index: Int) async {
            try? await clock.sleep(for: .seconds(1))
            let now = probe.take()
            let main = sampler.take()
            let processCPU = processCPUSeconds()
            defer { lastProcessCPU = processCPU }
            var row: [String: Any] = [
                "phase": phase, "t": index,
                "mainCPUms": (main.cpuMs * 10).rounded() / 10,
                "processCPUms": ((processCPU - lastProcessCPU) * 10_000).rounded() / 10,
                "pingP50ms": main.ping.percentile(0.5), "pingP99ms": main.ping.percentile(0.99), "pingMaxms": main.ping.max() ?? 0,
                "presents": now.presents - last.presents,
                "processedKB": (now.processed - last.processed) / 1024,
                "emittedKB": daemon.emittedTotal / 1024,
                "echoes": now.echoLatencies.count,
                "pendingEchoes": now.pendingEchoes,
            ]
            let keyMs = keyMainMs
            keyMainMs.removeAll()
            row["keyMainMs"] = keyMs.map { ($0 * 100).rounded() / 100 }
            if !now.echoLatencies.isEmpty {
                row["echoP50ms"] = now.echoLatencies.percentile(0.5)
                row["echoMaxms"] = now.echoLatencies.max() ?? 0
            }
            row["echoLatencies"] = now.echoLatencies.map { ($0 * 10).rounded() / 10 }
            row["pings"] = main.ping.map { ($0 * 10).rounded() / 10 }
            row["frameIntervals"] = now.frameIntervals.map { ($0 * 10).rounded() / 10 }
            last = now
            rows.append(row)
            phases[phase, default: []].append(row)
            log("\(phase) t=\(index) mainCPU=\(row["mainCPUms"]!)ms ping p50/p99/max=\(row["pingP50ms"]!)/\(row["pingP99ms"]!)/\(row["pingMaxms"]!) presents=\(row["presents"]!) processedKB=\(row["processedKB"]!) echoes=\(now.echoLatencies.count) echo p50/max=\(row["echoP50ms"] ?? "-")/\(row["echoMaxms"] ?? "-") pending=\(now.pendingEchoes)")
        }
        let idle = UserDefaults.standard.integer(forKey: "CmuxMobileFloodBenchIdleSeconds")
        if idle > 0 { phase = "ready" }
        for index in 0..<(idle > 0 ? idle : 3) { await second("idle", index) }
        let floodStart = clock.now
        daemon.startFlood()
        scrollProbe.flooding = true
        phase = "flood"
        let scrolling = scrollMode == "script" ? Task { await self.scrollScript(flood: true) }
            : scrollMode == "far" ? Task { await self.farScript() }
            : scrollMode == "mark" ? Task { await self.markScript() } : nil
        for index in 0..<floodSeconds { await second("flood", index) }
        await scrolling?.value
        daemon.stopFlood()
        scrollProbe.flooding = false
        phase = "after"
        // Drain: from the stop until Ghostty processed every byte the daemon
        // had sent by then (+ the session's reset), timed by the probe as the
        // bytes are parsed. Echoes typed after the stop do not move the target.
        probe.timeDrain(until: daemon.emittedTotal + 2, since: CACurrentMediaTime())
        for index in 0..<6 { await second("after", index) }
        var scroll: [String: Any]?
        if scrollMode != nil {
            // The page after the flood: it rests on the last row.
            let rest = model.benchScrollSample()
            if scrollMode == "script" { await scrollScript(flood: false) }
            scrollProbe.stop()
            var report = scrollProbe.report()
            report["steps"] = scrollSteps
            report["unexpectedSteps"] = scrollSteps.filter { $0["ok"] as? Bool == false }.count
            report["restPhase"] = rest?.phase.rawValue ?? "-"
            report["restBelowBottomPt"] = rest.map { (Double($0.bottomY - $0.offsetY) * 10).rounded() / 10 } ?? -1
            scroll = report
            TerminalScrollProbe.shared = nil
        }
        let drainMs = probe.take().drainMs.map { ($0 * 10).rounded() / 10 }
        keys.stop()
        sampler.stop()
        let flood = phases["flood"] ?? []
        func all(_ key: String, _ rows: [[String: Any]]) -> [Double] { rows.flatMap { ($0[key] as? [Double]) ?? [] } }
        func avg(_ key: String, _ rows: [[String: Any]]) -> Double {
            let values = rows.compactMap { $0[key] as? Double }
            return values.isEmpty ? 0 : (values.reduce(0, +) / Double(values.count) * 10).rounded() / 10
        }
        var summary: [String: Any] = [
            "rateMbps": daemon.bytesPerSecond * 8 / 1_000_000,
            "chunk": daemon.chunk,
            "mode": agent ? "agent" : daemon.topline ? "topline" : "rate",
            "floodSeconds": (clock.now - floodStart).components.seconds,
            "emittedKB": daemon.emittedTotal / 1024,
            "drainAfterStopMs": drainMs ?? -1,
        ]
        for phase in ["idle", "flood", "after"] {
            let rows = phases[phase] ?? []
            let pings = all("pings", rows)
            let echoes = all("echoLatencies", rows)
            let frames = all("frameIntervals", rows)
            let keyMs = all("keyMainMs", rows)
            summary[phase] = [
                "mainCPUmsPerSecondAvg": avg("mainCPUms", rows),
                "mainCPUmsPerSecondMax": rows.compactMap { $0["mainCPUms"] as? Double }.max() ?? 0,
                "processCPUmsPerSecondAvg": avg("processCPUms", rows),
                "processCPUmsPerSecondMax": rows.compactMap { $0["processCPUms"] as? Double }.max() ?? 0,
                "frameIntervalP50ms": frames.percentile(0.5), "frameIntervalP95ms": frames.percentile(0.95),
                "frameIntervalMaxms": frames.max() ?? 0,
                "pingP50ms": pings.percentile(0.5), "pingP99ms": pings.percentile(0.99), "pingMaxms": pings.max() ?? 0,
                "keyCount": keyMs.count, "keyMainP50ms": keyMs.percentile(0.5), "keyMainP95ms": keyMs.percentile(0.95),  // gitleaks:allow (metric names, not a key)
                "keyMainMaxms": keyMs.max() ?? 0,
                "echoCount": echoes.count, "echoP50ms": echoes.percentile(0.5), "echoP90ms": echoes.percentile(0.9), "echoMaxms": echoes.max() ?? 0,
                "presentsPerSecondAvg": rows.isEmpty ? 0 : Double(rows.compactMap { $0["presents"] as? Int }.reduce(0, +)) / Double(rows.count),
                "processedKBPerSecondAvg": rows.isEmpty ? 0 : Double(rows.compactMap { $0["processedKB"] as? Int }.reduce(0, +)) / Double(rows.count),
            ] as [String: Any]
        }
        summary["pendingEchoesAtEnd"] = probe.take().pendingEchoes
        summary["focused"] = focuses
        summary["frameLog"] = CommandLine.arguments.contains("-CmuxMobileFrameLog")
        summary["host"] = TerminalFloodBenchRoot.hostsAsTab ? "tab" : "screen"
        summary["channels"] = ["main": daemon.main.counts(), "lane": daemon.lane.counts()]
        if daemon.historyRows > 0 { summary["history"] = daemon.historyLog() }
        summary["connection"] = String(describing: model.connectionState)
        if let frames = Self.streamingFrameStats() { summary["streamingFrames"] = frames }
        for phase in TerminalScrollProbe.Phase.allCases {
            if let frames = Self.streamingFrameStats(phase: phase.rawValue) { summary["streamingFrames.\(phase.rawValue)"] = frames }
        }
        if let scroll { summary["scroll"] = scroll }
        _ = flood
        log("summary \(summary)")
        let report: [String: Any] = ["summary": summary, "seconds": rows]
        if let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
           let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: documents.appendingPathComponent("flood-bench.json"))
        }
        result = (try? JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{\"error\":\"summary\"}"
        log("done")
    }

    /// A person scrolling: flung up slowly, back with Jump to bottom, flung up fast twice, down a
    /// little, and back. After each gesture the page rests for a moment, on the rows it reached
    /// (a reader) or on the newest row (following). Each step records where the page was left.
    private func scrollScript(flood: Bool) async {
        let clock = ContinuousClock()
        func rest(_ seconds: Double) async { try? await clock.sleep(for: .milliseconds(Int(seconds * 1000))) }
        func step(_ name: String, expect: TerminalScrollProbe.Phase, hold: Double, _ gesture: () -> Void) async {
            scrollProbe.step = name
            gesture()
            await scrollProbe.settled()
            let phase = model.benchScrollSample()?.phase
            scrollSteps.append(["step": name, "flood": flood, "phase": phase?.rawValue ?? "-", "expected": expect.rawValue,
                                "ok": phase == expect])
            log("scroll \(flood ? "flood" : "idle") \(name): \(phase?.rawValue ?? "-") (expected \(expect.rawValue))")
            await rest(hold)
        }
        // The rows are dropped at about the same count each time: a glide ahead of it.
        func beforeADrop() async {
            guard flood, scrollProbe.prunesLate, let full = scrollProbe.droppedAt else { return }
            let deadline = clock.now + .seconds(4)
            while !(40...110).contains(full - scrollProbe.rowCount), clock.now < deadline { try? await clock.sleep(for: .milliseconds(4)) }
        }
        await rest(flood ? 2 : 0.5)
        if flood {
            // A look at the last screen: a dozen rows up, the newest rows still in the frame.
            await step("nudge up", expect: .reading, hold: 1.5) { model.benchFling(velocity: -400) }
            await beforeADrop()
            await step("jump to bottom", expect: .following, hold: 1) { model.benchJumpToBottom() }
            await step("slow fling up", expect: .reading, hold: 1.5) { model.benchFling(velocity: -900) }
            await beforeADrop()
            await step("jump to bottom", expect: .following, hold: 1) { model.benchJumpToBottom() }
        }
        await step("fling up", expect: .reading, hold: flood ? 2 : 1) { model.benchFling(velocity: -3500) }
        await step("fast fling up", expect: .reading, hold: 1) { model.benchFling(velocity: -7000) }
        await step("fling down", expect: .reading, hold: 1) { model.benchFling(velocity: 2500) }
        await beforeADrop()
        await step("jump to bottom", expect: .following, hold: 1) { model.benchJumpToBottom() }
    }

    /// Puts the page where a finger's fling up crosses the line older rows are asked at
    /// (`-CmuxMobileFloodBenchScroll mark`, with a history), so the rows arrive while UIKit
    /// decelerates. `pull`: the phone holds the screen alone, and a flick up brings the first
    /// 2,000. `mark-N`: the page rests nine pages below the oldest row held (the rows
    /// are asked for at eight), and waits for the flick. Each wait ends when a replay was laid out
    /// and the page is at rest again.
    private func markScript() async {
        let clock = ContinuousClock()
        func rest(_ seconds: Double) async { try? await clock.sleep(for: .milliseconds(Int(seconds * 1000))) }
        /// Waits for a finger's fling from outside to bring older rows, and for the page to rest after it.
        func flicked(_ name: String, expect: TerminalScrollProbe.Phase?) async {
            scrollProbe.step = name
            let asked = scrollProbe.notes(containing: "older rows asked"), laid = scrollProbe.notes(containing: "replay laid out")
            phase = name
            let deadline = clock.now + .seconds(20)
            while clock.now < deadline, scrollProbe.notes(containing: "older rows asked") == asked
                    || scrollProbe.notes(containing: "replay laid out") == laid {
                try? await clock.sleep(for: .milliseconds(20))
            }
            let fetched = scrollProbe.notes(containing: "replay laid out") > laid
            await rest(0.3)
            await scrollProbe.settled()
            await rest(2)
            let phaseNow = model.benchScrollSample(readRows: false)?.phase
            scrollSteps.append(["step": name, "flood": true, "phase": phaseNow?.rawValue ?? "-", "expected": expect?.rawValue ?? "any",
                                "ok": fetched && (expect == nil || phaseNow == expect)])
            log("scroll mark \(name): fetched \(fetched), \(phaseNow?.rawValue ?? "-")")
            phase = "flood"
        }
        await rest(2)
        // (A page as short as the screen is at its bottom wherever it rests: it follows.)
        await flicked("pull", expect: nil)
        for round in 1...3 {
            scrollProbe.step = "to the mark \(round)"
            // (Three times: a long fling's frames add up some way short of its distance, and a
            // flick from further off than nine pages can end before the line.)
            for _ in 0..<3 {
                model.benchFlingToNearTop(leaving: 9)
                await scrollProbe.settled()
                await rest(0.3)
            }
            await rest(0.7)
            await flicked("mark-\(round)", expect: .reading)
        }
    }

    /// A reader far up a long session who comes back with Jump to bottom (`-CmuxMobileFloodBenchScroll far`,
    /// with a history; `-CmuxMobileOlderRowsByPlace`, so each fling to the oldest row held brings
    /// 2,000 older rows). Three jumps, each from 10,000 rows above the newest or more:
    ///
    /// 1. The bench's own, with a rebuild in its glide. The page is flung to the oldest row held
    ///    until older rows are asked for with the page that far up; Jump to bottom is tapped
    ///    60 ms later (a fetch is a link's round trip and more), so the replay's reset and its
    ///    rows land in the glide. This one is first because the phone's copy of the terminal is
    ///    not full yet: once it is, no older rows are asked for, and no rebuild comes.
    /// 2. From outside: the page is flung up until it rests that far up, the phase label reads
    ///    `far-2` and the bench waits for Jump to bottom (a UI test's tap on the pill).
    /// 3. The same (`far-3`), and the flings go on until the copy is full: a reader far up a
    ///    full copy, where the oldest row held is the top of the page.
    ///
    /// After each jump the page is watched for 4 s: it follows, and it is on the last row.
    private func farScript() async {
        let clock = ContinuousClock()
        func rest(_ seconds: Double) async { try? await clock.sleep(for: .milliseconds(Int(seconds * 1000))) }
        func page() -> (rowsUp: Double, belowPt: Double, pagesDown: Double, phase: TerminalScrollProbe.Phase?) {
            guard let sample = model.benchScrollSample(readRows: false), sample.cellHeight > 0 else { return (0, 0, 0, nil) }
            let below = Double(sample.bottomY - sample.offsetY)
            let viewport = max(1, Double(sample.legibleBottom - sample.legibleTop))
            return (below / Double(sample.cellHeight), below, Double(sample.legibleTop) / viewport, sample.phase)
        }
        func asks() -> Int { scrollProbe.notes(containing: "older rows asked") }
        /// The phone's copy is full: said so since the last rebuild (a rebuild's copy is judged anew).
        func full() -> Bool {
            scrollProbe.lastNote(containingAnyOf: ["the mirror is full", "the mirror is not full", "reset:"])?.contains("the mirror is full") == true
        }
        /// A fling toward the oldest row held that asks for older rows on its way: through the
        /// rows held when they are many pages, else a short one (within a few pages of the oldest
        /// row any move asks).
        func flingUp() {
            if page().pagesDown > 12 { model.benchFlingToNearTop() } else { model.benchFling(velocity: -3000) }
        }
        /// Flings up until the page rests 10,000 rows up (`untilFull`: and the copy is full).
        func climb(_ name: String, untilFull: Bool = false) async {
            scrollProbe.step = name
            for _ in 0..<20 where page().rowsUp < 10_000 || (untilFull && !full()) {
                flingUp()
                await scrollProbe.settled()
                await rest(0.7)
            }
        }
        /// Flings up until one of the flings asks for older rows with the page 10,000 rows up:
        /// how far up it was then, with the fling still going, and the resets counted so far.
        /// Nil when the copy filled first.
        func climbToAnAsk(_ name: String) async -> (rowsUp: Double, resets: Int)? {
            scrollProbe.step = name
            for _ in 0..<20 where !full() {
                let asked = asks()
                flingUp()
                let deadline = clock.now + .seconds(8)
                while clock.now < deadline {
                    if asks() > asked {
                        let up = page().rowsUp
                        if up >= 10_000 { return (up, scrollProbe.notes(containing: "reset:")) }
                        break
                    }
                    // (The fling is the page's from the call to its rest.)
                    if page().phase != .interacting { break }
                    try? await clock.sleep(for: .milliseconds(5))
                }
                await scrollProbe.settled()
                await rest(0.7)
            }
            return nil
        }
        func ms(_ from: ContinuousClock.Instant, _ to: ContinuousClock.Instant) -> Int {
            let span = (to - from).components
            return Int(span.seconds) * 1000 + Int(span.attoseconds / 1_000_000_000_000_000)
        }
        /// The page after a Jump to bottom: following within `seconds`, then watched for 4 s.
        /// `rebuild`: a rebuild is expected across the glide, the resets counted before its older
        /// rows were asked for and when its reset was heard (nil: not yet). It is in the glide
        /// when the reset is heard before the page first follows (the page is the glide's until
        /// it ends, and a reset in it ends that) and its rows are laid out after the tap.
        func landed(_ name: String, rowsUp: Double, within seconds: Double,
                    rebuild: (resets: Int, heard: ContinuousClock.Instant?)? = nil) async {
            let wasFull = full()
            let laidOut = scrollProbe.notes(containing: "replay laid out")
            let began = clock.now
            let deadline = began + .milliseconds(Int(seconds * 1000))
            var reset = rebuild?.heard, laid: ContinuousClock.Instant?
            func hear() {
                guard let rebuild else { return }
                if reset == nil, scrollProbe.notes(containing: "reset:") > rebuild.resets { reset = clock.now }
                if laid == nil, scrollProbe.notes(containing: "replay laid out") > laidOut { laid = clock.now }
            }
            while clock.now < deadline {
                hear()
                if page().phase == .following { break }
                try? await clock.sleep(for: .milliseconds(rebuild == nil ? 20 : 4))
            }
            let followed = page().phase == .following
            let resetInGlide = reset != nil
            if rebuild != nil {
                let end = clock.now + .seconds(1)
                while laid == nil, clock.now < end {
                    try? await clock.sleep(for: .milliseconds(4))
                    hear()
                }
            }
            let rebuiltInGlide = resetInGlide && laid != nil
            var nearest = Double.infinity, farthest = 0.0, left = false
            for _ in 0..<80 {
                try? await clock.sleep(for: .milliseconds(50))
                let now = page()
                if now.phase != .following { left = true }
                nearest = min(nearest, now.belowPt)
                farthest = max(farthest, now.belowPt)
            }
            let ok = followed && !left && nearest <= 0.5 && rowsUp >= 10_000 && (rebuild == nil || rebuiltInGlide)
            var step: [String: Any] = ["step": name, "flood": true, "phase": page().phase?.rawValue ?? "-", "expected": "following", "ok": ok,
                                       "rowsUp": rowsUp.rounded(), "nearestBelowPt": (nearest * 10).rounded() / 10,
                                       "farthestBelowPt": (farthest * 10).rounded() / 10, "copyFull": wasFull, "copyFullAfter": full()]
            if rebuild != nil {
                step["rebuiltInGlide"] = rebuiltInGlide
                // (From the tap; a reset just before it is negative, and its rows still come in the glide.)
                if let reset { step["resetMs"] = ms(began, reset) }
                if let laid { step["laidOutMs"] = ms(began, laid) }
            }
            scrollSteps.append(step)
            log("scroll far \(name): from \(Int(rowsUp)) rows up, followed \(followed), left \(left), below \(nearest) to \(farthest) pt, a rebuild in the glide \(rebuiltInGlide), copy full \(wasFull)")
        }
        await rest(2)
        // 1. The bench's own jump, a rebuild in its glide.
        let asked = await climbToAnAsk("climb 1")
        let resets = asked?.resets ?? scrollProbe.notes(containing: "reset:")
        scrollProbe.step = "jump 1"
        var heard: ContinuousClock.Instant?
        let tap = clock.now + .milliseconds(60)
        while clock.now < tap {
            try? await clock.sleep(for: .milliseconds(4))
            if heard == nil, scrollProbe.notes(containing: "reset:") > resets { heard = clock.now }
        }
        model.benchJumpToBottom()
        await landed("jump 1", rowsUp: asked?.rowsUp ?? 0, within: 10, rebuild: (resets, heard))
        // 2 and 3. Jumps from outside, the last from far up a full copy.
        for round in 2...3 {
            await climb("climb \(round)", untilFull: round == 3)
            await rest(1)
            let up = page().rowsUp
            scrollProbe.step = "jump \(round)"
            phase = "far-\(round)"
            await landed("jump \(round)", rowsUp: up, within: 30)
            phase = "flood"
        }
    }

    /// The terminal's frame log (`-CmuxMobileFrameLog`, `Documents/frame-log.ndjson`) over the
    /// frames output streamed in: display-link intervals, hitches (over 1.5 frames) and the
    /// screen's main-thread work per frame, with each signpost's share. Nil without a log.
    private static func streamingFrameStats(phase: String? = nil) -> [String: Any]? {
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
              let text = try? String(contentsOf: documents.appendingPathComponent("frame-log.ndjson"), encoding: .utf8) else { return nil }
        var intervals: [Double] = []
        var work: [Double] = []
        var targets: [Double] = []
        var parts: [String: [Double]] = [:]
        for line in text.split(separator: "\n") {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  object["streaming"] as? Bool == true, let dt = object["dt_ms"] as? Double else { continue }
            if let phase, object["phase"] as? String != phase { continue }
            intervals.append(dt)
            work.append(object["work_ms"] as? Double ?? 0)
            targets.append(object["target_ms"] as? Double ?? 0)
            for (name, ms) in object["parts"] as? [String: Double] ?? [:] { parts[name, default: []].append(ms) }
        }
        guard !intervals.isEmpty else { return nil }
        let frame = targets.percentile(0.5) > 0 ? targets.percentile(0.5) : 1000.0 / 120
        return [
            "frames": intervals.count,
            "intervalP50ms": intervals.percentile(0.5), "intervalP95ms": intervals.percentile(0.95), "intervalMaxms": intervals.max() ?? 0,
            "hitches": intervals.filter { $0 > frame * 1.5 }.count,
            "workP50ms": work.percentile(0.5), "workP95ms": work.percentile(0.95), "workMaxms": work.max() ?? 0,
            "parts": parts.mapValues { ["frames": $0.count, "totalMs": ($0.reduce(0, +) * 10).rounded() / 10, "p95ms": $0.percentile(0.95),
                                        "maxMs": (($0.max() ?? 0) * 10).rounded() / 10] as [String: Any] },
        ]
    }
}

/// CPU time of every thread of the app (getrusage), the renderer and Ghostty's IO threads included.
private func processCPUSeconds() -> Double {
    var usage = rusage()
    guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
    func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000 }
    return seconds(usage.ru_utime) + seconds(usage.ru_stime)
}

extension Array where Element == Double {
    func percentile(_ p: Double) -> Double {
        guard !isEmpty else { return 0 }
        let sorted = self.sorted()
        let value = sorted[Swift.min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded()))]
        return (value * 10).rounded() / 10
    }
}

/// Keystrokes on a background timer (like touches, they wait for the main thread).
private final class KeystrokeTimer: @unchecked Sendable {
    private let timer: DispatchSourceTimer
    init(probe: TerminalBenchProbe, every interval: DispatchTimeInterval, type: @escaping @MainActor () -> Void) {
        timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "flood-bench.keys"))
        timer.schedule(deadline: .now() + .milliseconds(100), repeating: interval)
        timer.setEventHandler {
            probe.keystroke(at: CACurrentMediaTime())
            DispatchQueue.main.async { MainActor.assumeIsolated { type() } }
        }
    }
    private var started = false
    func start() {
        started = true
        timer.resume()
    }
    /// A source that was never resumed may not be released suspended: it is cancelled and resumed first.
    func stop() {
        timer.cancel()
        if !started { timer.resume() }
        started = true
    }
}

/// The main thread's CPU time (thread_info) and main-queue latency.
private final class MainThreadSampler: @unchecked Sendable {
    private let lock = NSLock()
    private var pings: [Double] = []
    private var thread: thread_act_t = 0
    private var lastCPU: Double = 0
    private var timer: DispatchSourceTimer?

    @MainActor func start() {
        thread = mach_thread_self()
        lastCPU = cpuSeconds()
        startPings()
    }

    /// Nonisolated: the timer's handler runs on its own queue.
    private nonisolated func startPings() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "flood-bench.ping"))
        timer.schedule(deadline: .now(), repeating: .milliseconds(10))
        timer.setEventHandler { [weak self] in
            let sent = CACurrentMediaTime()
            DispatchQueue.main.async {
                let latency = (CACurrentMediaTime() - sent) * 1000
                self?.lock.withLock { self?.pings.append(latency) }
            }
        }
        timer.resume()
        self.timer = timer
    }

    func stop() { timer?.cancel() }

    private func cpuSeconds() -> Double {
        var info = thread_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count) }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Double(info.user_time.seconds + info.system_time.seconds) + Double(info.user_time.microseconds + info.system_time.microseconds) / 1_000_000
    }

    /// Main-thread CPU ms since the last call, and the pings since then.
    func take() -> (cpuMs: Double, ping: [Double]) {
        let cpu = cpuSeconds()
        defer { lastCPU = cpu }
        let taken = lock.withLock { () -> [Double] in defer { pings.removeAll() }; return pings }
        return ((cpu - lastCPU) * 1000, taken)
    }
}

/// The fake Mac: a cmux-tui daemon for surface 1 on two channels (attach and
/// input lane). Output events go out on the attach channel at a fixed byte
/// rate; each `send` is echoed there, behind the output already queued, as a
/// real PTY's echo would be.
final class FloodDaemon: @unchecked Sendable {
    let corpus: Data
    let bytesPerSecond: Double
    let chunk: Int
    let topline: Bool
    var probe: TerminalBenchProbe?
    /// The attach channel output goes out on: the newest one the fake answered an attach on.
    var main: FloodChannel { channelLock.withLock { attachChannel } }
    private var attachChannel: FloodChannel
    private let channelLock = NSLock()
    /// Every attach channel opened (history mode opens one per attach, as the phone's link does).
    private var opened: [FloodChannel] = []
    let lane: FloodChannel
    /// Rows of scrollback the Mac held before the phone attached (0: none, and no history answers).
    let historyRows: Int
    /// How long each answer waits (a link's round trip), seconds.
    let linkDelay: Double
    private let link = DispatchQueue(label: "flood-bench.link")
    private var history: [[String: Any]] = []
    private let started = CACurrentMediaTime()
    private let lock = NSLock()
    private var emitted = 0
    private var corpusOffset = 0
    private var flooding = false
    private var timer: DispatchSourceTimer?
    private var floodStart: CFTimeInterval = 0
    private var floodEmitted = 0
    private var topTick = 0
    /// Rows of the agent CLI's live area (0: not the agent workload).
    let agentLiveRows: Int
    /// The agent CLI's renders a second.
    let agentHz: Int
    /// A program printing in bursts, not an agent CLI's screen (`AgentScreen.plain`).
    let agentStream: Bool
    private let agentLock = NSLock()
    private var agentScreen = AgentScreen()
    /// The fake PTY's grid, columns and rows (agent workload).
    private var agentGridNow: [Int] = [80, 40]
    /// The rest of a frame that reaches the phone in pieces (`AgentScreen.throughRegion`), one a render.
    private var agentPieces: [String] = []

    var emittedTotal: Int { lock.withLock { emitted } }

    init(corpus: Data, bytesPerSecond: Double, chunk: Int, topline: Bool, agentLiveRows: Int = 0, agentLines: Int = 0,
         agentHz: Int = 0, agentCodex: Bool = false, agentWide: Bool = false, agentStream: Bool = false, historyRows: Int = 0,
         linkDelay: Double = 0) {
        self.agentStream = agentStream && agentLiveRows > 0
        self.historyRows = agentLiveRows > 0 ? max(0, historyRows) : 0
        self.linkDelay = max(0, linkDelay)
        self.agentLiveRows = agentLiveRows
        self.agentHz = agentHz > 0 ? agentHz : 30
        self.corpus = corpus.isEmpty ? FloodDaemon.generatedCorpus() : corpus
        self.bytesPerSecond = bytesPerSecond
        self.chunk = chunk
        self.topline = topline
        let first = FloodChannel(id: 1)
        attachChannel = first
        lane = FloodChannel(id: 2)
        first.onSend = { [weak self, weak first] line in self?.request(line, on: first) }
        lane.onSend = { [weak self] line in self?.request(line, on: self?.lane) }
        agentScreen.linesPerRender = max(0, agentLines)
        agentScreen.throughRegion = agentCodex
        agentScreen.wide = agentWide
        agentScreen.plain = self.agentStream
        if self.historyRows > 0 {
            // The session as it was before the phone opened it: its rows are the Mac's alone.
            agentScreen.keepsHistory = true
            if self.agentStream {
                agentScreen.streamed(lines: self.historyRows)
            } else {
                agentScreen.write(lines: self.historyRows)
                _ = agentScreen.redraw(rows: agentLiveRows)
            }
        }
    }

    /// The channel of the next attach. A fake with history opens one per attach, as the phone's
    /// link does: an older fetch is a second attach beside the first, which closes once the new
    /// one is answered. Without history, the one channel the bench always had.
    func openAttach() -> FloodChannel {
        guard historyRows > 0 else { return main }
        let channel = FloodChannel(id: 1)
        channel.onSend = { [weak self, weak channel] line in self?.request(line, on: channel) }
        channelLock.withLock { opened.append(channel) }
        return channel
    }

    /// The input lane of the next attach (its own channel per attach with history, as `openAttach`).
    func openLane() -> FloodChannel {
        guard historyRows > 0 else { return lane }
        let channel = FloodChannel(id: 2)
        channel.onSend = { [weak self, weak channel] line in self?.request(line, on: channel) }
        channelLock.withLock { opened.append(channel) }
        return channel
    }

    /// Every attach and resize the fake answered: seconds since launch, what was asked, what went back.
    func historyLog() -> [[String: Any]] { channelLock.withLock { history } }

    private func note(_ entry: [String: Any]) {
        var entry = entry
        entry["t"] = ((CACurrentMediaTime() - started) * 1000).rounded() / 1000
        channelLock.withLock { history.append(entry) }
    }

    /// An answer on its way back: now, or after the link's round trip (in order).
    private func answer(_ body: @escaping @Sendable () -> Void) {
        if linkDelay > 0 { link.asyncAfter(deadline: .now() + linkDelay, execute: body) } else { link.async(execute: body) }
    }

    private static func jsonLine(_ object: [String: Any]) -> Data {
        var data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        data.append(0x0A)
        return data
    }

    /// 999-column lines (the input-lane flood) and a colored build log.
    static func generatedCorpus() -> Data {
        var text = ""
        for index in 0..<400 {
            if index % 4 == 0 {
                text += "\u{1B}[1;32m   Compiling\u{1B}[0m cmux-mobile-crate-\(index) v0.\(index % 9).\(index % 7) (/Users/dev/src/mobile/crates/cmux-mobile-crate-\(index))\r\n"
            } else {
                text += String(repeating: "y", count: 999) + "\r\n"
            }
        }
        return Data(text.utf8)
    }

    private func output(_ data: Data) -> Data { outputEvent(data).line }

    /// An output event line, and the session byte offset its bytes end at.
    private func outputEvent(_ data: Data) -> (line: Data, end: Int) {
        let end = lock.withLock { emitted += data.count; return emitted + 2 } // + the session's reset (ESC c)
        var line = try! JSONSerialization.data(withJSONObject: ["event": "output", "surface": 1, "data": data.base64EncodedString()], options: [.sortedKeys])
        line.append(0x0A)
        return (line, end)
    }

    private func request(_ line: Data, on channel: FloodChannel?) {
        guard let channel, let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let id = object["id"] as? String, let cmd = object["cmd"] as? String else { return }
        func reply() -> Data {
            var data = try! JSONSerialization.data(withJSONObject: ["id": id, "ok": true, "data": [String: Any]()], options: [.sortedKeys])
            data.append(0x0A)
            return data
        }
        if historyRows > 0, historyRequest(cmd, object, on: channel, reply: reply()) { return }
        switch cmd {
        case "attach-surface":
            // The agent workload answers like a Mac that takes the phone's size (a pane the phone
            // sized, or Fit to Phone): its grid is the one the attach asks for. A grid the phone did
            // not ask for is held until the claim brings its own back (TerminalReclaimHold), and the
            // fake never brings it back, so the agent's output would wait there for the whole run.
            let agentGrid = agentLiveRows > 0 ? (object["cols"] as? Int).flatMap { cols in (object["rows"] as? Int).map { (cols, $0) } } : nil
            agentLock.withLock {
                agentGridNow = agentGrid.map { [$0.0, $0.1] } ?? [80, 40]
                agentScreen.columns = agentGridNow[0]
                agentScreen.gridRows = agentGridNow[1]
            }
            var state = try! JSONSerialization.data(withJSONObject: [
                "event": "vt-state", "surface": 1, "cols": agentGrid?.0 ?? 80, "rows": agentGrid?.1 ?? 40,
                "data": Data("flood bench\r\n$ ".utf8).base64EncodedString(),
            ], options: [.sortedKeys])
            state.append(0x0A)
            lock.withLock { emitted += "flood bench\r\n$ ".utf8.count }
            channel.push([state, reply()])
        case "resize-surface" where agentLiveRows > 0:
            // The phone's size claim: the Mac's PTY takes it and replays its screen at that grid.
            channel.push([reply()])
            guard let cols = object["cols"] as? Int, let rows = object["rows"] as? Int else { break }
            agentLock.withLock {
                // The lease refresh claims the same size again: the PTY does not resize.
                guard agentGridNow != [cols, rows] else { return }
                agentGridNow = [cols, rows]
                agentScreen.columns = cols
                agentScreen.gridRows = agentGridNow[1]
                agentScreen.forgetDrawn()
                let replay = Data(agentScreen.redraw(rows: agentLiveRows).utf8)
                lock.withLock { emitted += replay.count + 2 }
                guard var resized = try? JSONSerialization.data(withJSONObject: [
                    "event": "resized", "surface": 1, "cols": cols, "rows": rows, "replay": replay.base64EncodedString(),
                ], options: [.sortedKeys]) else { return }
                resized.append(0x0A)
                main.push([resized])
            }
        case "send":
            channel.push([reply()])
            if agentLiveRows > 0, let bytes = (object["bytes"] as? String).flatMap({ Data(base64Encoded: $0) }) {
                // An agent CLI echoes a key by redrawing its live area with the key in its box.
                agentLock.withLock {
                    agentScreen.type(bytes)
                    let (echoLine, end) = outputEvent(Data(agentScreen.redraw(rows: agentLiveRows).utf8))
                    probe?.echo(count: bytes.count, endingAt: end)
                    main.push([echoLine])
                }
            } else if let bytes = (object["bytes"] as? String).flatMap({ Data(base64Encoded: $0) }) {
                // The echo, behind the output already queued on the attach channel.
                let (echoLine, end) = outputEvent(bytes)
                probe?.echo(count: bytes.count, endingAt: end)
                main.push([echoLine])
            }
        default:
            channel.push([reply()])
        }
    }

    /// The requests a Mac with history answers its own way (`historyRows` > 0); false for the rest.
    private func historyRequest(_ cmd: String, _ object: [String: Any], on channel: FloodChannel, reply: Data) -> Bool {
        switch cmd {
        case "set-client-info":
            // A phone that declares the window gets its resizes' replays cut to it.
            if (object["capabilities"] as? [String] ?? []).contains("attach-replay-history-window-v1") {
                agentLock.withLock { declaresWindow = true }
            }
            answer { channel.push([reply]) }
        case "identify":
            let id = object["id"] as? String ?? ""
            let identified = Self.jsonLine(["id": id, "ok": true, "data": ["capabilities": [
                "attach-initial-size", "attach-replay-history-rows-v1", "attach-replay-history-window-v1",
            ] + (Self.answersButtons ? ["send-expect-agent-v1"] : [])]])
            answer { channel.push([identified]) }
        case "attach-surface":
            let asked = object["replay_history_rows"] as? Int
            let grid = (object["cols"] as? Int).flatMap { cols in (object["rows"] as? Int).map { [cols, $0] } }
            answer { [self] in
                agentLock.withLock {
                    if let grid {
                        agentGridNow = grid
                        agentScreen.columns = grid[0]
                        agentScreen.gridRows = agentGridNow[1]
                    }
                    windowRows = asked
                    agentPieces.removeAll()
                    let replay = agentScreen.replay(historyRows: asked, screenRows: agentGridNow[1], liveRows: agentLiveRows)
                    let data = Data(replay.text.utf8)
                    var state: [String: Any] = ["event": "vt-state", "surface": 1, "cols": agentGridNow[0], "rows": agentGridNow[1],
                                                "data": data.base64EncodedString()]
                    if asked != nil { state["history_rows_omitted"] = replay.omitted }
                    lock.withLock { emitted += data.count }
                    note(["cmd": "attach", "asked": asked ?? -1, "sentRows": replay.rows, "omitted": replay.omitted, "bytes": data.count,
                          "sized": grid != nil])
                    channel.push([Self.jsonLine(state), reply])
                    // Output goes to the new attach from here on, behind its replay.
                    channelLock.withLock { attachChannel = channel }
                }
            }
        case "resize-surface":
            let cols = object["cols"] as? Int, rows = object["rows"] as? Int
            answer { [self] in
                channel.push([reply])
                guard let cols, let rows else { return }
                agentLock.withLock {
                    // The lease refresh claims the same size again: the PTY does not resize.
                    guard agentGridNow != [cols, rows] else { return }
                    agentGridNow = [cols, rows]
                    agentScreen.columns = cols
                    agentScreen.gridRows = agentGridNow[1]
                    // The whole history, as the daemon replays a resize; the window for a phone that declared it.
                    let window = declaresWindow ? windowRows : nil
                    agentPieces.removeAll()
                    let replay = agentScreen.replay(historyRows: window, screenRows: rows, liveRows: agentLiveRows)
                    let data = Data(replay.text.utf8)
                    var resized: [String: Any] = ["event": "resized", "surface": 1, "cols": cols, "rows": rows,
                                                  "replay": data.base64EncodedString()]
                    if window != nil { resized["history_rows_omitted"] = replay.omitted }
                    lock.withLock { emitted += data.count + 2 }
                    note(["cmd": "resize", "cols": cols, "rows": rows, "sentRows": replay.rows, "omitted": replay.omitted,
                          "bytes": data.count, "window": window ?? -1])
                    main.push([Self.jsonLine(resized)])
                }
            }
        case "send" where object["text"] is String:
            // The composer's draft, pasted and submitted by the Mac: the agent takes it out of its box.
            answer { [self] in
                channel.push([reply])
                agentLock.withLock {
                    note(["cmd": "send-text"])
                    agentScreen.type(Data([0x0D]))
                    main.push([output(Data(agentScreen.redraw(rows: agentLiveRows).utf8))])
                }
            }
        case "clear-history":
            answer { [self] in
                channel.push([reply])
                agentLock.withLock {
                    agentPieces.removeAll()
                    agentScreen.clearHistory()
                    // The daemon's erase: every row scrolled off the screen from its last one, then the scrollback.
                    let rows = agentGridNow[1]
                    let erase = "\u{1B}[\(rows);1H" + String(repeating: "\u{1B}D", count: rows) + "\u{1B}[3J\u{1B}[H"
                    note(["cmd": "clear"])
                    main.push([output(Data((erase + agentScreen.redraw(rows: agentLiveRows)).utf8))])
                }
            }
        default:
            return false
        }
        return true
    }

    static var answersButtons: Bool { UserDefaults.standard.bool(forKey: "CmuxMobileFloodBenchButtons") }

    /// The phone declared `attach-replay-history-window-v1`, and the rows its last attach asked for.
    private var declaresWindow = false
    private var windowRows: Int?

    /// A long session's history: `rows` lines of the agent's tool output, as fast as the phone reads them.
    /// Returns the bytes it sent.
    @discardableResult
    func prefill(rows: Int) -> Int {
        guard agentLiveRows > 0 else { return 0 }
        var left = rows
        var bytes = 0
        while left > 0 {
            let batch = min(left, 400)
            left -= batch
            agentLock.withLock {
                agentScreen.write(lines: batch)
                let render = Data(agentScreen.redraw(rows: agentLiveRows).utf8)
                bytes += render.count
                main.push([output(render)])
            }
        }
        return bytes
    }

    func startFlood() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "flood-bench.daemon", qos: .userInitiated))
        timer.schedule(deadline: .now(), repeating: .milliseconds(agentStream ? 4 : agentLiveRows > 0 ? max(1, 1000 / agentHz) : topline ? 10 : 2))
        floodStart = CACurrentMediaTime()
        floodEmitted = 0
        timer.setEventHandler { [weak self] in self?.tick() }
        lock.withLock { flooding = true }
        timer.resume()
        self.timer = timer
    }

    func stopFlood() {
        lock.withLock { flooding = false }
        timer?.cancel()
        timer = nil
    }

    private func tick() {
        guard lock.withLock({ flooding }) else { return }
        if agentStream {
            agentLock.withLock {
                let lines = agentScreen.stream(at: CACurrentMediaTime())
                if !lines.isEmpty { main.push([output(Data(lines.utf8))]) }
            }
            return
        }
        if agentLiveRows > 0 {
            agentLock.withLock {
                if !agentPieces.isEmpty {
                    main.push([output(Data(agentPieces.removeFirst().utf8))])
                    return
                }
                agentScreen.advance()
                agentPieces = agentScreen.render(rows: agentLiveRows)
                main.push([output(Data(agentPieces.removeFirst().utf8))])
            }
            return
        }
        if topline {
            // `printf '\e[H...'` 100 times a second: the top row rewritten in place.
            topTick += 1
            let text = "\u{1B}7\u{1B}[1;1H\u{1B}[2K\u{1B}[7m tick \(topTick) \(CACurrentMediaTime()) \u{1B}[0m\u{1B}8"
            main.push([output(Data(text.utf8))])
            return
        }
        let due = Int((CACurrentMediaTime() - floodStart) * bytesPerSecond) - floodEmitted
        var lines: [Data] = []
        var remaining = due
        while remaining >= chunk {
            var piece = Data()
            while piece.count < chunk {
                let take = min(chunk - piece.count, corpus.count - corpusOffset)
                piece.append(corpus[corpus.startIndex + corpusOffset ..< corpus.startIndex + corpusOffset + take])
                corpusOffset = (corpusOffset + take) % corpus.count
            }
            lines.append(output(piece))
            floodEmitted += chunk
            remaining -= chunk
        }
        if !lines.isEmpty { main.push(lines) }
    }
}

/// The screen of an agent CLI drawn the way Claude Code's renderer (Ink's log-update) draws
/// it: each render erases the rows it wrote last time (`ESC [2K` and `ESC [1A` per row) and
/// writes the live area again: a spinner, the reply streaming in, the input box with what
/// was typed, a hint row. A finished paragraph is written once above the live area, where
/// it scrolls up with the rest of the transcript.
struct AgentScreen {
    private var typed = ""
    private var reply: [String] = []
    private var tick = 0
    private var paragraph = 0
    /// Rows the last render wrote (its trailing newline included).
    private var drawn = 0
    /// A busy agent: lines of tool output written above the live area on every render.
    var linesPerRender = 0
    /// The grid's columns. The status row is cut to them, as an agent's is: a row that wrapped
    /// would take two rows where the erase counts one, and leave a copy in the scrollback on
    /// every render (iPhone 16e, 51 columns).
    var columns = 80
    private var linesDue = 0
    private var line = 0
    /// The Mac's scrollback is kept (`FloodDaemon.historyRows`): every line written above the live area, oldest first.
    var keepsHistory = false
    private(set) var history: [String] = []
    /// Codex CLI's way (`-CmuxMobileFloodBenchAgentStyle codex`): the live area on the screen's
    /// last rows, drawn with absolute moves; lines above it inserted through a scroll region.
    var throughRegion = false
    /// The grid's rows.
    var gridRows = 40
    /// A build log's lines (`-CmuxMobileFloodBenchAgentStyle wide`): each wraps to three rows at a
    /// phone's width, and the history is counted in rows.
    var wide = false
    private static let steps = ["parse", "lint", "index", "write", "fetch", "render", "merge", "cache", "diff", "layout", "check", "build"]

    /// The cells a line takes (its escape sequences take none).
    private static func cells(_ line: String) -> Int {
        var count = 0
        var escape = false
        for scalar in line.unicodeScalars {
            if escape {
                if scalar != "[", (0x40...0x7E).contains(scalar.value) { escape = false }
            } else if scalar == "\u{1B}" {
                escape = true
            } else {
                count += 1
            }
        }
        return count
    }

    /// The rows a line takes at the grid's width.
    private func rows(of line: String) -> Int {
        max(1, (Self.cells(line) + max(1, columns) - 1) / max(1, columns))
    }
    private var regionFrames = 0
    private var primed = false
    /// A program that prints lines at the prompt's place and draws no live area (`stream`).
    var plain = false
    /// When the stream's next line is due, the lines left in its burst, the lines so far.
    private var streamDue = 0.0
    private var streamLeft = 0
    private var streamCount = 0
    private var streamSeed: UInt64 = 0x9E37_79B9_7F4A_7C15

    /// The next of the stream's choices, below `count`: the same ones on every run (SplitMix64).
    private mutating func pick(_ count: Int) -> Int {
        streamSeed &+= 0x9E37_79B9_7F4A_7C15
        var z = streamSeed
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return Int((z ^ (z >> 31)) % UInt64(count))
    }

    private static let streamWords = "build test lint compile link resolve fetch cache render layout parse index merge diff patch scan check write read"
        .split(separator: " ").map(String.init)

    /// The stream's next line, with its burst's heading first when it starts one; then when the
    /// line after it is due, seconds on.
    private mutating func streamLine() -> (text: String, gap: Double) {
        var text = ""
        if streamLeft == 0 {
            streamLeft = [3, 6, 6, 12, 40, 120][pick(6)]
            let word = Self.streamWords[pick(Self.streamWords.count)]
            let heading = "\u{1B}[1m\u{25CF} Running step \(streamCount / 50 + 1) (\(word))\u{1B}[0m"
            if keepsHistory { history += ["", heading] }
            text += "\r\n" + heading + "\r\n"
        }
        streamCount += 1
        streamLeft -= 1
        let module = pick(40), file = pick(12), ms = 1 + pick(900), words = 2 + pick(8)
        var line = "  \(String(format: "%07d", streamCount))  \u{1B}[32mok\u{1B}[0m  Sources/Module\(module)/File\(file).swift  "
        line += String(format: "%4d", ms) + " ms "
        for _ in 0..<words { line += " " + Self.streamWords[pick(Self.streamWords.count)] }
        if keepsHistory { history.append(line) }
        var gap = [0.004, 0.008, 0.016, 0.016, 0.03][pick(5)]
        if streamLeft == 0 { gap += [0.05, 0.2, 0.5, 1.2][pick(4)] }
        return (text + line + "\r\n", gap)
    }

    /// The lines of the stream that are due by `now`, as the bytes the program writes.
    mutating func stream(at now: Double) -> String {
        if streamDue == 0 { streamDue = now }
        var out = ""
        var lines = 0
        while now >= streamDue, lines < 64 {
            let next = streamLine()
            out += next.text
            streamDue += next.gap
            lines += 1
        }
        // A stalled timer does not owe its lines: the stream goes on from now.
        if now >= streamDue { streamDue = now }
        return out
    }

    /// `lines` lines of the stream, written before the phone opened the session.
    mutating func streamed(lines: Int) {
        for _ in 0..<lines { _ = streamLine() }
    }

    /// The rows each history line takes at `wrappedAt` columns (the stream's lines wrap).
    private var wrapped: [Int] = []
    private var wrappedAt = 0

    /// The rows each history line takes at the grid's width now (a line's styling takes none).
    private mutating func wrappedRows() -> [Int] {
        if wrappedAt != columns {
            wrappedAt = columns
            wrapped.removeAll(keepingCapacity: true)
        }
        let width = max(1, columns)
        while wrapped.count < history.count {
            var shown = 0
            var escaped = false
            for scalar in history[wrapped.count].unicodeScalars {
                if escaped {
                    if scalar.properties.isAlphabetic { escaped = false }
                } else if scalar.value == 0x1B {
                    escaped = true
                } else {
                    shown += 1
                }
            }
            wrapped.append(max(1, (shown + width - 1) / width))
        }
        return wrapped
    }

    /// A replay from a reset: the newest `historyRows` rows above the screen (nil: all of them),
    /// the rest of the screen's rows, then the live area. With the history rows it sent and left out.
    mutating func replay(historyRows: Int?, screenRows: Int, liveRows: Int) -> (text: String, rows: Int, omitted: Int) {
        forgetDrawn()
        // A long session's screen is full: its newest lines above the live area as it is drawn now
        // (counted at the live area's most rows, the replay left rows under the prompt empty, and a
        // page the screen did not fill).
        let live = plain ? 0 : throughRegion ? min(liveRows, screenRows - 1) : liveLines(rows: liveRows).lines.count
        let screen = max(0, screenRows - live - 1)
        var kept = min(history.count, historyRows.map { $0 + screen } ?? history.count)
        var omitted = history.count - kept
        var sent = kept
        if wide {
            // In rows, as the daemon counts what it sends and what it leaves out: a line here is three.
            let wanted = historyRows.map { $0 + screen } ?? Int.max
            kept = 0
            sent = 0
            for line in history.reversed() {
                guard sent < wanted else { break }
                sent += rows(of: line)
                kept += 1
            }
            omitted = history.prefix(history.count - kept).reduce(0) { $0 + rows(of: $1) }
        }
        if plain {
            // The stream's lines wrap: the newest lines that fill the rows asked for, and what is
            // left out counted in rows, as the daemon counts it.
            let each = wrappedRows()
            if let historyRows {
                var left = historyRows + screen
                kept = 0
                while kept < each.count, left > 0 {
                    left -= each[each.count - 1 - kept]
                    kept += 1
                }
            }
            omitted = each.prefix(each.count - kept).reduce(0, +)
            sent = each.suffix(kept).reduce(0, +)
        }
        var out = history.suffix(kept).joined(separator: "\r\n")
        if kept > 0 { out += "\r\n" }
        // (Codex's live area is drawn on the screen's last rows: the history scrolls clear of them.)
        if throughRegion { out += String(repeating: "\r\n", count: max(0, min(liveRows, screenRows - 1) - 1)) }
        out += redraw(rows: liveRows)
        return (out, sent, omitted)
    }

    /// Rows the cursor was left above the end of the last render (it waits in the input box,
    /// as Claude Code's does, with the box's bottom edge and the hint row below it).
    private var parkedAbove = 0
    private static let words = ("Looking at `TerminalSurfaceView.swift`, the keystroke path runs **insertText** on the main "
        + "thread and hands the bytes to the session. The reply streams while you type, so every frame redraws "
        + "the live area: the spinner, these lines and the input box below. Next I'll read `pumpOutput` and the "
        + "present handler to see what else runs per frame, then measure it.").split(separator: " ").map(String.init)

    mutating func type(_ bytes: Data) {
        for byte in bytes {
            switch byte {
            case 0x7F, 0x08: if !typed.isEmpty { typed.removeLast() }
            case 0x0D, 0x0A: typed = ""
            case 0x20...0x7E: typed.append(Character(UnicodeScalar(byte)))
            default: break
            }
        }
    }

    /// The screen was replayed from a reset (a resize): nothing of the last render is left to erase.
    mutating func forgetDrawn() {
        drawn = 0
        parkedAbove = 0
    }

    /// The Mac cleared the terminal: no scrollback, and nothing of the last render on the screen.
    mutating func clearHistory() {
        history.removeAll()
        wrapped.removeAll()
        forgetDrawn()
    }

    /// `lines` more lines of tool output in the next render.
    mutating func write(lines: Int) {
        linesDue += lines
    }

    /// One streaming tick: a word or two more of the reply; every 1.5 s the paragraph is done.
    mutating func advance() {
        tick += 1
        linesDue += linesPerRender
        let word = Self.words[tick % Self.words.count]
        if reply.isEmpty || (reply.last?.count ?? 0) + word.count + 1 > 46 {
            reply.append(word)
        } else {
            reply[reply.count - 1] += " " + word
        }
    }

    /// The bytes of one render: the erase of the last one, a finished paragraph when due, the live area.
    mutating func redraw(rows: Int) -> String { render(rows: rows).joined() }

    /// One render, in the pieces it reaches the phone in (one, but for a cut `throughRegion` frame).
    mutating func render(rows: Int) -> [String] {
        // The rows this render writes above the live area.
        var above: [String] = []
        if tick > 0, tick % 45 == 0, !reply.isEmpty {
            paragraph += 1
            let text = "\u{1B}[1m\u{25CF}\u{1B}[22m " + reply.joined(separator: "\r\n  ").replacingOccurrences(of: "`", with: "")
            above += text.components(separatedBy: "\r\n") + [""]
            reply.removeAll()
        }
        // A busy agent's tool output (a diff, a build log): every line differs from its neighbours.
        while linesDue > 0 {
            linesDue -= 1
            line += 1
            let mark = line % 5 == 0 ? "\u{1B}[31m-\u{1B}[39m" : "\u{1B}[32m+\u{1B}[39m"
            if wide {
                // The line's number every 15 cells or fewer, so each row it wraps to names its line.
                let number = String(format: "%06d", line)
                let tokens = (0..<9).map { "\u{1B}[2m#\(number)\u{1B}[22m \(Self.steps[(line + $0 * 7) % Self.steps.count])" }
                above.append("\(mark) " + tokens.joined(separator: " "))
                continue
            }
            above.append("\(mark) \u{1B}[2m\(String(format: "%06d", line))\u{1B}[22m  let value\(line % 89) = compute(\(line &* 7919 % 10007), scale: \(line % 97))")
        }
        if keepsHistory { history += above }
        if plain { return [above.map { $0 + "\r\n" }.joined()] }
        if throughRegion { return regionRender(above: above, rows: rows) }
        // Back to the end of the last render, then erase it row by row upward.
        var out = parkedAbove > 0 ? "\u{1B}[\(parkedAbove)B\r" : ""
        for row in 0..<drawn {
            out += "\u{1B}[2K" + (row < drawn - 1 ? "\u{1B}[1A" : "")
        }
        if drawn > 0 { out += "\u{1B}[G" }
        out += above.map { $0 + "\r\n" }.joined()
        let (lines, shown) = liveLines(rows: rows)
        out += lines.joined(separator: "\r\n") + "\r\n"
        drawn = lines.count + 1
        // The cursor goes to the end of the typed text in the box: 3 rows up (the hint row, the
        // box's bottom edge, and the row after the last newline), after "│ > " and the text.
        parkedAbove = 3
        out += "\u{1B}[3A\u{1B}[\(5 + shown)G"
        return [out]
    }

    /// Codex CLI's frame: the lines above go in through a region from the screen's first row to
    /// the row above the live area (they scroll into the scrollback there), then the live area
    /// is drawn where it stands and the cursor put back in its box.
    private mutating func regionRender(above: [String], rows: Int) -> [String] {
        let live = max(1, min(rows, gridRows - 1))
        let top = gridRows - live
        let (lines, shown) = liveLines(rows: live)
        var area = ""
        for index in 0..<live {
            area += "\u{1B}[\(top + 1 + index);1H" + (index < lines.count ? lines[index] : "") + "\u{1B}[K"
        }
        area += "\u{1B}[\(top + 1 + max(0, lines.count - 3));\(5 + shown)H"
        var prime = ""
        if !primed, !keepsHistory, top >= 3 {
            // Codex's live area starts under the prompt and moves down as lines go in above it. Here
            // it stands on the last rows from the start, so the rows between are written once.
            for row in 3...top { prime += "\u{1B}[\(row);1H\u{1B}[2m\u{00B7} earlier output \(row - 2)\u{1B}[22m" }
        }
        primed = true
        guard !above.isEmpty else { return [prime + area] }
        let region = prime + "\u{1B}[1;\(top)r"
        let insert = "\u{1B}[\(top);1H" + above.map { "\r\n" + $0 + "\u{1B}[K" }.joined() + "\u{1B}[r"
        regionFrames += 1
        return regionFrames % 8 == 0 ? [region, insert, area] : [region + insert + area]
    }

    /// The live area's rows, and the length of the typed text shown in its box.
    private func liveLines(rows: Int) -> (lines: [String], shown: Int) {
        let spinner = ["\u{00B7}", "\u{2722}", "\u{2733}", "\u{2736}", "\u{273B}", "\u{273D}"][tick % 6]
        let status = String("(\(tick / 30)s \u{00B7} \u{2191} \(tick * 13) tokens \u{00B7} esc to interrupt)".prefix(max(0, columns - 13)))
        var lines = ["\u{1B}[38;5;174m\(spinner) Thinking\u{2026}\u{1B}[39m \u{1B}[2m\(status)\u{1B}[22m", ""]
        let replyRows = max(1, rows - 7)
        for (index, line) in reply.suffix(replyRows).enumerated() {
            let styled = line.replacingOccurrences(of: "**", with: "")
                .split(separator: "`", omittingEmptySubsequences: false).enumerated()
                .map { $0.offset % 2 == 1 ? "\u{1B}[38;5;153m\($0.element)\u{1B}[39m" : String($0.element) }.joined()
            lines.append((index == 0 ? "\u{1B}[1m\u{25CF}\u{1B}[22m " : "  ") + styled)
        }
        let box = 46
        let shown = String(typed.suffix(box - 4))
        lines += ["", "\u{1B}[2m\u{256D}" + String(repeating: "\u{2500}", count: box) + "\u{256E}\u{1B}[22m",
                  "\u{1B}[2m\u{2502}\u{1B}[22m > " + shown + String(repeating: " ", count: box - 3 - shown.count) + "\u{1B}[2m\u{2502}\u{1B}[22m",
                  "\u{1B}[2m\u{2570}" + String(repeating: "\u{2500}", count: box) + "\u{256F}\u{1B}[22m",
                  "  \u{1B}[2m? for shortcuts\u{1B}[22m"]
        return (lines, shown.count)
    }
}

/// An in-memory link channel: lines the app sends go to `onSend`; lines
/// pushed by the fake daemon come back from `receive`, one link frame each.
final class FloodChannel: LinkChannel, @unchecked Sendable {
    let id: UInt32
    var onSend: ((Data) -> Void)?
    private let lock = NSLock()
    private var queue: [Data] = []
    private var head = 0
    private var waiter: CheckedContinuation<Data?, any Error>?
    private var closed = false
    private var sendBuffer = Data()
    private var pushed = 0
    private var received = 0
    private var receiveCalls = 0

    init(id: UInt32) { self.id = id }

    /// Lines the fake daemon pushed, lines the app read, reads asked for, and the backlog.
    func counts() -> [String: Int] {
        lock.withLock { ["pushed": pushed, "received": received, "receiveCalls": receiveCalls, "backlog": queue.count - head] }
    }

    func send(_ data: Data) async throws {
        let lines: [Data] = lock.withLock {
            sendBuffer.append(data)
            var lines: [Data] = []
            while let newline = sendBuffer.firstIndex(of: 0x0A) {
                lines.append(Data(sendBuffer[sendBuffer.startIndex..<newline]))
                sendBuffer.removeSubrange(sendBuffer.startIndex...newline)
            }
            return lines
        }
        for line in lines { onSend?(line) }
    }

    func push(_ lines: [Data]) {
        let resume: (CheckedContinuation<Data?, any Error>, Data)? = lock.withLock {
            queue.append(contentsOf: lines)
            pushed += lines.count
            guard let waiter, head < queue.count else { return nil }
            self.waiter = nil
            let next = queue[head]
            head += 1
            received += 1
            compact()
            return (waiter, next)
        }
        if let (waiter, data) = resume { waiter.resume(returning: data) }
    }

    private func compact() {
        if head > 4096 {
            queue.removeFirst(head)
            head = 0
        }
    }

    func receive() async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            let ready: Data?? = lock.withLock {
                receiveCalls += 1
                if head < queue.count {
                    let next = queue[head]
                    head += 1
                    received += 1
                    compact()
                    return .some(next)
                }
                if closed { return .some(nil) }
                waiter = continuation
                return .none
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }

    /// The app closed this channel (a reattach, a stopped session).
    var isClosed: Bool { lock.withLock { closed } }

    func close(code: String, reason: String) async {
        let waiter: CheckedContinuation<Data?, any Error>? = lock.withLock {
            closed = true
            defer { self.waiter = nil }
            return self.waiter
        }
        waiter?.resume(returning: nil)
    }
}
#endif
