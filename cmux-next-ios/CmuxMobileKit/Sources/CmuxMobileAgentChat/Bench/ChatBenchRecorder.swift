// DEBUG and Demo builds only: the chat engines bench's recorder (ChatEngineBenchUITests).
#if DEBUG && os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import CmuxMobileSupport
import Darwin
import Foundation
import os
import QuartzCore
import UIKit

/// Measures the agent chat on screen, whatever engine draws it (``ChatBench/probe``), in phases a
/// UI test names with Darwin notifications (`dev.cmux.mobile.rig.bench.<phase>`), and writes one JSON
/// result to `CMUX_MOBILE_CHAT_BENCH_OUT`.
///
/// Every phase records the display's frame intervals (hitch time a second, the longest frame), the
/// longest the main thread went without answering (a thread that pings it every 10 ms), half-screen
/// holes in the transcript, older pages that landed and memory. Some phases record more:
/// - `open` (started by the list rig as it pushes the chat): the first frame with rows, and when the
///   rows on screen stopped changing.
/// - `stream` (the recorder sends the bench prompt; the mock streams about 40 tokens a second with
///   tool cards opening and closing): how much the followed bottom moves against the composer.
/// - `streamReading`, `loadOlder`: how far the row a still reader reads moves (0 is the bar). In
///   `loadOlder` older pages wait until the test sends `release`, while the reader is still.
/// - `jump`: from Jump to Bottom to the transcript resting at its end.
/// - `keyboardOpen`, `composerGrow`, `keyboardClose` (the recorder ends editing): the composer against
///   the keyboard, and the newest row against the composer, frame by frame.
/// `idle` ends the phase, `clear` empties the composer, `finish` writes the result.
@MainActor
public final class ChatBenchRecorder {
    public private(set) static var shared: ChatBenchRecorder?

    /// Starts the recorder once, when `CMUX_MOBILE_CHAT_BENCH=1`.
    public static func startIfRequested() {
        guard shared == nil, ChatBenchSettings.shared.enabled else { return }
        let recorder = ChatBenchRecorder()
        shared = recorder
        recorder.start()
    }

    /// The chat is being pushed now: the open phase starts.
    public func openRequested() { begin("open") }

    static let phases = ["open", "stream", "streamReading", "jump", "keyboardOpen", "composerGrow", "keyboardClose", "fling", "loadOlder"]
    static let controls = ["idle", "release", "clear", "finish", "endEditing", "nearTop"]

    private let log = Logger(subsystem: "dev.cmux.mobile", category: "bench")
    private let settings = ChatBenchSettings.shared
    private let startedAt = Date()
    private let hangs = ChatBenchHangMeter()
    private var token: FrameClock.Token?
    private var window: Window?
    private var results: [ChatBenchPhaseResult] = []
    private var lastState: String?
    private var typing: Task<Void, Never>?
    /// The last phase that ended (the state line's `ended=`).
    private var lastEnded = "-"
    private var frameCount = 0
    private var peakMemoryMB = 0.0
    private var finished = false
    private weak var field: UIView?
    /// The keyboard phases' references: the composer's bottom with no keyboard, and its gap to the
    /// keyboard once up.
    private var pinnedGap: CGFloat?
    private var restFieldBottom: CGFloat?

    private func start() {
        hangs.start()
        // A main thread stuck 2 s or more records its stack beside the result (`<out>.stalls`), for the judge.
        if let out = settings.outputPath, ProcessInfo.processInfo.environment["CMUX_MOBILE_STALL_LOG"] == nil {
            setenv("CMUX_MOBILE_STALL_LOG", out + ".stalls", 1)
        }
        MainStallWatchdog.start()
        for name in Self.phases + Self.controls {
            ChatBenchSignals.observe("bench.\(name)") { [weak self] in self?.signal(name) }
        }
        let engine = self.engine
        log.notice("CMUX_CHAT_BENCH recorder started engine=\(engine, privacy: .public)")
    }

    private var engine: String {
        ChatEngines.selected(UserDefaults.standard.string(forKey: DevSwitch.chatEngine.key) ?? DevSwitch.chatEngine.defaultValue)
    }

    // MARK: Phases

    private func signal(_ name: String) {
        guard !finished else { return }
        log.notice("CMUX_CHAT_BENCH signal \(name, privacy: .public)")
        defer {
            let probe = ChatBench.probe
            if !finished { updateState(probe: probe, moving: probe?.benchIsUserMoving ?? false, rows: window?.lastRows ?? -1, phase: window?.phase ?? "-") }
        }
        switch name {
        case "idle":
            end()
        case "release":
            if ChatBenchFixture.releaseHeld() {
                window?.pagesReleased += 1
                // The page applies on this turn; its frames are measured from the next one.
                window?.quietFrames = 1
            } else {
                window?.notes.append("release: no page was waiting")
            }
        case "clear":
            typing?.cancel()
            ChatBench.surface?.text = ""
        case "endEditing":
            // Between phases (the test's keyboard warm-up): no phase starts.
            Self.keyWindow()?.endEditing(true)
        case "nearTop":
            // To the oldest row loaded with no finger: the engine asks for the page before it there. The move
            // is the bench's, not the reader's: the drift meter picks its row again after it.
            if let probe = ChatBench.probe {
                for _ in 0..<400 where probe.benchScroll(by: -4000) != 0 {}
                if var w = window {
                    w.anchor = nil
                    w.quietFrames = max(w.quietFrames, 3)
                    window = w
                }
            } else {
                window?.notes.append("nearTop: no probe attached")
            }
        case "finish":
            end()
            finish()
        default:
            begin(name)
        }
    }

    private func begin(_ phase: String) {
        end()
        var next = Window(phase: phase, start: CACurrentMediaTime(), pagesAtStart: ChatBenchFixture.pagesDelivered)
        next.countersAtStart = ChatBench.probe?.benchCounters ?? [:]
        switch phase {
        case "stream":
            if let store = ChatBench.store {
                store.send(prompt: ChatBenchFixture.streamPrompt)
            } else {
                next.notes.append("no chat store registered: nothing streamed")
            }
        case "loadOlder":
            ChatBenchFixture.holdsPages = true
        case "keyboardClose":
            Self.keyWindow()?.endEditing(true)
        case "composerGrow":
            // Typed by the recorder, four characters every 50 ms: XCTest's typeText queries the app's whole
            // accessibility tree on its main thread between keys, which the phase would measure as the engine's.
            typing?.cancel()
            typing = Task { @MainActor in
                let text = ChatBenchFixture.composerText
                var index = text.startIndex
                while index < text.endIndex, !Task.isCancelled, let surface = ChatBench.surface {
                    let end = text.index(index, offsetBy: 4, limitedBy: text.endIndex) ?? text.endIndex
                    surface.text += String(text[index..<end])
                    index = end
                    try? await Task.sleep(for: .milliseconds(50))
                }
            }
        default:
            break
        }
        window = next
        if token == nil { token = FrameClock.shared.subscribe { [weak self] in self?.tick($0) } }
        // A display link made before the app was active can stay silent: start it again if this phase sees no frame.
        let started = next.start
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self, let w = self.window, w.start == started, w.lastTimestamp == nil else { return }
            self.log.notice("CMUX_CHAT_BENCH \(w.phase, privacy: .public): no frame in 0.5 s, display link restarted")
            self.window?.notes.append("no frame in the first 0.5 s: display link restarted")
            FrameClock.shared.restartLink()
        }
    }

    private func end() {
        guard let w = window else { return }
        window = nil
        if let token { FrameClock.shared.unsubscribe(token) }
        token = nil
        if w.phase == "loadOlder" { ChatBenchFixture.holdsPages = false }
        let result = summarize(w, end: CACurrentMediaTime())
        results.append(result)
        log.notice("CMUX_CHAT_BENCH phase \(result.line, privacy: .public)")
        appendLog("phase " + result.line)
        let probe = ChatBench.probe
        updateState(probe: probe, moving: probe?.benchIsUserMoving ?? false, rows: w.lastRows, phase: "-", ended: w.phase)
    }

    // MARK: Frames

    private func tick(_ tick: FrameClock.Tick) {
        guard var w = window else { return }
        if tick.nominal > 0.001 { w.expected = tick.nominal }
        if let last = w.lastTimestamp { w.intervals.append(tick.timestamp - last) }
        w.lastTimestamp = tick.timestamp
        frameCount += 1
        if frameCount % 30 == 0 {
            let mb = Self.footprintMB()
            w.memoryPeakMB = max(w.memoryPeakMB, mb)
            peakMemoryMB = max(peakMemoryMB, mb)
        }
        guard let win = Self.keyWindow() else {
            window = w
            return
        }
        let probe = ChatBench.probe
        let field = composerField(in: win)
        // The expanded field is a UIKit view, drawn frame by frame; the collapsed "Reply to" capsule is SwiftUI, with
        // no view of its own: then the composer's top is the bottom stack's, as the chat reports it (keyboard down).
        var fieldRect = field.map { MobileKeyboardProbe().onScreen($0, in: win) }
        if fieldRect == nil, let surface = ChatBench.surface, let maxY = surface.stackMaxY, let height = surface.stackHeight, height > 0 {
            let top = win.convert(CGPoint(x: 0, y: maxY - height), from: nil).y
            fieldRect = CGRect(x: 0, y: top, width: win.bounds.width, height: height)
        }
        let viewport = Self.viewport(win, composerTop: fieldRect?.minY)
        let rows = (probe?.benchVisibleRows(in: win) ?? []).filter {
            $0.frame.height > 0 && $0.frame.maxY > viewport.minY && $0.frame.minY < viewport.maxY
                && $0.frame.minX < win.bounds.maxX && $0.frame.maxX > win.bounds.minX
        }
        w.lastRows = rows.count
        if !rows.isEmpty {
            w.rowFrames += 1
            if Self.largestHole(rows, in: viewport) > viewport.height * 0.4 { w.holeFrames += 1 }
        }
        let moving = probe?.benchIsUserMoving ?? false
        let now = tick.timestamp
        switch w.phase {
        case "open":
            measureOpen(&w, rows: rows, now: now)
        case "stream":
            if let top = fieldRect?.minY, let newest = rows.map(\.frame.maxY).max() { w.bottomGaps.append(top - newest) }
        case "streamReading", "loadOlder":
            measureDrift(&w, rows: rows, viewport: viewport, moving: moving)
        case "jump":
            measureJump(&w, rows: rows, position: probe?.benchPosition ?? 0, now: now)
        case "keyboardOpen", "composerGrow", "keyboardClose":
            if let fieldRect {
                w.dock.append(DockSample(fieldBottom: fieldRect.maxY, fieldTop: fieldRect.minY,
                                         keyboardTop: MobileKeyboardProbe().drawnFrame(in: win)?.minY,
                                         rowBottom: rows.map(\.frame.maxY).max(),
                                         isField: field?.accessibilityIdentifier == ChatComposerField.accessibilityIdentifier
                                             && field?.window === win))
            }
        default:
            break
        }
        if frameCount % 10 == 0 {
            updateState(probe: probe, moving: moving, rows: rows.count, phase: w.phase)
        }
        window = w
        if w.done { end() }
    }

    private func measureOpen(_ w: inout Window, rows: [ChatBenchRow], now: CFTimeInterval) {
        if !rows.isEmpty {
            if w.firstRowsAt == nil { w.firstRowsAt = now }
            var hasher = Hasher()
            for row in rows {
                hasher.combine(row.id)
                hasher.combine(Int(row.frame.minY.rounded()))
            }
            let signature = hasher.finalize()
            if signature == w.signature {
                w.sameFrames += 1
            } else {
                w.signature = signature
                w.sameFrames = 0
                w.changedAt = now
                w.settledAt = nil
            }
            if w.sameFrames >= 15, w.settledAt == nil { w.settledAt = w.changedAt }
        }
        // Done a second after the rows settle, or after 8 s.
        if let settled = w.settledAt, now - settled > 1 { w.done = true }
        if now - w.start > 8 { w.done = true }
    }

    /// The row a still reader reads (across the upper third of the transcript) must not move: frames
    /// a finger, a coast or a bounce moves the transcript, and the frame a released page applies, are
    /// skipped, and the reader picks the row again after them.
    private func measureDrift(_ w: inout Window, rows: [ChatBenchRow], viewport: CGRect, moving: Bool) {
        if moving || w.quietFrames > 0 {
            w.quietFrames = max(0, w.quietFrames - 1)
            if moving { w.anchor = nil }
            return
        }
        if let anchor = w.anchor, let row = rows.first(where: { $0.id == anchor.id }) {
            w.stillFrames += 1
            let step = abs(row.frame.minY - anchor.y)
            let total = abs(row.frame.minY - anchor.origin)
            if step > 0.5 {
                w.driftFrames += 1
                if w.notes.count < 12 { w.notes.append(String(format: "row %@ moved %.1f pt in a still frame", row.id, step)) }
            }
            w.driftMax = max(w.driftMax, total)
            w.anchor = Anchor(id: row.id, y: row.frame.minY, origin: anchor.origin)
        } else {
            let line = viewport.minY + viewport.height / 3
            if let row = rows.first(where: { $0.frame.minY <= line && $0.frame.maxY > line }) ?? rows.first {
                if w.anchor != nil { w.anchorsLost += 1 }
                w.anchor = Anchor(id: row.id, y: row.frame.minY, origin: row.frame.minY)
            }
        }
    }

    /// Landed: the first of 5 frames in a row with the rows on screen unchanged, at the end.
    private func measureJump(_ w: inout Window, rows: [ChatBenchRow], position: CGFloat, now: CFTimeInterval) {
        guard w.landedAt == nil, let jumped = ChatBench.jumpedAt, jumped >= w.start else { return }
        var hasher = Hasher()
        for row in rows {
            hasher.combine(row.id)
            hasher.combine(Int(row.frame.minY.rounded()))
        }
        let signature = hasher.finalize()
        if position > 0.98, signature == w.signature {
            w.sameFrames += 1
            if w.sameFrames >= 5 { w.landedAt = w.changedAt }
        } else {
            w.signature = signature
            w.sameFrames = 0
            w.changedAt = now
        }
    }

    // MARK: Results

    private func summarize(_ w: Window, end: CFTimeInterval) -> ChatBenchPhaseResult {
        let stats = FrameIntervalStats(label: w.phase, intervals: w.intervals, expected: w.expected)
        let blocks = hangs.blocks(from: w.start, to: end)
        let memory = Self.footprintMB()
        peakMemoryMB = max(peakMemoryMB, memory)
        var result = ChatBenchPhaseResult(
            phase: w.phase, seconds: round2(end - w.start), frames: stats.frames,
            hitchMsPerSecond: round2(stats.hitchMsPerSecond), hitches: stats.hitches, droppedFrames: stats.droppedFrames,
            p95FrameMs: round2(stats.p95Ms), maxFrameMs: round2(stats.maxMs),
            maxMainBlockMs: round2(blocks.max() ?? 0), mainBlocksOver50ms: blocks.filter { $0 > 50 }.count,
            memoryEndMB: round2(memory), memoryPeakMB: round2(max(w.memoryPeakMB, memory)),
            holeFrames: w.holeFrames, framesWithRows: w.rowFrames,
            pagesLanded: ChatBenchFixture.pagesDelivered - w.pagesAtStart, notes: w.notes)
        let counters = ChatBench.probe?.benchCounters ?? [:]
        if !counters.isEmpty {
            var delta: [String: Double] = [:]
            for (name, value) in counters { delta[name] = round2(value - (w.countersAtStart[name] ?? 0)) }
            result.engine = delta
        }
        switch w.phase {
        case "open":
            result.timeToFirstRowsMs = w.firstRowsAt.map { round2(($0 - w.start) * 1000) }
            result.timeToSettledMs = w.settledAt.map { round2(($0 - w.start) * 1000) }
            if ChatBench.probe == nil { result.notes.append("no engine attached a ChatBenchProbe") }
            result.probe = ChatBench.probe.map { String(describing: type(of: $0)) }
        case "stream":
            if !w.bottomGaps.isEmpty {
                let median = w.bottomGaps.sorted()[w.bottomGaps.count / 2]
                let deviations = w.bottomGaps.map { abs($0 - median) }.sorted()
                result.followJitterMaxPt = round2(deviations.last ?? 0)
                result.followJitterP95Pt = round2(deviations[min(deviations.count - 1, Int(Double(deviations.count) * 0.95))])
                result.followOffFrames = deviations.filter { $0 > 24 }.count
            }
        case "streamReading", "loadOlder":
            result.readerDriftMaxPt = round2(w.driftMax)
            result.readerDriftFrames = w.driftFrames
            result.readerStillFrames = w.stillFrames
            result.readerAnchorsLost = w.anchorsLost
            if w.phase == "loadOlder" { result.pagesReleased = w.pagesReleased }
        case "jump":
            if let landed = w.landedAt, let jumped = ChatBench.jumpedAt {
                result.jumpLandMs = round2((landed - jumped) * 1000)
            } else {
                result.notes.append(ChatBench.jumpedAt.map { $0 >= w.start ? "did not settle at the end" : "no jump" } ?? "no jump")
            }
        case "keyboardOpen", "composerGrow", "keyboardClose":
            measureDock(w, into: &result)
        default:
            break
        }
        return result
    }

    /// The composer rides the keyboard: its bottom is `min(rest, keyboard top − pinned gap)` every
    /// frame. The followed transcript rides the composer: the newest row's distance to the composer
    /// stays what it was when the phase began.
    private func measureDock(_ w: Window, into result: inout ChatBenchPhaseResult) {
        guard !w.dock.isEmpty else {
            result.notes.append("no composer field (chat.composer.field) on screen")
            return
        }
        // The expanded field's gap to the keyboard once both rest (the last frame of keyboardOpen with the keyboard up).
        if w.phase == "keyboardOpen", let rest = w.dock.last(where: { $0.isField && $0.keyboardTop != nil }), let top = rest.keyboardTop {
            pinnedGap = top - rest.fieldBottom
        }
        // Riding: the expanded field's bottom must be min(its resting bottom, the keyboard's drawn top − the pinned gap)
        // every frame it shows (a lagging or leading composer is the error). Its resting bottom is the lowest it was
        // drawn in the keyboard phases (the first expanded frame, before the keyboard has risen far).
        let fieldBottoms = w.dock.filter(\.isField).map(\.fieldBottom)
        if let lowest = fieldBottoms.max() { restFieldBottom = max(restFieldBottom ?? lowest, lowest) }
        if let gap = pinnedGap, let rest = restFieldBottom {
            var worst: CGFloat = 0
            for sample in w.dock where sample.isField {
                let expected = sample.keyboardTop.map { min(rest, $0 - gap) } ?? rest
                worst = max(worst, abs(sample.fieldBottom - expected))
            }
            result.composerKeyboardErrorMaxPt = round2(worst)
        } else {
            result.notes.append(w.dock.contains { $0.keyboardTop != nil }
                                ? "composer vs keyboard: the field never rested on the keyboard"
                                : "composer vs keyboard: no drawn keyboard found (a hardware keyboard, or the placeholder moved)")
        }
        // The newest row against the composer's top, over the frames the expanded field shows (the capsule's top is a
        // model value, not drawn): it keeps the distance it had at the phase's first such frame.
        let fieldSamples = w.dock.filter(\.isField)
        if let firstField = fieldSamples.first, let start = firstField.rowBottom.map({ firstField.fieldTop - $0 }) {
            var worst: CGFloat = 0
            for sample in fieldSamples {
                guard let bottom = sample.rowBottom else { continue }
                worst = max(worst, abs((sample.fieldTop - bottom) - start))
            }
            result.transcriptLockstepMaxPt = round2(worst)
            if let lastField = fieldSamples.last, let end = lastField.rowBottom.map({ lastField.fieldTop - $0 }) {
                result.transcriptRepinErrorPt = round2(abs(end - start))
            }
        }
        if let firstField = fieldSamples.first, let lastField = fieldSamples.last {
            result.composerGrowthPt = round2((lastField.fieldBottom - lastField.fieldTop) - (firstField.fieldBottom - firstField.fieldTop))
        }
    }

    private func finish() {
        finished = true
        if let token { FrameClock.shared.unsubscribe(token) }
        token = nil
        ChatBenchFixture.holdsPages = false
        let open = results.first { $0.phase == "open" }
        func worst(_ key: KeyPath<ChatBenchPhaseResult, Double?>) -> Double? { results.compactMap { $0[keyPath: key] }.max() }
        let seconds = results.reduce(0) { $0 + $1.seconds }
        let late = results.reduce(0) { $0 + $1.hitchMsPerSecond * $1.seconds }
        let summary = ChatBenchSummary(
            hitchMsPerSecond: seconds > 0 ? round2(late / seconds) : 0,
            worstPhaseHitchMsPerSecond: results.map(\.hitchMsPerSecond).max() ?? 0,
            maxFrameMs: results.map(\.maxFrameMs).max() ?? 0,
            maxMainBlockMs: results.map(\.maxMainBlockMs).max() ?? 0,
            timeToFirstRowsMs: open?.timeToFirstRowsMs, timeToSettledMs: open?.timeToSettledMs,
            readerDriftMaxPt: worst(\.readerDriftMaxPt), followJitterMaxPt: worst(\.followJitterMaxPt),
            composerKeyboardErrorMaxPt: worst(\.composerKeyboardErrorMaxPt),
            transcriptLockstepMaxPt: worst(\.transcriptLockstepMaxPt), jumpLandMs: worst(\.jumpLandMs),
            peakMemoryMB: round2(peakMemoryMB), holeFrames: results.reduce(0) { $0 + $1.holeFrames })
        let env = ProcessInfo.processInfo.environment
        let device = UIDevice.current
        let result = ChatBenchResult(
            schema: "chat-engine-bench/1", engine: engine, probe: open?.probe,
            device: env["SIMULATOR_DEVICE_NAME"] ?? device.model, model: env["SIMULATOR_MODEL_IDENTIFIER"] ?? Self.machine(),
            os: "\(device.systemName) \(device.systemVersion)", simulator: env["SIMULATOR_DEVICE_NAME"] != nil,
            ref: settings.ref, startedAt: ISO8601DateFormatter().string(from: startedAt),
            fixture: .init(messages: settings.messages, turns: settings.turns, pageTurns: settings.pageTurns,
                           pageDelayMs: settings.pageDelayMs,
                           tokensPerSecond: settings.tokensPerSecond),
            phases: results, summary: summary)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(result) else { return }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("chat-bench.json")
        try? data.write(to: caches, options: .atomic)
        if let path = settings.outputPath { try? data.write(to: URL(fileURLWithPath: path), options: .atomic) }
        log.notice("CMUX_CHAT_BENCH done \(String(decoding: data, as: UTF8.self), privacy: .public)")
        writeState("done=1")
    }

    // MARK: State for the UI test

    /// `<CMUX_MOBILE_CHAT_BENCH_OUT>.state`: one line the UI test reads between gestures (pages waiting,
    /// motion, position). A file, not an accessibility element: an XCTest query snapshots the app's
    /// whole tree on its main thread, which costs the frames being measured (and timed out on a busy app).
    private func updateState(probe: (any ChatBenchProbe)?, moving: Bool, rows: Int, phase: String, ended: String? = nil) {
        let position = probe.map { String(format: "%.3f", Double($0.benchPosition)) } ?? "-"
        let probeName = probe.map { String(describing: type(of: $0)) } ?? "none"
        writeState(["phase=\(phase)", "held=\(ChatBenchFixture.pagesHeld)", "delivered=\(ChatBenchFixture.pagesDelivered)",
                    "moving=\(moving ? 1 : 0)", "pos=\(position)", "rows=\(rows)", "ended=\(ended ?? lastEnded)",
                    "probe=\(probeName)"].joined(separator: " "))
        if let ended { lastEnded = ended }
    }

    /// `<out>.log`: one line per phase as it ends, readable while the test runs (a UI test step's app log
    /// covers another process).
    private func appendLog(_ line: String) {
        guard let path = settings.outputPath else { return }
        let url = URL(fileURLWithPath: path + ".log")
        let data = Data((String(format: "%.3f ", Date().timeIntervalSince1970) + line + "\n").utf8)
        Self.stateQueue.async {
            if let handle = try? FileHandle(forWritingTo: url) {
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
                try? handle.close()
            } else {
                try? data.write(to: url)
            }
        }
    }

    private func writeState(_ state: String) {
        guard state != lastState, let path = settings.outputPath else { return }
        lastState = state
        let url = URL(fileURLWithPath: path + ".state")
        let data = Data(state.utf8)
        Self.stateQueue.async { try? data.write(to: url, options: .atomic) }
    }

    private static let stateQueue = DispatchQueue(label: "dev.cmux.mobile.chat-bench.state", qos: .utility)

    // MARK: Geometry

    /// The composer: its text field, or the collapsed "Reply to" capsule a chat with turns shows
    /// until the composer is tapped (`ChatComposer.collapsedTarget`).
    private func composerField(in win: UIWindow) -> UIView? {
        if let field, field.window === win, !field.isHidden, field.alpha > 0.01,
           field.accessibilityIdentifier == ChatComposerField.accessibilityIdentifier { return field }
        var found: [String: UIView] = [:]
        func walk(_ view: UIView) {
            guard !view.isHidden, view.alpha > 0.01 else { return }
            if let id = view.accessibilityIdentifier, Self.composerIDs.contains(id), found[id] == nil { found[id] = view }
            for sub in view.subviews { walk(sub) }
        }
        walk(win)
        field = found[ChatComposerField.accessibilityIdentifier] ?? found["agentChat.composer.collapsed"]
        return field
    }

    private static let composerIDs: Set<String> = [ChatComposerField.accessibilityIdentifier, "agentChat.composer.collapsed"]

    /// The transcript's visible band: under the navigation bar, above the composer.
    private static func viewport(_ win: UIWindow, composerTop: CGFloat?) -> CGRect {
        let top = win.safeAreaInsets.top + 44
        let bottom = (composerTop ?? (win.bounds.maxY - win.safeAreaInsets.bottom - 56)) - 8
        return CGRect(x: 0, y: top, width: win.bounds.width, height: max(1, bottom - top))
    }

    /// The tallest band of `viewport` no row covers.
    private static func largestHole(_ rows: [ChatBenchRow], in viewport: CGRect) -> CGFloat {
        var covered = viewport.minY
        var hole: CGFloat = 0
        for row in rows.sorted(by: { $0.frame.minY < $1.frame.minY }) {
            hole = max(hole, row.frame.minY - covered)
            covered = max(covered, row.frame.maxY)
        }
        return max(hole, viewport.maxY - covered)
    }

    private static func keyWindow() -> UIWindow? {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
    }

    private static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    private static func machine() -> String {
        var system = utsname()
        uname(&system)
        return withUnsafeBytes(of: &system.machine) { bytes in String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self) }
    }

    // MARK: Types

    private struct Anchor {
        var id: String
        var y: CGFloat
        var origin: CGFloat
    }

    private struct DockSample {
        var fieldBottom: CGFloat
        var fieldTop: CGFloat
        var keyboardTop: CGFloat?
        var rowBottom: CGFloat?
        /// The expanded field (not the collapsed "Reply to" capsule).
        var isField: Bool
    }

    private struct Window {
        let phase: String
        let start: CFTimeInterval
        let pagesAtStart: Int
        var lastTimestamp: CFTimeInterval?
        var intervals: [Double] = []
        var expected = 1.0 / 60
        var memoryPeakMB = 0.0
        var holeFrames = 0
        var rowFrames = 0
        var lastRows = -1
        var notes: [String] = []
        var done = false
        // A still reader.
        var anchor: Anchor?
        var quietFrames = 0
        var stillFrames = 0
        var driftFrames = 0
        var driftMax: CGFloat = 0
        var anchorsLost = 0
        var pagesReleased = 0
        // The engine's own counts when the phase began (`ChatBenchProbe.benchCounters`).
        var countersAtStart: [String: Double] = [:]
        // The followed bottom: the composer's top minus the newest row's bottom, per frame.
        var bottomGaps: [CGFloat] = []
        var dock: [DockSample] = []
        // Open and jump: when the rows on screen stopped changing.
        var firstRowsAt: CFTimeInterval?
        var signature: Int?
        var sameFrames = 0
        var changedAt: CFTimeInterval?
        var settledAt: CFTimeInterval?
        var landedAt: CFTimeInterval?

        init(phase: String, start: CFTimeInterval, pagesAtStart: Int) {
            self.phase = phase
            self.start = start
            self.pagesAtStart = pagesAtStart
        }
    }
}

private func round2(_ value: Double) -> Double { (value * 100).rounded() / 100 }

/// One phase of a run (`chat-engine-bench/1`). Times in ms, distances in points, memory in MB.
struct ChatBenchPhaseResult: Codable {
    var phase: String
    var seconds: Double
    var frames: Int
    var hitchMsPerSecond: Double
    var hitches: Int
    var droppedFrames: Int
    var p95FrameMs: Double
    var maxFrameMs: Double
    var maxMainBlockMs: Double
    var mainBlocksOver50ms: Int
    var memoryEndMB: Double
    var memoryPeakMB: Double
    var holeFrames: Int
    var framesWithRows: Int
    var pagesLanded: Int
    var notes: [String]
    var probe: String?
    var timeToFirstRowsMs: Double?
    var timeToSettledMs: Double?
    var followJitterMaxPt: Double?
    var followJitterP95Pt: Double?
    var followOffFrames: Int?
    var readerDriftMaxPt: Double?
    var readerDriftFrames: Int?
    var readerStillFrames: Int?
    var readerAnchorsLost: Int?
    var pagesReleased: Int?
    var jumpLandMs: Double?
    var composerKeyboardErrorMaxPt: Double?
    var transcriptLockstepMaxPt: Double?
    var transcriptRepinErrorPt: Double?
    var composerGrowthPt: Double?
    /// The engine's own counts over the phase (`ChatBenchProbe.benchCounters`), when it reports any.
    var engine: [String: Double]?

    var line: String {
        var parts = ["\(phase) \(String(format: "%.1f", seconds))s", "frames=\(frames)", "hitch=\(hitchMsPerSecond)ms/s",
                     "max=\(maxFrameMs)ms", "block=\(maxMainBlockMs)ms", "holes=\(holeFrames)", "mem=\(memoryEndMB)MB"]
        if let readerDriftMaxPt { parts.append("drift=\(readerDriftMaxPt)pt") }
        if let jumpLandMs { parts.append("land=\(jumpLandMs)ms") }
        if let timeToFirstRowsMs { parts.append("first=\(timeToFirstRowsMs)ms") }
        if let timeToSettledMs { parts.append("settled=\(timeToSettledMs)ms") }
        return parts.joined(separator: " ")
    }
}

struct ChatBenchSummary: Codable {
    var hitchMsPerSecond: Double
    var worstPhaseHitchMsPerSecond: Double
    var maxFrameMs: Double
    var maxMainBlockMs: Double
    var timeToFirstRowsMs: Double?
    var timeToSettledMs: Double?
    var readerDriftMaxPt: Double?
    var followJitterMaxPt: Double?
    var composerKeyboardErrorMaxPt: Double?
    var transcriptLockstepMaxPt: Double?
    var jumpLandMs: Double?
    var peakMemoryMB: Double
    var holeFrames: Int
}

struct ChatBenchResult: Codable {
    struct Fixture: Codable {
        var messages: Int
        var turns: Int
        var pageTurns: Int
        var pageDelayMs: Int
        var tokensPerSecond: Double
    }

    var schema: String
    var engine: String
    var probe: String?
    var device: String
    var model: String
    var os: String
    var simulator: Bool
    var ref: String?
    var startedAt: String
    var fixture: Fixture
    var phases: [ChatBenchPhaseResult]
    var summary: ChatBenchSummary
}

/// How long the main thread takes to answer: a thread asks it every 10 ms and keeps each answer
/// slower than a frame.
private final class ChatBenchHangMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [(at: Double, ms: Double)] = []

    func start() {
        let thread = Thread { [self] in
            while true {
                let sent = CACurrentMediaTime()
                let answered = DispatchSemaphore(value: 0)
                DispatchQueue.main.async { answered.signal() }
                answered.wait()
                let ms = (CACurrentMediaTime() - sent) * 1000
                if ms >= 16 {
                    lock.lock()
                    samples.append((sent, ms))
                    lock.unlock()
                }
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        thread.name = "cmux.chat-bench.hang-meter"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func blocks(from start: Double, to end: Double) -> [Double] {
        lock.lock()
        defer { lock.unlock() }
        return samples.filter { $0.at >= start && $0.at <= end }.map(\.ms)
    }
}

/// The UI test's phase names: Darwin notifications `dev.cmux.mobile.rig.<name>` (the test runs in
/// its own process).
private enum ChatBenchSignals {
    @MainActor private static var handlers: [String: @MainActor () -> Void] = [:]

    @MainActor
    static func observe(_ name: String, _ handler: @escaping @MainActor () -> Void) {
        let full = "dev.cmux.mobile.rig.\(name)"
        handlers[full] = handler
        listen(full)
    }

    private static func listen(_ full: String) {
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), UnsafeRawPointer(bitPattern: 0x6368_6174),
            { _, _, name, _, _ in
                guard let raw = name?.rawValue else { return }
                let key = raw as String
                Task { @MainActor in ChatBenchSignals.handlers[key]?() }
            },
            full as CFString, nil, .deliverImmediately)
    }
}
#endif
