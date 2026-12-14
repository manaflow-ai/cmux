#if os(iOS) && DEBUG
import CmuxConversationCore
import CmuxConversationUI
import CmuxMobileDesign
import Darwin
import Foundation
import QuartzCore
import UIKit

/// One measured stretch of the conversation bench (`cmux-next-ios/verify/chief-bench.md`): what
/// the display did, what moved, and what the conversation held in memory.
public struct ChiefBenchPhase: Codable, Sendable {
    public var name: String
    /// Every movement of a row counts as a shift (an open, a wait): nothing is meant to move.
    public var still: Bool
    public var seconds = 0.0

    // Frames (the display link's intervals) and the main thread's CPU time in each.
    public var frames = 0
    public var expectedMs = 0.0
    public var p50Ms = 0.0
    public var p95Ms = 0.0
    public var p99Ms = 0.0
    public var maxMs = 0.0
    public var hitches = 0
    /// Time spent late per second (ms/s), Apple's hitch time ratio. On a simulator it swings
    /// with the Mac's load; `cpuLate*` below does not.
    public var hitchMsPerSecond = 0.0
    public var cpuP50Ms = 0.0
    public var cpuP95Ms = 0.0
    public var cpuP99Ms = 0.0
    public var cpuMaxMs = 0.0
    /// Main-thread time past the frame's budget, per second (ms/s): the hitch time the app's own
    /// work would cause at 60 Hz (16.7 ms) and at 120 Hz (8.3 ms), whatever the host renders.
    public var cpuLate60MsPerSecond = 0.0
    public var cpuLate120MsPerSecond = 0.0
    /// The 60 Hz figure in all (ms), and the time it is a rate over (s): from the phase's first
    /// frame to its last, which is shorter than `seconds` (the phase's wall time, with the
    /// commands that begin and end it). Taking one turn out of a rate needs both.
    public var cpuLate60Ms = 0.0
    public var cpuSeconds = 0.0
    /// Main-thread time per second (ms/s) spent drawing SwiftUI content in software: a view
    /// SwiftUI could not hand to the render server as layers (text cross-fading inside an
    /// animation, a masked or blended group) is drawn again in the app for each of its frames.
    /// From the phase's stack samples.
    public var softwareDrawMsPerSecond = 0.0
    public var cpuOver60Frames = 0
    public var cpuOver120Frames = 0
    /// Main-thread time (ms) that was the UI test harness's own and is in none of the `cpu*`
    /// figures: the library a UI test loads into the app reads the screen before each touch
    /// and follows every animation to its end on the main thread; a finger does neither
    /// (`ChiefBenchStackSampler.takeFrame()`).
    public var cpuHarnessMs = 0.0
    /// The phase's response: its frames up to the first one that shows something moved (rows,
    /// the offset, the composer, an update; in a phase that opens the conversation, the frame
    /// that shows it with its commit, `ChiefBenchOpenResponse`), at most the phase's first second. Their main-thread time (ms),
    /// the part of it past a 60 Hz frame's budget, and how many of them went past it. What
    /// answers a tap can take more than one turn (the keyboard's: the turn that takes focus,
    /// then the system's turn that builds the keyboard), and nothing moves until the last.
    public var cpuLeadMs = 0.0
    public var cpuLeadLate60Ms = 0.0
    public var cpuLeadOver60Frames = 0
    /// What the host did to the app during the phase (`ChiefBenchHostLoad`): how long the
    /// process's threads waited for a core, per second (ms/s), and the share of its CPU time
    /// that ran on performance cores (nil: no figure). A shared simulator host that is busy
    /// with other work shows here, and the frames it stretched are in `lateFrames`.
    public var hostWaitMsPerSecond: Double?
    public var hostPerformanceShare: Double?
    /// Each frame that took more main-thread time than a 60 Hz frame has, with what the host
    /// did during it.
    public var lateFrames: [LateFrame] = []

    public struct LateFrame: Codable, Sendable, Equatable {
        /// Seconds into the phase, the frame's main-thread time and the interval it closed (ms).
        public var t: Double
        public var ms: Double
        public var intervalMs: Double
        /// A frame of the phase's response (`cpuLeadMs`).
        public var response: Bool
        /// During the frame: the process's threads waited this long for a core (ms), and this
        /// share of its CPU time ran on performance cores (nil: too little to say, or no figure).
        public var hostWaitMs: Double?
        public var hostPerformanceShare: Double?
        /// Where the main thread was during the frame: its most sampled call stacks, each the
        /// innermost `lateStackDepth` functions, outermost first, then the sample count (2 ms
        /// each). Kept for the phase's first `lateStacksKept` late frames.
        public var stacks: [String]?
        /// And the functions most often on its stack during the frame, each with its time
        /// (`name ms`, most first; `lateFunctionsPerFrame` of them): what the frame was doing
        /// when no two samples share a stack.
        public var on: [String]?
    }

    public static let lateStacksKept = 12
    public static let lateStackDepth = 16
    public static let lateStacksPerFrame = 4
    public static let lateFunctionsPerFrame = 18

    // Transcript updates (`ConversationViewController.apply`).
    public var updates = 0
    public var updateP95Ms = 0.0
    public var updateMaxMs = 0.0
    /// The largest distance an update moved a bubble for a reader who was not following the
    /// bottom (model layers, exact), and how many updates moved one by more than 0.5 pt.
    public var readerShiftMax = 0.0
    public var readerShifts = 0
    /// Updates that moved a following reader's rows by more than 0.5 pt in one frame (no animation).
    public var followJumps = 0
    /// Arrivals taller than the screen under a following reader: they land with the newest
    /// message at rest and no motion, and are not follow jumps.
    public var screenLandings = 0
    public var followJumpMax = 0.0

    // Per frame, from presentation layers.
    /// Movement while nothing may move: the reader is in history with no finger down and no
    /// scroll in flight (or the phase is `still`). Largest step, the sum, frames over 0.5 pt.
    public var stillShiftMax = 0.0
    public var stillShiftSum = 0.0
    public var stillShiftFrames = 0
    /// The longest last step of a fling, which the frame after the scroll's flags clear shows
    /// (`isScrollTail`): the scroll's own motion, kept apart from `stillShiftMax`.
    public var scrollTailMax = 0.0
    /// Rows moving against each other in one frame while the reader is in history.
    public var rigidShiftMax = 0.0
    public var rigidShiftFrames = 0
    /// A step in a coasting scroll that neither neighbouring frame explains (a page landing off
    /// its place shows here), away from the edges and from dropped frames.
    public var flightJumpMax = 0.0
    public var flightJumpFrames = 0
    /// The largest movement in one frame while the screen was still outside the window (the
    /// first frames of a push): counted apart from `stillShiftMax`, which is what a reader sees.
    public var offscreenShiftMax = 0.0
    /// Frames that showed the loading row: the reader reached the end of what is loaded.
    public var edgeFrames = 0
    /// After the transcript first came to the top of what is loaded with no finger down (a
    /// status-bar tap's scroll ending there), held against the rows on screen in that frame:
    /// frames since, the furthest one of those rows was from its place in any of them, and
    /// the frames in which none of them was on screen at all (the transcript jumped away: a
    /// frame that shares no row with the one before shows no movement between the two). The
    /// page above lands in those frames and may move nothing.
    public var topRestFrames = 0
    public var topRestShiftMax = 0.0
    public var topRestLostFrames = 0
    /// How long each older or newer page took to land (ms).
    public var pageLandMs: [Double] = []
    /// The distance from the bottom rest when the phase ended.
    public var gapAtEnd = 0.0

    // Memory.
    public var memoryStartMB = 0.0
    public var memoryPeakMB = 0.0
    public var memoryEndMB = 0.0
    /// Messages in the store's window, rows built from them, measured layouts, and messages the
    /// kept-history cache holds in memory: the most seen and the count at the end.
    public var messagesMax = 0
    public var messagesEnd = 0
    public var rowsMax = 0
    public var layoutsMax = 0
    public var keptMax = 0
    public var keptEnd = 0
    public var oldestSeqEnd: Int?
    public var newestSeqEnd: Int?

    /// From the push to the first frame with rows in place (phases that open the conversation).
    public var openMs: Double?
    /// Messages the bench Chief had sent that the store did not hold yet when the phase ended:
    /// how far behind the transcript was.
    public var behindAtEnd = 0
    /// Where the main thread's time went (`ConversationBenchSections`): milliseconds and calls
    /// per section. Sections nest (a store event holds its observers, the transcript observer
    /// its rebuild, build, diff, apply and batch).
    public var sectionsMs: [String: Double] = [:]
    public var sectionCalls: [String: Int] = [:]
    /// What the app's other pages did while the phase ran (`ListApplyProbe`'s counts: the
    /// Workspaces page's body passes, its list's, its rows' model builds). Chief is the screen in
    /// every phase, so a page under another tab has nothing to update for: each count is work
    /// inside a frame of the conversation.
    public var otherPages: [String: Int] = [:]
    /// The body passes among them: the Workspaces screen's, its list's, its rows' and each row's.
    public var otherPageBodies = 0
    static let otherPageBodyNames = ["ws.screen.body", "ws.list.body", "ws.rows.body", "ws.row.body"]
    /// The scroll indicator, by the way of placing it (`anchored` is the one shipped, `held` the
    /// system's; the others only with `CMUX_CONVERSATION_KNOB_PROBE=1`).
    public var knob: [String: ChiefBenchKnob] = [:]
}

/// How one way of placing the transcript's scroll indicator behaved in a phase
/// (`ConversationScrollKnobModel`), in points of the bar's travel.
public struct ChiefBenchKnob: Codable, Sendable {
    public struct Event: Codable, Sendable {
        public var count = 0
        /// The most the bar's top moved, and the most its length changed, across one such change.
        public var topMax = 0.0
        public var lengthMax = 0.0
    }

    /// Frames read.
    public var frames = 0
    /// Frames in which the rows on screen did not move and nothing changed the conversation:
    /// the most the bar's top and its length changed from one to the next.
    public var stillFrames = 0
    public var stillTopMax = 0.0
    public var stillLengthMax = 0.0
    /// Frames in which the rows moved (a scroll) and nothing else changed.
    public var scrollFrames = 0
    /// Of those, the ones in which the bar moved against the scroll.
    public var backward = 0
    public var backwardMax = 0.0
    /// The most a frame's bar step differed from the step in proportion to the scroll.
    public var stepErrorMax = 0.0
    /// Frames in which the rows moved farther than any finger or coast takes them (the bench's
    /// own scroll to an edge of the rows held), counted apart: the same difference over them.
    public var leapFrames = 0
    public var leapErrorMax = 0.0
    /// The lowest and highest the bar's top went.
    public var topLow = 0.0
    public var topHigh = 0.0
    /// Each change of the window or of the conversation, by name
    /// (`ConversationScrollKnobModel.change`).
    public var events: [String: Event] = [:]
}

/// Records phases for ``ChiefBenchRunner``: one display-link listener while a phase is open.
@MainActor
final class ChiefBenchRecorder {
    private var token: FrameClock.Token?
    private var open: Open?
    private weak var observed: ConversationViewController?
    /// When the conversation was pushed (CACurrentMediaTime), for the open's latency.
    var openRequestedAt: CFTimeInterval?
    /// A scripted scroll runs until then: its movement is the script's, not a shift.
    var scriptedScrollUntil: CFTimeInterval = 0
    /// Each frame as a JSON line, when the phase asked for a trace.
    private(set) var trace: [String] = []
    /// Where the main thread was while the last phase recorded: folded call stacks, one per
    /// line with its sample count (``ChiefBenchStackSampler``).
    private(set) var stacks = ""
    private var sampler: ChiefBenchStackSampler?
    var kept: () -> Int = { 0 }
    private var sectionSeconds: [String: Double] = [:]
    private var sectionCalls: [String: Int] = [:]
    /// Whether the list probe kept counts before the phase began (the performance monitor's).
    private var probeTallied = false
    /// The sections' time since the last frame, for a traced phase's lines (`sec`).
    private var frameSections: [String: Double] = [:]

    /// A fling's last step. The scroll view takes its last step and clears its flags in one
    /// turn, so the first frame with no finger and no coasting still shows the distance that
    /// step covered: the frame before was under a finger or coasting, no transcript update ran
    /// in this one, and every row moved together by the distance the scroll's offset did. That
    /// is the scroll, not a still reader's rows moving. It is one pixel as a rule; after a
    /// dropped frame the step covers more time (1.0 pt in the run of 2026-12-10, on a host
    /// that dropped frames, where `testReading` failed with nothing out of place on screen).
    /// A frame with a transcript update, or rows that moved apart or by another distance than
    /// the offset, is judged as before.
    nonisolated static func isScrollTail(afterTouched: Bool, touched: Bool, updated: Bool, low: CGFloat, high: CGFloat, offsetStep: CGFloat) -> Bool {
        guard afterTouched, !touched, !updated, abs(offsetStep) > 0.01 else { return false }
        return high - low <= 0.05 && abs(abs(low) - abs(offsetStep)) <= 0.05
    }

    private struct Open {
        var phase: ChiefBenchPhase
        var traced: Bool
        var started = CACurrentMediaTime()
        var intervals: [Double] = []
        var cpu: [Double] = []
        var lastTimestamp: CFTimeInterval?
        var lastCPU: Double?
        var lastTickAt = CACurrentMediaTime()
        /// The host's figures when the phase began and at the last frame, and the last frame's own.
        var hostStart = ChiefBenchHostLoad.read()
        var lastHost: ChiefBenchHostLoad.Reading?
        var frameHost: ChiefBenchHostLoad.Span?
        var frameAt = 0.0
        var frameInterval = 0.0
        /// The stack samples of the last frame, and those of the late frames kept so far (in
        /// `phase.lateFrames`' order).
        var frameSamples: [UInt] = []
        var lateSamples: [[UInt]] = []
        var harnessSeconds = 0.0
        /// The response is still running: nothing has moved yet (`cpuLeadMs`).
        var leadOpen = true
        var previousComposer: CGFloat?
        var expected = 1.0 / 60
        var previous: [String: CGFloat] = [:]
        var previousOffset: CGFloat = 0
        var previousVisible: CGFloat = 1
        /// The last frame was under a finger or coasting.
        var previousTouched = false
        var updateMs: [Double] = []
        var updatedThisFrame = false
        /// The last two frames' common movement while coasting (nil: not a clean coasting frame).
        var coast: [CGFloat?] = [nil, nil]
        var loadingSince: CFTimeInterval?
        var frameIndex = 0
        /// When an open's response ends (`ChiefBenchOpenResponse`).
        var openResponse = ChiefBenchOpenResponse()
        /// The bar by kind in the last frame: its top and its length.
        var knob: [String: (top: CGFloat, length: CGFloat)] = [:]
        /// Nothing but a scroll changed the indicator in the frame being judged.
        var knobQuiet = false
        /// The rows a scroll to the top of what is loaded left on screen (`ChiefBenchTopRest`).
        var topRest = ChiefBenchTopRest()
    }

    var isRecording: Bool { open != nil }

    /// `sampling`: the main thread's call stacks are sampled too (`stacks` after `end`).
    func begin(_ name: String, still: Bool, traced: Bool, sampling: Bool = true) {
        if open != nil { _ = end() }
        var phase = ChiefBenchPhase(name: name, still: still)
        phase.memoryStartMB = Self.footprintMB()
        phase.memoryPeakMB = phase.memoryStartMB
        open = Open(phase: phase, traced: traced)
        trace = []
        sectionSeconds = [:]
        sectionCalls = [:]
        frameSections = [:]
        probeTallied = ListApplyProbe.shared.tallying
        ListApplyProbe.shared.tallying = true
        _ = ListApplyProbe.shared.takeCounts()
        ConversationBenchSections.record = { [weak self] name, seconds in
            self?.sectionSeconds[name, default: 0] += seconds
            self?.sectionCalls[name, default: 0] += 1
            if traced { self?.frameSections[name, default: 0] += seconds }
        }
        token = FrameClock.shared.subscribe { [weak self] in self?.tick($0) }
        stacks = ""
        guard sampling else { return }
        if sampler == nil { sampler = ChiefBenchStackSampler() }
        sampler?.start()
    }

    func end() -> ChiefBenchPhase? {
        guard let open else { return nil }
        stacks = sampler?.stop() ?? ""
        if let token { FrameClock.shared.unsubscribe(token) }
        token = nil
        self.open = nil
        observed?.benchOnUpdate = nil
        observed = nil
        ConversationBenchSections.record = nil
        var phase = open.phase
        for (index, samples) in open.lateSamples.enumerated() where index < phase.lateFrames.count && !samples.isEmpty {
            let folded = ChiefBenchStackSampler.folded(samples, innermost: ChiefBenchPhase.lateStackDepth, top: ChiefBenchPhase.lateStacksPerFrame)
            phase.lateFrames[index].stacks = folded.split(separator: "\n").map { Self.shortStack(String($0)) }
            let sampleMs = Double(ChiefBenchStackSampler.intervalMicroseconds) / 1000
            phase.lateFrames[index].on = ChiefBenchStackSampler.inclusive(samples, top: ChiefBenchPhase.lateFunctionsPerFrame).map {
                "\(Self.shortName($0.name)) \(Int(Double($0.samples) * sampleMs))"
            }
        }
        phase.sectionsMs = sectionSeconds.mapValues { Self.round($0 * 1000) }
        phase.sectionCalls = sectionCalls
        phase.otherPages = ListApplyProbe.shared.takeCounts()
        phase.otherPageBodies = ChiefBenchPhase.otherPageBodyNames.reduce(0) { $0 + (phase.otherPages[$1] ?? 0) }
        ListApplyProbe.shared.tallying = probeTallied
        phase.seconds = Self.round(CACurrentMediaTime() - open.started, 3)
        let stats = FrameIntervalStats(label: phase.name, intervals: open.intervals, expected: open.expected)
        phase.frames = stats.frames
        phase.expectedMs = Self.round(stats.expectedMs)
        phase.p50Ms = stats.p50Ms
        phase.p95Ms = stats.p95Ms
        phase.p99Ms = stats.p99Ms
        phase.maxMs = stats.maxMs
        phase.hitches = stats.hitches
        phase.hitchMsPerSecond = Self.round(stats.hitchMsPerSecond)
        let cpu = open.cpu.map { $0 * 1000 }.sorted()
        func percentile(_ values: [Double], _ p: Double) -> Double {
            guard !values.isEmpty else { return 0 }
            return Self.round(values[min(values.count - 1, max(0, Int((p * Double(values.count)).rounded(.up)) - 1))])
        }
        phase.cpuP50Ms = percentile(cpu, 0.5)
        phase.cpuP95Ms = percentile(cpu, 0.95)
        phase.cpuP99Ms = percentile(cpu, 0.99)
        phase.cpuMaxMs = Self.round(cpu.last ?? 0)
        let duration = max(0.001, stats.durationSeconds)
        phase.cpuOver60Frames = cpu.filter { $0 > 1000.0 / 60 }.count
        phase.cpuOver120Frames = cpu.filter { $0 > 1000.0 / 120 }.count
        let late60 = cpu.reduce(0) { $0 + max(0, $1 - 1000.0 / 60) }
        phase.cpuLate60MsPerSecond = Self.round(late60 / duration)
        phase.cpuLate60Ms = Self.round(late60)
        phase.cpuSeconds = Self.round(duration, 3)
        if let start = open.hostStart, let end = ChiefBenchHostLoad.read() {
            let whole = ChiefBenchHostLoad.span(from: start, to: end)
            phase.hostWaitMsPerSecond = Self.round(whole.waitingMs / max(0.001, phase.seconds))
            phase.hostPerformanceShare = whole.performanceShare.map { Self.round($0) }
        }
        phase.cpuHarnessMs = Self.round(open.harnessSeconds * 1000)
        phase.cpuLeadMs = Self.round(phase.cpuLeadMs)
        phase.cpuLeadLate60Ms = Self.round(phase.cpuLeadLate60Ms)
        phase.cpuLate120MsPerSecond = Self.round(cpu.reduce(0) { $0 + max(0, $1 - 1000.0 / 120) } / duration)
        phase.softwareDrawMsPerSecond = Self.round(ChiefBenchStackSampler.milliseconds(in: stacks, under: "CGDrawingLayer") / duration)
        let updates = open.updateMs.sorted()
        phase.updateP95Ms = percentile(updates, 0.95)
        phase.updateMaxMs = Self.round(updates.last ?? 0)
        phase.memoryEndMB = Self.footprintMB()
        phase.memoryPeakMB = max(phase.memoryPeakMB, phase.memoryEndMB)
        if let controller = ChiefDemoHook.shared.controller {
            let frame = controller.benchFrame()
            sample(frame, controller, into: &phase)
            phase.messagesEnd = frame.messageCount
            phase.oldestSeqEnd = frame.oldestSeq
            phase.newestSeqEnd = frame.newestSeq
            phase.gapAtEnd = Self.round(Double(frame.gapToBottom))
        }
        phase.keptEnd = kept()
        phase.stillShiftMax = Self.round(phase.stillShiftMax)
        phase.stillShiftSum = Self.round(phase.stillShiftSum)
        phase.rigidShiftMax = Self.round(phase.rigidShiftMax)
        phase.topRestShiftMax = Self.round(phase.topRestShiftMax)
        phase.flightJumpMax = Self.round(phase.flightJumpMax)
        phase.readerShiftMax = Self.round(phase.readerShiftMax)
        phase.followJumpMax = Self.round(phase.followJumpMax)
        phase.memoryStartMB = Self.round(phase.memoryStartMB, 1)
        phase.memoryPeakMB = Self.round(phase.memoryPeakMB, 1)
        phase.memoryEndMB = Self.round(phase.memoryEndMB, 1)
        return phase
    }

    private func sample(_ frame: ConversationBenchFrame, _ controller: ConversationViewController, into phase: inout ChiefBenchPhase) {
        phase.messagesMax = max(phase.messagesMax, frame.messageCount)
        phase.rowsMax = max(phase.rowsMax, frame.rowCount)
        phase.layoutsMax = max(phase.layoutsMax, controller.benchLayoutCount)
        phase.keptMax = max(phase.keptMax, kept())
    }

    /// The farthest a finger or a coast moves the rows in one frame, with room: 60,000 pt a
    /// second at 60 Hz. Past it the bench itself set the offset.
    static let leap: CGFloat = 1000

    /// The scroll indicator in this frame against the last: still when the rows are, with the
    /// scroll when they move, and by how much each change of the window moved it.
    private func judgeKnob(_ controller: ConversationViewController, frame: ConversationBenchFrame, common: CGFloat?, into open: inout Open) {
        let taken = controller.benchKnobTakeEvents()
        for event in taken.events {
            for (kind, moved) in event.moved {
                var entry = open.phase.knob[kind, default: ChiefBenchKnob()].events[event.name, default: ChiefBenchKnob.Event()]
                entry.count += 1
                entry.topMax = max(entry.topMax, Double(moved))
                entry.lengthMax = max(entry.lengthMax, Double(event.grew[kind] ?? 0))
                open.phase.knob[kind, default: ChiefBenchKnob()].events[event.name] = entry
            }
        }
        let readings = controller.benchKnobReadings()
        // A frame in which anything changed the rows or the conversation is judged by its
        // events alone.
        let quiet = taken.events.isEmpty && taken.changes.isEmpty && !open.updatedThisFrame
        open.knobQuiet = quiet
        var now: [String: (top: CGFloat, length: CGFloat)] = [:]
        for reading in readings {
            now[reading.kind] = (reading.top, reading.length)
            var knob = open.phase.knob[reading.kind, default: ChiefBenchKnob()]
            knob.frames += 1
            knob.topLow = knob.frames == 1 ? Double(reading.top) : min(knob.topLow, Double(reading.top))
            knob.topHigh = knob.frames == 1 ? Double(reading.top) : max(knob.topHigh, Double(reading.top))
            if quiet, !reading.over, let last = open.knob[reading.kind], let common, frame.visibleFraction > 0.95 {
                let step = reading.top - last.top
                if abs(common) <= 0.05, abs(frame.offsetY - open.previousOffset) <= 0.05 {
                    knob.stillFrames += 1
                    knob.stillTopMax = max(knob.stillTopMax, Double(abs(step)))
                    knob.stillLengthMax = max(knob.stillLengthMax, Double(abs(reading.length - last.length)))
                } else if abs(common) > 0.05 {
                    // Rows moved down by `common`: the reader went that far toward older messages.
                    let expected = -common * reading.perPoint
                    if abs(common) > Self.leap {
                        knob.leapFrames += 1
                        knob.leapErrorMax = max(knob.leapErrorMax, Double(abs(step - expected)))
                    } else {
                        knob.scrollFrames += 1
                        knob.stepErrorMax = max(knob.stepErrorMax, Double(abs(step - expected)))
                    }
                    if step * expected < 0, abs(step) > 0.02 {
                        knob.backward += 1
                        knob.backwardMax = max(knob.backwardMax, Double(abs(step)))
                    }
                }
            }
            open.phase.knob[reading.kind] = knob
        }
        open.knob = now
    }

    private func observe(_ controller: ConversationViewController) {
        guard observed !== controller else { return }
        observed?.benchOnUpdate = nil
        observed = controller
        controller.benchOnUpdate = { [weak self] update in self?.updated(update) }
    }

    private func updated(_ update: ConversationBenchUpdate) {
        guard var open else { return }
        open.updateMs.append(update.milliseconds)
        open.updatedThisFrame = true
        open.phase.updates += 1
        let moved = Double(update.moved)
        if update.followsBottom, !open.phase.still {
            if update.landsInPlace {
                open.phase.screenLandings += 1
            } else if moved > 0.5, !update.animated {
                open.phase.followJumps += 1
                open.phase.followJumpMax = max(open.phase.followJumpMax, moved)
            }
        } else {
            open.phase.readerShiftMax = max(open.phase.readerShiftMax, moved)
            if moved > 0.5 {
                open.phase.readerShifts += 1
                // Which update moved a reader, and which bubble it moved from where to where.
                if open.traced, let controller = observed {
                    let frame = controller.benchFrame()
                    trace.append("{\"shift\":\(String(format: "%.2f", moved)),\"change\":\"\(update.change)\",\"row\":\"\(update.movedRowID ?? "")\","
                        + "\"from\":\(String(format: "%.2f", Double(update.movedFrom))),\"to\":\(String(format: "%.2f", Double(update.movedTo))),"
                        + "\"y\":\(String(format: "%.2f", Double(frame.offsetY))),\"topGap\":\(String(format: "%.2f", Double(frame.topGap))),"
                        + "\"loading\":\(frame.showsLoadingRow),\"oldest\":\(frame.rowsOldestSeq ?? -1),\"msgs\":\(frame.messageCount),\"rows\":\(frame.rowCount)}")
                }
            }
        }
        self.open = open
    }

    /// A frame's sections as a trace line carries them: the six that took longest, in
    /// milliseconds, none under a fifth of one. Sections nest (a rebuild holds its batch).
    static func traceSections(_ seconds: [String: Double]) -> String {
        let longest = seconds.filter { $0.value >= 0.0002 }.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.prefix(6)
        return "{" + longest.map { "\"\($0.key)\":\(String(format: "%.1f", $0.value * 1000))" }.joined(separator: ",") + "}"
    }

    /// A folded stack line (`a;b;c 3`) with each function's name cut to `limit` characters: a
    /// late frame's stacks go into the phase's result, and generic names run long.
    /// A function's name cut to `limit` characters, its image kept.
    static func shortName(_ name: String, limit: Int = 96) -> String {
        guard name.count > limit else { return name }
        let image = name.lastIndex(of: "(").map { String(name[$0...]) } ?? ""
        return String(name.prefix(limit)) + "… " + image
    }

    static func shortStack(_ line: String, limit: Int = 72) -> String {
        guard let space = line.lastIndex(of: " ") else { return line }
        let names = line[..<space].split(separator: ";", omittingEmptySubsequences: false)
            .map { $0.count > limit ? String($0.prefix(limit)) + "…" : String($0) }
        return names.joined(separator: ";") + line[space...]
    }

    /// What the host did during a frame, as a trace line carries it: `wait` (ms the process's
    /// threads waited for a core) and `p` (the share of its CPU time on performance cores).
    static func traceHost(_ span: ChiefBenchHostLoad.Span?) -> String {
        guard let span else { return "\"wait\":null,\"p\":null" }
        return "\"wait\":\(String(format: "%.2f", span.waitingMs)),\"p\":\(span.performanceShare.map { String(format: "%.2f", $0) } ?? "null")"
    }

    private func tick(_ tick: FrameClock.Tick) {
        guard var open else { return }
        defer { self.open = open }
        if tick.nominal > 0.001 { open.expected = tick.nominal }
        let cpu = Self.mainThreadCPUSeconds()
        let now = CACurrentMediaTime()
        let host = ChiefBenchHostLoad.read()
        open.frameHost = host.flatMap { host in (open.lastHost ?? open.hostStart).map { ChiefBenchHostLoad.span(from: $0, to: host) } }
        open.lastHost = host
        let sampled = sampler?.takeFrame()
        let harnessShare = sampled?.harnessShare ?? 0
        open.frameSamples = sampled?.samples ?? []
        var interval = 0.0
        var counted = false
        var harnessMs = 0.0
        open.frameAt = tick.timestamp - open.started
        if let last = open.lastTimestamp {
            interval = tick.timestamp - last
            open.frameInterval = interval
            open.intervals.append(interval)
            if let lastCPU = open.lastCPU {
                // The harness's part of this frame: its share of the samples since the last
                // frame, of the time since then, and never more than the frame spent.
                let spent = max(0, cpu - lastCPU)
                let harness = min(spent, harnessShare * max(0, now - open.lastTickAt))
                open.harnessSeconds += harness
                open.cpu.append(spent - harness)
                harnessMs = harness * 1000
                counted = true
            }
        }
        open.lastTickAt = now
        open.lastTimestamp = tick.timestamp
        defer { open.lastCPU = Self.mainThreadCPUSeconds() }
        open.frameIndex += 1
        if open.frameIndex % 15 == 0 { open.phase.memoryPeakMB = max(open.phase.memoryPeakMB, Self.footprintMB()) }

        guard let controller = ChiefDemoHook.shared.controller else {
            open.previous = [:]
            open.coast = [nil, nil]
            // Before the conversation's screen exists (an open's first turns): the frame's
            // time still belongs to the phase, and the trace says when it was spent.
            if open.traced {
                trace.append("{\"t\":\(String(format: "%.4f", tick.timestamp - open.started)),\"dt\":\(String(format: "%.2f", interval * 1000)),"
                    + "\"cpu\":\(String(format: "%.2f", (open.cpu.last ?? 0) * 1000)),\"xct\":\(String(format: "%.2f", harnessMs)),"
                    + "\"lead\":\(open.leadOpen),\"screen\":false,\(Self.traceHost(open.frameHost))}")
            }
            lead(&open, counted: counted, ended: tick.timestamp - open.started > Self.leadLimitSeconds)
            return
        }
        observe(controller)
        let frame = controller.benchFrame()
        if open.frameIndex % 15 == 0 { sample(frame, controller, into: &open.phase) }
        // On screen: the tab keeps the conversation it showed before, laid out, while another
        // tab is up, and that one is not open yet.
        let opens = (openRequestedAt ?? 0) >= open.started
        if let requested = openRequestedAt, requested >= open.started,
           open.openResponse.frame(timestamp: tick.timestamp, requested: requested,
                                   onScreen: controller.viewIfLoaded?.window != nil && frame.hasPositioned && !frame.rows.isEmpty) {
            open.phase.openMs = Self.round((tick.timestamp - requested) * 1000)
        }
        if frame.showsLoadingRow { open.phase.edgeFrames += 1 }
        if frame.olderLoading {
            if open.loadingSince == nil { open.loadingSince = tick.timestamp }
        } else if let since = open.loadingSince {
            open.phase.pageLandMs.append(Self.round((tick.timestamp - since) * 1000))
            open.loadingSince = nil
        }

        // How far each row that was on screen in the last frame too has moved.
        var low = CGFloat.greatestFiniteMagnitude, high = -CGFloat.greatestFiniteMagnitude
        var deltas: [CGFloat] = []
        var tops: [String: CGFloat] = [:]
        tops.reserveCapacity(frame.rows.count)
        for row in frame.rows {
            tops[row.id] = row.top
            guard let before = open.previous[row.id] else { continue }
            let delta = row.top - before
            deltas.append(delta)
            low = min(low, delta)
            high = max(high, delta)
        }
        let scripted = tick.timestamp < scriptedScrollUntil
        let touched = frame.isTracking || frame.isDecelerating
        var common: CGFloat?
        if !deltas.isEmpty {
            let largest = Double(max(abs(low), abs(high)))
            let reading = !frame.isPinnedToBottom && !touched && !scripted
            let tail = Self.isScrollTail(afterTouched: open.previousTouched, touched: touched, updated: open.updatedThisFrame,
                                         low: low, high: high, offsetStep: frame.offsetY - open.previousOffset)
            if tail {
                open.phase.scrollTailMax = max(open.phase.scrollTailMax, Self.round(largest))
            } else if (open.phase.still || reading), min(frame.visibleFraction, open.previousVisible) < 0.05 {
                // The screen is still outside the window (a push's first frames).
                open.phase.offscreenShiftMax = max(open.phase.offscreenShiftMax, Self.round(largest))
            } else if open.phase.still || reading {
                open.phase.stillShiftMax = max(open.phase.stillShiftMax, largest)
                open.phase.stillShiftSum += largest
                if largest > 0.5 { open.phase.stillShiftFrames += 1 }
            }
            if !frame.isPinnedToBottom || open.phase.still {
                let rigid = Double(high - low)
                open.phase.rigidShiftMax = max(open.phase.rigidShiftMax, rigid)
                if rigid > 0.5 { open.phase.rigidShiftFrames += 1 }
            }
            deltas.sort()
            common = deltas[deltas.count / 2]
        }
        // A coasting scroll's step changes smoothly: a frame whose step neither neighbour
        // explains jumped. Only clean frames count (no finger, no edge, no dropped frame).
        let clean = frame.isDecelerating && !frame.isTracking && !scripted && frame.gapToBottom > 4 && frame.topGap > 4
            && interval > 0 && abs(interval - open.expected) < open.expected * 0.2
        let step = clean ? common : nil
        if let now = step, let middle = open.coast[1], let first = open.coast[0] {
            let jump = Double(abs(middle - (first + now) / 2))
            open.phase.flightJumpMax = max(open.phase.flightJumpMax, jump)
            if jump > 0.5 { open.phase.flightJumpFrames += 1 }
        }
        open.coast = [open.coast[1], step]
        judgeKnob(controller, frame: frame, common: common, into: &open)
        let away = !frame.isPinnedToBottom && frame.hasPositioned && frame.gapToBottom > 4
        if case let .held(furthest) = open.topRest.frame(tops: tops, topGap: frame.topGap, away: away, steady: !touched && !scripted) {
            open.phase.topRestFrames += 1
            if let furthest {
                open.phase.topRestShiftMax = max(open.phase.topRestShiftMax, Double(furthest))
            } else {
                open.phase.topRestLostFrames += 1
            }
        }
        open.previous = tops
        // The response ends with the first frame that shows something moved: in a phase that
        // opens the conversation, the frame that shows it, its commit included
        // (`ChiefBenchOpenResponse`).
        let wasLead = open.leadOpen
        var moved = open.updatedThisFrame || abs(frame.offsetY - open.previousOffset) > 0.01
        if !deltas.isEmpty, max(abs(low), abs(high)) > 0.01 { moved = true }
        if let composer = open.previousComposer, abs(frame.composerTop - composer) > 0.01 { moved = true }
        // The first frame that shows the conversation has nothing before it to have moved from.
        if open.previousComposer == nil { moved = false }
        lead(&open, counted: counted,
             ended: (opens ? open.openResponse.ended : moved) || tick.timestamp - open.started > Self.leadLimitSeconds)
        open.previousComposer = frame.composerTop
        open.previousOffset = frame.offsetY
        open.previousVisible = frame.visibleFraction
        open.previousTouched = touched

        if open.traced {
            let first = frame.rows.first, last = frame.rows.last
            func f(_ value: CGFloat) -> String { String(format: "%.2f", Double(value)) }
            trace.append("{\"t\":\(String(format: "%.4f", tick.timestamp - open.started)),\"dt\":\(String(format: "%.2f", interval * 1000)),"
                + "\"cpu\":\(String(format: "%.2f", (open.cpu.last ?? 0) * 1000)),\"xct\":\(String(format: "%.2f", harnessMs)),"
                + "\"lead\":\(wasLead),\"y\":\(f(frame.offsetY)),\"gap\":\(f(frame.gapToBottom)),"
                + "\"composer\":\(f(frame.composerTop)),\"pinned\":\(frame.isPinnedToBottom),\"track\":\(frame.isTracking),"
                + "\"decel\":\(frame.isDecelerating),\"upd\":\(open.updatedThisFrame),\"n\":\(frame.rows.count),\"msgs\":\(frame.messageCount),"
                + "\"first\":\"\(first?.id ?? "")\",\"firstTop\":\(f(first?.top ?? 0)),\"last\":\"\(last?.id ?? "")\","
                + "\"lastTop\":\(f(last?.top ?? 0)),\"lastBottom\":\(f(last?.bottom ?? 0)),"
                + "\"vis\":\(f(frame.visibleFraction)),"
                + "\"common\":\(common.map { f($0) } ?? "null"),\"quiet\":\(open.knobQuiet),\"knob\":\(controller.benchKnobTrace()),"
                + "\(Self.traceHost(open.frameHost)),\"sec\":\(Self.traceSections(frameSections))}")
            frameSections.removeAll(keepingCapacity: true)
        }
        open.updatedThisFrame = false
    }

    /// A response that moved nothing within this long is over all the same.
    static let leadLimitSeconds = 1.0

    /// A frame of the phase's response (`cpuLeadMs`): counted while nothing has moved, the frame
    /// that shows the first movement included (the work that moved it ran before it).
    private func lead(_ open: inout Open, counted: Bool, ended: Bool) {
        if counted, let spent = open.cpu.last, spent * 1000 > 1000.0 / 60 {
            open.phase.lateFrames.append(ChiefBenchPhase.LateFrame(
                t: Self.round(open.frameAt, 3), ms: Self.round(spent * 1000), intervalMs: Self.round(open.frameInterval * 1000),
                response: open.leadOpen, hostWaitMs: open.frameHost.map { Self.round($0.waitingMs) },
                hostPerformanceShare: open.frameHost?.performanceShare.map { Self.round($0) }))
            if open.lateSamples.count < ChiefBenchPhase.lateStacksKept, open.lateSamples.count == open.phase.lateFrames.count - 1 {
                open.lateSamples.append(open.frameSamples)
            }
        }
        guard open.leadOpen else { return }
        if counted, let spent = open.cpu.last {
            let ms = spent * 1000
            open.phase.cpuLeadMs += ms
            if ms > 1000.0 / 60 {
                open.phase.cpuLeadLate60Ms += ms - 1000.0 / 60
                open.phase.cpuLeadOver60Frames += 1
            }
        }
        if ended { open.leadOpen = false }
    }

    static func round(_ value: Double, _ places: Int = 2) -> Double {
        let scale = pow(10, Double(places))
        return (value * scale).rounded() / scale
    }

    /// The process's memory footprint (`phys_footprint`, what iOS charges the app), in MB.
    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Double(info.phys_footprint) / 1_048_576
    }

    /// User plus system CPU time of the calling (main) thread, in seconds.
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
}
#endif
