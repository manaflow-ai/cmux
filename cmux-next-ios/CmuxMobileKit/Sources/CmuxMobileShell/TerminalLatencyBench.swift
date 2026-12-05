// DEBUG builds only: the terminal latency bench never ships in Production.
#if os(iOS) && DEBUG
import CmuxMobileLive
import CmuxMobileTerminal
import CmuxMobileTransport
import Foundation

/// The terminal latency bench (`-cmux-mobile-demo terminal-bench -CmuxMobileLatencyTrace`, pair-e2e's
/// `Pair-E2E-Terminal-Bench` trailer, scripts/ci/cmux_next_pair_e2e.py): a real Mac's terminal over the real link,
/// timed at every hop of ``TerminalLatencyTrace``.
///
/// It only drives the terminal and records: the keys it typed (their uptimes), each phase's window and the
/// trace's events, written to `Documents/termbench/result.json`. Pairing keys with their echoes and the
/// statistics are the pair-e2e leg's (`terminal_bench_report` in scripts/ci/cmux_next_pair_e2e.py), so a
/// new question about a run needs no new app.
///
/// Phases, on the attached terminal's shell (no `~` in any command: it is the probe byte):
/// - `ping`: the link's own round trip, 20 times.
/// - `idle-echo`: `cat`, then one `~` every 250 ms; the kernel's echo is the shortest Mac-side answer there is.
/// - `flood`: 20 MB of `y` lines as fast as the Mac writes them, `~` typed every 200 ms meanwhile; frame marks
///   (`ESC ] 7777 ; <ms since 1970> BEL`) before and after.
/// - `redraw`, `redraw-color`: a full-screen program on the alternate screen redrawing every cell at 60 frames a
///   second for 5 s, each frame marked.
/// - `pager-step`, `pager-hold`: `less` on 300 000 lines, one page per key 20 times, then a key every 16 ms
///   for 3 s (a held key).
/// - `resize`: about 8 MB of history, then this view's grid two columns narrower and back, 3 times: each
///   grid change makes the Mac send `resized` with a replay of the whole history (a keyboard shown or
///   hidden, a rotation), which the phone resets its mirror to.
/// - `reattach`: the attach channel closed and attached again at once, 5 times.
@MainActor
struct TerminalLatencyBench {
    let model: TerminalModel
    let session: DaemonTerminalSession
    let link: LinkController
    let log: (String) -> Void

    private let trace = TerminalLatencyTrace.shared
    private var phases: [[String: Any]] = []

    init(model: TerminalModel, session: DaemonTerminalSession, link: LinkController, log: @escaping (String) -> Void) {
        self.model = model
        self.session = session
        self.link = link
        self.log = log
    }

    static let probe = "~"
    static let ctrlC = "\u{03}"
    static let ctrlU = "\u{15}"

    mutating func run(openedAt: Double, attachedAt: Double?) async -> URL? {
        let epochOffset = Date().timeIntervalSince1970 - TerminalLatencyTrace.now()
        session.traceLatency()
        trace.start()
        var result: [String: Any] = [
            "epoch_offset": epochOffset,
            "opened_at": openedAt,
            "attached_at": attachedAt.map { $0 as Any } ?? NSNull(),
            "path": pathDescription(),
            "model": model.debugState,
        ]
        result["pings"] = await pings()
        await setUp()
        await idleEcho()
        await flood()
        await redraw(name: "redraw", color: false)
        await redraw(name: "redraw-color", color: true)
        await pager()
        await resize()
        await reattach()
        result["path_after"] = pathDescription()
        let events = trace.stop()
        trace.trace(session: nil, channel: nil)
        result["phases"] = phases
        result["events"] = events.map { event -> [Any] in
            [event.stage.rawValue, event.time, event.bytes, event.probes, event.marks]
        }
        log("terminal-bench recorded \(events.count) events, \(phases.count) phases")
        return write(result)
    }

    // MARK: Phases

    private func pings() async -> [Double] {
        var rtts: [Double] = []
        guard let link = link.link else { return rtts }
        for _ in 0..<20 {
            let start = TerminalLatencyTrace.now()
            if (try? await link.ping()) != nil { rtts.append((TerminalLatencyTrace.now() - start) * 1000) }
            await pause(0.1)
        }
        return rtts
    }

    /// A plain prompt and the pager's file; `cat` waits for the idle keys.
    private mutating func setUp() async {
        type(Self.ctrlC)
        await pause(0.3)
        type("PS1='$ '; seq 1 300000 > \"$TMPDIR/termbench-seq.txt\"; clear\r")
        await quiet(0.5, within: 10)
    }

    private mutating func idleEcho() async {
        type("cat\r")
        await quiet(0.5, within: 5)
        let start = TerminalLatencyTrace.now()
        var keys: [Double] = []
        for index in 0..<60 {
            if index > 0, index % 20 == 0 {
                type(Self.ctrlU)
                await quiet(0.2, within: 2)
            }
            let echoes = trace.tally(.fed).probes
            keys.append(TerminalLatencyTrace.now())
            type(Self.probe)
            // Paced, never overlapping: the next key after this one's echo was handed to Ghostty and a frame.
            await presented(after: .fed, probes: echoes + 1, within: 3)
            await pause(0.25)
        }
        type(Self.ctrlC)
        await quiet(0.5, within: 5)
        phase("idle-echo", start: start, keys: keys)
    }

    private mutating func flood() async {
        type("clear\r")
        await quiet(0.5, within: 5)
        let start = TerminalLatencyTrace.now()
        let before = trace.tally(.main).probes
        let marks = trace.tally(.fed).marks
        // `; cat`: the keys typed during the flood stay in the terminal's line (echoed once, by the kernel),
        // never read back by the shell's line editor, which would draw them again; Ctrl-C drops them.
        // Bench branch: `-CmuxMobileBenchFloodMB N` (default 20) MiB of `y` lines.
        let asked = UserDefaults.standard.integer(forKey: "CmuxMobileBenchFloodMB")
        let mib = asked > 0 ? asked : 20
        type(#"perl -MTime::HiRes=time -e '$|=1;printf "\e]7777;%d\a",time*1000;$b="y\n" x 8192;print $b for 1..\#(mib * 64);printf "\e]7777;%d\a",time*1000'; cat"# + "\r")
        await pause(0.1)
        var keys: [Double] = []
        // Keys until the flood's end mark reached the screen (or 30 of them).
        while keys.count < 30, trace.tally(.fed).marks - marks < 2 {
            keys.append(TerminalLatencyTrace.now())
            type(Self.probe)
            await pause(0.2)
        }
        await quiet(1.0, within: 60)
        // The keys' echoes all arrived (each `~` the shell then reads as a line).
        await waitFor(within: 10) { trace.tally(.main).probes - before >= keys.count }
        type(Self.ctrlC)
        await quiet(0.3, within: 5)
        type("clear\r")
        await quiet(0.5, within: 10)
        phase("flood", start: start, keys: keys)
    }

    private mutating func redraw(name: String, color: Bool) async {
        let cell = color ? #"join("",map{"\e[3".($_%8)."m".chr(65+($i+$_)%26)}0..$c-1)."\e[0m""# : #"chr(65+$i%26) x $c"#
        let program = #"perl -MTime::HiRes=time,sleep -e '($r,$c)=split / /,`stty size`;chomp $c;$|=1;print "\e[?1049h\e[?25l";$t=time;$i=0;while(time-$t<5){$l="#
            + cell
            + #";$s=sprintf("\e]7777;%d\a\e[H",time*1000);$s.=$l."\r\n" for 1..$r-1;$s.=$l;print $s;$i++;sleep(1/60)}print "\e[?25h\e[?1049l"'"#
        let start = TerminalLatencyTrace.now()
        type(program + "\r")
        await pause(5.5)
        await quiet(0.5, within: 30)
        type("clear\r")
        await quiet(0.5, within: 5)
        phase(name, start: start, keys: [])
    }

    private mutating func pager() async {
        type("less -S \"$TMPDIR/termbench-seq.txt\"\r")
        await quiet(0.7, within: 10)
        var start = TerminalLatencyTrace.now()
        var keys: [Double] = []
        for _ in 0..<20 {
            let parsed = trace.tally(.gparsed).count
            keys.append(TerminalLatencyTrace.now())
            type("f")
            await presented(after: .gparsed, count: parsed + 1, within: 3)
            await quiet(0.1, within: 2)
        }
        phase("pager-step", start: start, keys: keys)
        start = TerminalLatencyTrace.now()
        keys = []
        while TerminalLatencyTrace.now() - start < 3 {
            keys.append(TerminalLatencyTrace.now())
            type("f")
            await pause(0.016)
        }
        await quiet(0.7, within: 30)
        phase("pager-hold", start: start, keys: keys)
        type("q")
        await quiet(0.5, within: 5)
    }

    private mutating func resize() async {
        type("clear; seq -f 'history line %06g ..........................................................................' 1 100000\r")
        await quiet(1.0, within: 120)
        guard let size = session.benchLastSize else { return log("terminal-bench resize: no size claimed") }
        for _ in 0..<3 {
            for columns in [size.columns - 2, size.columns] {
                let start = TerminalLatencyTrace.now()
                session.resize(columns: columns, rows: size.rows)
                await quiet(1.0, within: 60)
                phases.append(["name": "resize", "start": start, "end": TerminalLatencyTrace.now(), "keys": [Double](),
                               "columns": columns])
            }
        }
        log("terminal-bench phase resize")
    }

    private mutating func reattach() async {
        type("clear; seq 1 2000\r")
        await quiet(0.7, within: 10)
        for _ in 0..<5 {
            let start = TerminalLatencyTrace.now()
            session.benchDropAttachChannel()
            await waitFor(within: 0.5) { !session.isAttached }
            var attached: Double?
            if await waitFor(within: 20, every: 0.002, { session.isAttached }) { attached = TerminalLatencyTrace.now() }
            await quiet(0.7, within: 20)
            var row = ["name": "reattach", "start": start, "end": TerminalLatencyTrace.now(), "keys": [Double]()] as [String: Any]
            row["attached"] = attached.map { $0 as Any } ?? NSNull()
            phases.append(row)
            // Bench branch: reattaches more than 5 s apart (`autoReattachCalm`), each a lone one.
            await pause(5.5)
        }
    }

    // MARK: Helpers

    private func type(_ text: String) {
        session.send(Data(text.utf8))
    }

    private mutating func phase(_ name: String, start: Double, keys: [Double]) {
        phases.append(["name": name, "start": start, "end": TerminalLatencyTrace.now(), "keys": keys])
        log("terminal-bench phase \(name) keys \(keys.count)")
    }

    private func pathDescription() -> String {
        if case .connected(let transport, let path, let rtt) = link.phase {
            return "\(transport) \(path.rawValue) rtt \(rtt.map(String.init) ?? "-")"
        }
        return "\(link.phase)"
    }

    /// Until a frame was presented after `stage` reached `probes` probe bytes or `count` events (at most `timeout`).
    private func presented(after stage: TerminalLatencyTrace.Stage, probes: Int? = nil, count: Int? = nil, within timeout: Double) async {
        guard await waitFor(within: timeout, every: 0.002, {
            let tally = trace.tally(stage)
            return tally.probes >= (probes ?? 0) && tally.count >= (count ?? 0)
        }) else { return }
        let at = trace.tally(stage).last
        await waitFor(within: timeout, every: 0.002) { trace.tally(.present).last >= at }
    }

    /// Until no output reached the session or Ghostty for `seconds` (at most `timeout`).
    private func quiet(_ seconds: Double, within timeout: Double) async {
        let deadline = TerminalLatencyTrace.now() + timeout
        while TerminalLatencyTrace.now() < deadline {
            let last = max(trace.tally(.main).last, trace.tally(.gparsed).last)
            let idle = TerminalLatencyTrace.now() - last
            if idle >= seconds { return }
            await pause(min(0.05, seconds - idle + 0.001))
        }
    }

    @discardableResult
    private func waitFor(within timeout: Double, every interval: Double = 0.01, _ condition: () -> Bool) async -> Bool {
        let deadline = TerminalLatencyTrace.now() + timeout
        while !condition() {
            if TerminalLatencyTrace.now() > deadline { return false }
            await pause(interval)
        }
        return true
    }

    private func pause(_ seconds: Double) async {
        try? await Task.sleep(for: .seconds(seconds))
    }

    private func write(_ result: [String: Any]) -> URL? {
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
        let directory = documents.appendingPathComponent("termbench", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("result.json")
        guard let data = try? JSONSerialization.data(withJSONObject: result) else {
            log("terminal-bench result not encodable")
            return nil
        }
        do {
            try data.write(to: url)
            return url
        } catch {
            log("terminal-bench result not written: \(error)")
            return nil
        }
    }
}
#endif
