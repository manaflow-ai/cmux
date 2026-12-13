#if DEBUG || CMUX_BENCH_HOOKS
@testable import CmuxNextSignposts
import Foundation
import Testing

/// The flight recorder's parts that need no run loop: the ring (when the store takes it, what a take hands over, what
/// an overflow loses, the first gesture after an activation), the jsonl lines, the skipped-frame count and the
/// `debug.perf` summary's first-against-rest comparison.
struct PerfRecorderTests {
    private static let period = 1_000_000_000.0 / 60
    private static let origin: UInt64 = 5_000_000_000

    @Test func theRingArmsAtItsFirstRecordAndAsksForATakeAtHalf() {
        var ring = PerfRing(capacity: 8)
        let wakes = (1...4).map { ring.append(PerfEvent(time: UInt64($0), kind: .mark)) }
        #expect(wakes == [.arm, nil, nil, .now])
        let batch = ring.take()
        #expect(batch.events.map(\.time) == [1, 2, 3, 4])
        #expect(batch.written == 4 && batch.lost == 0)
        let next = ring.append(PerfEvent(time: 5, kind: .mark))
        #expect(next == .arm)
    }

    @Test func aTakeHandsOverEachLabelOnce() {
        var ring = PerfRing(capacity: 8)
        let first = ring.intern("step_commit"), again = ring.intern("step_commit"), empty = ring.intern("")
        #expect(first == 1 && again == first && empty == 0)
        let batch = ring.take()
        #expect(batch.firstLabel == 1 && batch.labels == ["step_commit"])
        let second = ring.intern("fence_open")
        let next = ring.take()
        let none = ring.take()
        #expect(second == 2 && next.firstLabel == 2 && next.labels == ["fence_open"])
        #expect(none.labels.isEmpty)
    }

    @Test func anOverflowKeepsTheNewestAndCountsTheLost() {
        var ring = PerfRing(capacity: 8)
        for time in 0..<10 { _ = ring.append(PerfEvent(time: UInt64(time), kind: .busy)) }
        let batch = ring.take()
        #expect(batch.events.map(\.time) == Array(2..<10))
        #expect(batch.lost == 2 && batch.written == 10)
    }

    @Test func onlyTheFirstGestureAfterAnActivationIsFirst() {
        var ring = PerfRing(capacity: 8)
        let beforeAny = ring.gestureBegan(1, at: 1_000_000) // nothing activated yet
        ring.gestureEnded(1)
        ring.activated(at: 10_000_000)
        let first = ring.gestureBegan(2, at: 130_000_000)
        ring.gestureEnded(2)
        let second = ring.gestureBegan(3, at: 900_000_000)
        ring.gestureEnded(3)
        ring.activated(at: 1_000_000_000)
        let again = ring.gestureBegan(4, at: 1_005_000_000)
        let current = ring.currentGesture
        ring.gestureEnded(4)
        #expect(!beforeAny.first && beforeAny.sinceMilliseconds == -1)
        #expect(first.first && first.sinceMilliseconds == 120)
        #expect(!second.first && again.first && again.sinceMilliseconds == 5)
        #expect(current == 4 && ring.currentGesture == 0)
    }

    /// A press that activates a window can begin its drag before AppKit posts the activation: an activation soon after
    /// a gesture's first step makes that gesture the first (its begin record written again), not the next one.
    @Test func anActivationDuringAGesturesFirstStepsMakesThatGestureFirst() throws {
        var ring = PerfRing(capacity: 8)
        #expect(ring.activated(at: 1_000_000) == nil, "no gesture on: nothing to correct")
        _ = ring.gestureBegan(1, at: 2_000_000) // first since that activation
        ring.gestureEnded(1)
        let pressed = ring.gestureBegan(2, at: 500_000_000)
        _ = ring.describeBegin(kind: .window, mode: 3)
        let late = ring.activated(at: 540_000_000) // a mutating call stays out of the macro: #require captures its base
        let corrected = try #require(late)
        let next = ring.gestureBegan(3, at: 900_000_000)
        #expect(!pressed.first && !next.first, "the activation belongs to the gesture it came during")
        #expect(corrected.gesture == 2 && corrected.time == 500_000_000 && corrected.stepKind == .window && corrected.name == 3)
        #expect(corrected.flags & PerfEvent.firstSinceActivation != 0 && corrected.a == 0 && corrected.b == 40)
        // Past the late-activation window, an activation is for the next gesture again.
        #expect(ring.activated(at: 900_000_000 + PerfRecorder.lateActivationNanos + 1) == nil)
        let fourth = ring.gestureBegan(4, at: 2_000_000_000)
        #expect(fourth.first)
        // A gesture that already was first is not written again, and the activation is spent on it.
        #expect(ring.activated(at: 3_000_000_000) == nil)
        let fifth = ring.gestureBegan(5, at: 3_050_000_000)
        #expect(fifth.first)
        #expect(ring.activated(at: 3_100_000_000) == nil)
        let sixth = ring.gestureBegan(6, at: 3_500_000_000)
        #expect(!sixth.first)
    }

    /// `since_ms` is clamped to the uptime: a span longer than the awake time, past `UInt64` or infinite means every
    /// record, never a trap or a wrapped start; a negative span or NaN means none.
    @Test func aSinceSpanIsClampedToTheUptime() {
        let now: UInt64 = 5_000_000_000
        #expect(PerfStore.span(milliseconds: 1_000, upTo: now) == 1_000_000_000)
        #expect(PerfStore.span(milliseconds: 86_400_000, upTo: now) == now)
        #expect(PerfStore.span(milliseconds: 1e300, upTo: now) == now)
        #expect(PerfStore.span(milliseconds: .infinity, upTo: now) == now)
        #expect(PerfStore.span(milliseconds: -5, upTo: now) == 0)
        #expect(PerfStore.span(milliseconds: .nan, upTo: now) == 0)
        #expect(PerfStore.span(milliseconds: 1, upTo: .max) == 1_000_000)
    }

    /// A started recorder (its own, never the shared one) writes the launch's jsonl and answers `debug.perf` with the
    /// records it took, the first gesture after the activation flagged.
    @MainActor
    @Test func aStartedRecorderWritesItsLaunchAndAnswersWhatItTook() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "perf-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let recorder = PerfRecorder()
        let spans = recorder.start(directory: folder, launch: "test-launch", header: ["bundle": "test"])
        #expect(spans != nil && recorder.isOn)
        #expect(recorder.start(directory: folder, launch: "again", header: [:]) == nil)
        recorder.mark("app_active", activates: true)
        let first = recorder.gestureBegan(1, kind: .window, mode: "in_tree=on")
        let now = DispatchTime.now().uptimeNanoseconds
        recorder.record(PerfEvent(time: now, kind: .step, stepKind: .window, id: 1, gesture: 1, a: 2))
        recorder.record(PerfEvent(time: now + 9_000_000, kind: .phase, stepKind: .window, id: 1, gesture: 1, a: 9), label: "step_ca_commit")
        recorder.gestureEnded(1, kind: .window, steps: 1)
        let second = recorder.gestureBegan(2, kind: .divider, mode: "")
        let data = await recorder.report(sinceMilliseconds: nil, kinds: ["gesture", "mark"], summaryOnly: false)
        let answer = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(first && !second)
        #expect(answer["on"] as? Bool == true && answer["compiled_in"] as? Bool == true)
        let path = try #require(answer["path"] as? String)
        #expect(path.hasSuffix("/test-launch.jsonl"))
        let events = try #require(answer["events"] as? [[String: Any]])
        #expect(events.map { $0["k"] as? String } == ["mark", "gesture", "gesture", "gesture"])
        #expect(events[1]["first"] as? Int == 1 && events[1]["mode"] as? String == "in_tree=on" && events[3]["first"] as? Int == 0)
        let summary = try #require(answer["summary"] as? [String: Any])
        #expect(((summary["steps"] as? [String: Any])?["window"] as? [String: Any])?["max"] as? Double == 9)
        // A main-thread turn over 8 ms during the test adds a busy record: those are left out of the count.
        let lines = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n").filter { !$0.contains("\"k\":\"busy\"") }
        #expect(lines.first?.contains("\"k\":\"header\"") == true && lines.first?.contains("\"bundle\":\"test\"") == true)
        #expect(lines.count == 1 + 6) // the header, the mark, three gesture records, the step and its phase
    }

    /// Pruning deletes only finished launches' files, oldest first: a running instance's (its pid alive), a folder or any
    /// other file named `.jsonl` stays, however far past the cap.
    @Test func pruningDeletesOnlyFinishedLaunchesFiles() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "perf-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let gone = Int32.max // no such process
        let live = ProcessInfo.processInfo.processIdentifier
        let finished = ["20261201-010203-\(gone).jsonl", "20261201-010203-\(gone).1.jsonl"]
        let kept = ["20261201-010204-\(live).jsonl", "notes.jsonl", "20261201-010205-1x.jsonl"]
        for name in finished + kept { try Data(repeating: 1, count: 10).write(to: folder.appending(path: name)) }
        let directory = "20261201-010206-\(gone).jsonl"
        try FileManager.default.createDirectory(at: folder.appending(path: directory, directoryHint: .isDirectory),
                                                withIntermediateDirectories: true)
        #expect(PerfFile.launchProcess(named: finished[1]) == gone && PerfFile.launchProcess(named: kept[1]) == nil)
        PerfFile.prune(folder, keeping: 0, except: [])
        let left = Set(try FileManager.default.contentsOfDirectory(atPath: folder.path))
        #expect(left == Set(kept + [directory]), "pruning left \(left.sorted())")
    }

    @Test func aLineIsOneJSONObjectWithItsLabel() throws {
        let labels = ["", "pane_content.\"Odd\"\nView"]
        let event = PerfEvent(time: 42, kind: .phase, stepKind: .divider, name: 1, id: 7, gesture: 3, a: 1.23456, b: .nan)
        var text = ""
        PerfLine.append(event, labels: labels, to: &text)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect(object["k"] as? String == "phase" && object["t"] as? Int == 42)
        #expect(object["p"] as? String == labels[1] && object["sk"] as? String == "divider")
        #expect(object["ms"] as? Double == 1.235 && object["v"] as? Double == -1)
        #expect(object["step"] as? Int == 7 && object["g"] as? Int == 3)
    }

    /// A tick's period keeps six decimals: a reader building its frame grid from three (16.667 ms) drifts 0.33 us a
    /// frame, a frame over a long gesture.
    @Test func aTicksPeriodKeepsSixDecimals() throws {
        let event = PerfEvent(time: 1, kind: .tick, id: 2, gesture: 1, a: 1_000.0 / 60, b: 1.23456, c: 2)
        var text = ""
        PerfLine.append(event, labels: [""], to: &text)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect(object["period_ms"] as? Double == 16.666667 && object["x"] as? Double == 1.235)
    }

    /// Ticks at 60 Hz with the pointer 10 pt further at each, and a step per frame that commits 3.5 ms after its tick.
    private func gesture(frames: Int, missing: Set<Int> = []) -> (ticks: [PerfEvent], steps: [PerfSummary.Step]) {
        var ticks: [PerfEvent] = [], steps: [PerfSummary.Step] = []
        for index in 0..<frames {
            let vsync = Self.origin + UInt64(Double(index) * Self.period)
            let ran = vsync + 1_000_000
            ticks.append(PerfEvent(time: vsync, kind: .tick, id: ran, gesture: 1, a: Self.period / 1_000_000, b: 100 + 10 * Double(index), c: 50))
            guard !missing.contains(index) else { continue }
            var step = PerfSummary.Step(kind: .divider, gesture: 1, start: ran + 500_000, inputMilliseconds: 2.5)
            step.commitAt = ran + 3_500_000
            steps.append(step)
        }
        return (ticks, steps)
    }

    @Test func aGestureWhoseEdgeKeepsUpSkipsNoFrame() {
        let (ticks, steps) = gesture(frames: 30)
        let frames = PerfSkippedFrames(ticks: ticks, steps: steps)
        #expect(frames.pointerFrames == 29 && frames.skipped == 0 && frames.longestRun == 0)
        #expect(abs((frames.periodMilliseconds ?? 0) - 16.667) < 0.01)
    }

    @Test func framesWithNoCommittedStepAreSkipped() {
        let (ticks, steps) = gesture(frames: 30, missing: [10, 11, 12, 20])
        let frames = PerfSkippedFrames(ticks: ticks, steps: steps)
        #expect(frames.skipped == 4 && frames.longestRun == 3)
        #expect(frames.json()["skipped_per_1000"] as? Double == 137.931)
    }

    @Test func theSummaryComparesTheFirstGestureAfterAnActivationWithTheRest() throws {
        let labels = ["", "step_ca_commit"]
        var events: [PerfEvent] = []
        func addGesture(_ id: UInt32, first: Bool, at start: UInt64, stepMilliseconds: [Double]) {
            events.append(PerfEvent(time: start, kind: .gesture, stepKind: .window, flags: first ? PerfEvent.firstSinceActivation : 0,
                                    id: UInt64(id), gesture: id, a: first ? 80 : 4_000))
            for (index, ms) in stepMilliseconds.enumerated() {
                let step = UInt64(id) * 100 + UInt64(index)
                let begun = start + UInt64(index) * 16_000_000
                events.append(PerfEvent(time: begun, kind: .step, stepKind: .window, id: step, gesture: id, a: 3))
                events.append(PerfEvent(time: begun + UInt64(ms * 1_000_000), kind: .phase, stepKind: .window, name: 1, id: step,
                                        gesture: id, a: ms))
            }
        }
        addGesture(1, first: true, at: 1_000_000_000, stepMilliseconds: [48, 12, 6])
        addGesture(2, first: false, at: 3_000_000_000, stepMilliseconds: [5, 6, 7])
        events.append(PerfEvent(time: 1_010_000_000, kind: .busy, name: 0, flags: PerfEvent.stepped, gesture: 1, a: 52, b: 40))
        let json = PerfSummary(events: events, labels: labels, now: 4_000_000_000).json()
        let compare = try #require(json["first_vs_rest"] as? [String: [String: Any]])
        let first = try #require(compare["first"]), rest = try #require(compare["rest"])
        #expect(first["gestures"] as? Int == 1 && rest["gestures"] as? Int == 1)
        #expect((first["step_ms"] as? [String: Any])?["max"] as? Double == 48)
        #expect((rest["step_ms"] as? [String: Any])?["max"] as? Double == 7)
        #expect(first["busy_over_8ms"] as? Int == 1 && rest["busy_over_8ms"] as? Int == 0)
        let rows = try #require(json["gestures"] as? [[String: Any]])
        #expect(rows.map { $0["g"] as? Int } == [1, 2])
        #expect(rows[0]["first_step_ms"] as? Double == 48 && rows[0]["since_activation_ms"] as? Double == 80)
        #expect((json["steps"] as? [String: Any])?["window"] != nil)
    }
}
#endif
