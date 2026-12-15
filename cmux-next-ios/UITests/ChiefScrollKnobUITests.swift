import XCTest

/// Aziz, 2026-12-08: "The only time the indicator should change is when we scroll up to load new
/// pages (so that the indicator reflects the new pages because we need to sometimes newly fetch
/// the pages from the Mac as we move up)."
///
/// Chief's conversation holds a window of about 1,500 messages at most: the side far from the reader
/// leaves memory and comes back as pages. The system's scroll indicator shows the place in the
/// rows held, so it moved and changed length each time the window did. The app draws its own
/// (`ConversationScrollKnob`), at the reader's place in the whole conversation the phone knows
/// (`ConversationScrollKnobModel`).
///
/// The app's probe (`CMUX_CONVERSATION_KNOB_PROBE=1`) runs every way of placing the indicator
/// over the same layouts: `anchored` (the one drawn), `held` (the system's place in the rows
/// held) and the ways tried first (`mean`, `heights`, `extent`). It measures how far
/// each one's bar moved across every change of the window, and the bench recorder
/// (`ChiefBenchRecorder`, `cmux-next-ios/verify/chief-bench.md`) reads every bar every display
/// frame. A scenario fails when the bar drawn moves more than `bar` points while nothing but
/// the window changed, moves while the rows stand still, or runs against the scroll; and when
/// the system's place did not move in the same run (the scenario would prove nothing).
class ChiefScrollKnobCase: ChiefBenchCase {
    /// The most the bar may move, or change length, when only the window changed (pt).
    static let bar = 0.5
    /// A change of the window alone: nothing in the conversation, or in the reader's place, did.
    static let windowOnly: Set<String> = ["trim-older", "trim-newer", "page-older-known", "page-newer-known"]
    static let probe = ["CMUX_CONVERSATION_KNOB_PROBE": "1"]

    // MARK: Steps

    /// `pages` pages up, a rest, back to the newest message through the phone's history, a rest,
    /// `pages` up again (each page known now), real flings, and the jump.
    @MainActor
    func trip(pages: Int) throws {
        let wait = TimeInterval(max(120, pages * 3))
        send("begin", ["name": "knob-up", "trace": true])
        send("deep", ["pages": pages], timeout: wait)
        send("end")
        send("begin", ["name": "knob-rest-up", "still": true])
        pause(2)
        send("end")
        shot("knob-up")
        send("begin", ["name": "knob-down"])
        send("deep", ["pages": pages + 40, "newer": true], timeout: wait)
        pause(1)
        send("end")
        let down = try XCTUnwrap(state(), "the runner's state")
        XCTAssertEqual(down["atNewest"] as? Bool, true, "back down, the window holds the newest message (state \(down))")
        send("begin", ["name": "knob-rest-down", "still": true])
        pause(2)
        send("end")
        // Up again as far as the phone knows the conversation, less two pages: every page on
        // the way is one it has read before.
        let low = try XCTUnwrap(down["oldest"] as? Int), known = try XCTUnwrap(down["knownOldest"] as? Int)
        let again = (low - known) / 50 - 2
        XCTAssertGreaterThan(again, 20, "back down, the window (from message \(low)) is far from the oldest message known (\(known))")
        send("begin", ["name": "knob-up-again", "trace": true])
        // Read half way: there the reader is in the middle of what the phone knows and at the top
        // of the rows held. At the end of the way both bars are near the top of the track (two
        // pages short of the oldest message known), 5 to 7 pt apart, which says little.
        send("deep", ["pages": again / 2], timeout: wait)
        let far = Self.knobNow(try XCTUnwrap(state()))
        send("deep", ["pages": again - again / 2], timeout: wait)
        send("end")
        send("begin", ["name": "knob-flings"])
        for _ in 0..<8 {
            fling(towardOlder: false)
            pause(0.25)
        }
        for _ in 0..<8 {
            fling(towardOlder: true)
            pause(0.25)
        }
        pause(2)
        send("end")
        shot("knob-flung")
        send("begin", ["name": "knob-jump"])
        send("bottom")
        pause(2)
        send("end")
        let jumped = try XCTUnwrap(state(), "the runner's state")
        // At the newest message the bar ends at the end of its track.
        let track = try XCTUnwrap(jumped["knobTrack"] as? [Double]), bar = try XCTUnwrap(Self.knobNow(jumped)["anchored"])
        XCTAssertEqual(bar[0] + bar[1], track[1] - 3, accuracy: Self.bar, "on the newest message the bar ends at the end of its track (state \(jumped))")
        // And half way up it was half way up: nowhere near where the system's place in the rows
        // held put it (66 to 206 pt apart on a 519 pt track in a run of this trip).
        let ours = try XCTUnwrap(far["anchored"], "the app's bar half way up (\(far))"), system = try XCTUnwrap(far["held"], "the place in the rows held (\(far))")
        XCTAssertGreaterThan(abs(ours[0] - system[0]), 40, "half way up, the app's place \(ours[0]) is not the place in the rows held \(system[0])")
    }

    /// 44 pages up (the phone knows 2,200 messages), the jump back to the newest message (the
    /// window holds the newest page again), then real flings up through the pages known, down
    /// again, a rest and a flash; then the same flings from the top of a window near its bound,
    /// which trims its newest side as the pages land. Returns each look's result.
    @MainActor
    func tour(mode: String) throws -> [[String: Any]] {
        defer { app?.terminate() }
        var results: [[String: Any]] = []
        for look in ["light", "dark"] {
            try launch(fresh: true, history: 6_000, appearance: look, environment: Self.probe)
            send("open")
            pause(2)
            // Whose indicator shows, for this launch only: a launch argument would be kept by
            // the app and met by every test after this one.
            send("knob", ["mode": mode])
            send("deep", ["pages": 44], timeout: 120)
            send("bottom")
            pause(2)
            send("begin", ["name": "tour-\(mode)-\(look)", "trace": true])
            for (towardOlder, flings) in [(true, 14), (false, 8)] {
                for _ in 0..<flings {
                    fling(towardOlder: towardOlder)
                    pause(0.35)
                }
                // The scroll rests, and the indicator goes.
                pause(3.5)
            }
            // Shown for a moment, as when the screen appears.
            send("flash")
            pause(2.5)
            send("end")
            shot("tour-\(mode)-\(look)")
            // A window near its bound: up through pages known until it holds 1,450 messages (the
            // bench's own scroll), then real flings from its top. The second page they bring takes
            // it past 1,500, and its newest side leaves memory under the fling.
            let held = try XCTUnwrap(try XCTUnwrap(state(), "the runner's state")["messages"] as? Int, "the messages held")
            send("deep", ["pages": max(0, (1_450 - held) / 50)], timeout: 120)
            pause(2)
            send("begin", ["name": "tour-far-\(mode)-\(look)", "trace": true])
            for (towardOlder, flings) in [(true, 12), (false, 6)] {
                for _ in 0..<flings {
                    fling(towardOlder: towardOlder)
                    pause(0.35)
                }
                pause(3.5)
            }
            send("end")
            shot("tour-far-\(mode)-\(look)")
            results.append(try finish("knob-tour-\(mode)-\(look)"))
            app.terminate()
            removeChannel()
        }
        return results
    }

    // MARK: Judging

    struct Knob {
        var events: [String: (count: Int, top: Double, length: Double)] = [:]
        var stillFrames = 0, stillTop = 0.0, stillLength = 0.0
        var scrollFrames = 0, backward = 0, backwardMax = 0.0, stepError = 0.0
    }

    /// One way's numbers, over `phases` (all of them when nil).
    static func knob(_ result: [String: Any], kind: String, phases: [String]? = nil) -> Knob {
        var knob = Knob()
        for phase in result["phases"] as? [[String: Any]] ?? [] {
            if let phases, !phases.contains(phase["name"] as? String ?? "") { continue }
            guard let one = (phase["knob"] as? [String: Any])?[kind] as? [String: Any] else { continue }
            func number(_ key: String) -> Double { (one[key] as? NSNumber)?.doubleValue ?? 0 }
            knob.stillFrames += Int(number("stillFrames"))
            knob.stillTop = max(knob.stillTop, number("stillTopMax"))
            knob.stillLength = max(knob.stillLength, number("stillLengthMax"))
            knob.scrollFrames += Int(number("scrollFrames"))
            knob.backward += Int(number("backward"))
            knob.backwardMax = max(knob.backwardMax, number("backwardMax"))
            knob.stepError = max(knob.stepError, number("stepErrorMax"))
            for (name, value) in one["events"] as? [String: [String: Any]] ?? [:] {
                var entry = knob.events[name] ?? (0, 0, 0)
                entry.count += (value["count"] as? NSNumber)?.intValue ?? 0
                entry.top = max(entry.top, (value["topMax"] as? NSNumber)?.doubleValue ?? 0)
                entry.length = max(entry.length, (value["lengthMax"] as? NSNumber)?.doubleValue ?? 0)
                knob.events[name] = entry
            }
        }
        return knob
    }

    static func knobNow(_ state: [String: Any]) -> [String: [Double]] {
        state["knob"] as? [String: [Double]] ?? [:]
    }

    /// Holds the bar drawn to the request: across each change of the window alone it does not
    /// move, it stands still while the rows do, and it never runs against the scroll. `expecting`
    /// are the changes the scenario must have made; with `system`, the system's place in the rows
    /// held must have moved across them (or the run proves nothing).
    func judgeKnob(_ result: [String: Any], expecting: [String], system: Bool = true) {
        let ours = Self.knob(result, kind: "anchored")
        var line = "CMUX_CHIEF_KNOB \(result["scenario"] as? String ?? "")"
        for kind in ["anchored", "held", "mean", "heights", "extent"] {
            let knob = Self.knob(result, kind: kind)
            var worst = 0.0, growth = 0.0
            for (name, event) in knob.events where name.split(separator: "+").allSatisfy({ Self.windowOnly.contains(String($0)) }) {
                worst = max(worst, event.top)
                growth = max(growth, event.length)
            }
            line += String(format: " %@: window %.2f/%.2f still %.2f backward %d step %.3f;", kind, worst, growth, knob.stillTop, knob.backward, knob.stepError)
        }
        print(line)
        for (name, event) in ours.events where name.split(separator: "+").allSatisfy({ Self.windowOnly.contains(String($0)) }) {
            XCTAssertLessThanOrEqual(event.top, Self.bar, "\(name) (\(event.count) times) moved the bar \(event.top) pt: only the window changed")
            XCTAssertLessThanOrEqual(event.length, Self.bar, "\(name) (\(event.count) times) changed the bar's length by \(event.length) pt: only the window changed")
        }
        for name in expecting {
            XCTAssertGreaterThan(ours.events[name]?.count ?? 0, 0, "the scenario made no \(name) (\(ours.events.keys.sorted()))")
        }
        XCTAssertGreaterThan(ours.stillFrames, 30, "the bar was read while the rows stood still")
        XCTAssertLessThanOrEqual(ours.stillTop, Self.bar, "the bar moved \(ours.stillTop) pt between two frames in which no row moved and nothing changed")
        XCTAssertLessThanOrEqual(ours.stillLength, Self.bar, "the bar's length changed \(ours.stillLength) pt between two frames in which nothing changed")
        XCTAssertEqual(ours.backward, 0, "the bar ran against the scroll in \(ours.backward) of \(ours.scrollFrames) frames (by up to \(ours.backwardMax) pt)")
        XCTAssertLessThanOrEqual(ours.stepError, Self.bar, "a frame's bar step was \(ours.stepError) pt off the scroll's share of the track")
        guard system else { return }
        let held = Self.knob(result, kind: "held")
        var moved = 0.0
        for (name, event) in held.events where Self.windowOnly.contains(name) { moved = max(moved, event.top) }
        XCTAssertGreaterThan(moved, 5, "the system's place in the rows held did not move in this run (\(held.events)): the scenario shows nothing")
    }
}

/// The scenarios every change to the conversation's scrolling runs (FlowSuite
/// `chief-scroll-indicator-whole-conversation`).
final class ChiefScrollKnobUITests: ChiefScrollKnobCase {
    /// 3,000 messages up a 6,000 message conversation (the newest side leaves memory), back
    /// down through the phone's history (the oldest side leaves), up again through pages the
    /// server sends a second time, real flings both ways, and the jump to the newest message.
    @MainActor
    func testTheIndicatorHoldsStillWhileTheWindowMoves() throws {
        defer { app?.terminate() }
        try launch(fresh: true, history: 6_000, environment: Self.probe)
        send("open")
        pause(2.5)
        try trip(pages: 60)
        let result = try finish("knob")
        judgeKnob(result, expecting: ["trim-older", "trim-newer", "page-older-known", "page-newer-known"])
        judge(result, still: ["knob-rest-up", "knob-rest-down"])
    }

    /// The app's bar is the system's bar: in a conversation held whole, where the system's
    /// place is right, both are drawn in the same place, the same size, from the first message
    /// to the newest, light and dark; in a short conversation (a long bar) and a long one (the
    /// shortest bar). Both are there a moment after a flash and gone after it.
    @MainActor
    func testTheBarIsTheSystemsBar() throws {
        defer { app?.terminate() }
        for (look, history, stops, step) in [("light", 400, 13, 4.3), ("dark", 400, 13, 4.3), ("light", 40, 6, 1.1), ("dark", 40, 6, 1.1)] {
            try launch(fresh: true, history: history, appearance: look)
            send("open")
            pause(2.5)
            // Every message in memory: no page lands between two readings.
            send("deep", ["pages": history / 50 + 2], timeout: 60)
            send("scroll", ["screens": -1_000, "times": 1])
            pause(1)
            let whole = try XCTUnwrap(state(), "the runner's state")
            XCTAssertEqual(whole["messages"] as? Int, history, "\(look), \(history): the conversation is held whole (state \(whole))")
            var lines: [String] = []
            for stop in 0..<stops {
                send("knob", ["mode": "system"])
                send("flash")
                send("wait", ["ms": 650])
                let system = try XCTUnwrap(state()?["knobSystem"] as? [Double], "\(look), \(history), stop \(stop): UIKit's indicator (state \(state() ?? [:]))")
                if stop == 0 || stop == stops / 2 { shot("bar-system-\(look)-\(history)-\(stop)") }
                send("knob", ["mode": "app"])
                send("flash")
                send("wait", ["ms": 650])
                let now = try XCTUnwrap(state(), "the runner's state")
                let own = try XCTUnwrap(now["knobOwn"] as? [Double], "\(look), \(history), stop \(stop): the app's indicator (state \(now))")
                if stop == 0 || stop == stops / 2 { shot("bar-app-\(look)-\(history)-\(stop)") }
                lines.append("\(look) \(history) \(stop) system=\(system) own=\(own) scroll=\(now["knobScroll"] ?? "-") track=\(now["knobTrack"] ?? "-")")
                XCTAssertGreaterThan(system[4], 0.9, "\(look), \(history), stop \(stop): the system's bar shows 0.65 s into a flash (alpha \(system[4]))")
                XCTAssertGreaterThan(own[4], 0.9, "\(look), \(history), stop \(stop): the app's bar shows 0.65 s into a flash (alpha \(own[4]))")
                for (index, edge) in ["left", "top", "width", "height"].enumerated() {
                    XCTAssertEqual(own[index], system[index], accuracy: Self.bar,
                                   "\(look), \(history), stop \(stop): the app's bar \(edge) \(own[index]) against the system's \(system[index]) (app \(own), system \(system))")
                }
                // Toward the newest message: the last stops rest on it.
                send("scroll", ["screens": stop < stops - 3 ? step : 1_000, "times": 1])
                pause(0.6)
            }
            let attachment = XCTAttachment(string: lines.joined(separator: "\n"))
            attachment.name = "chief-knob-bars-\(look)-\(history)"
            attachment.lifetime = .keepAlways
            add(attachment)
            // A flash is over 1.5 s after it began, as the system's is.
            send("wait", ["ms": 1500])
            let rested = try XCTUnwrap(state(), "the runner's state")
            XCTAssertLessThan((rested["knobOwn"] as? [Double])?[4] ?? 0, 0.05, "\(look), \(history): the bar goes after its flash (state \(rested))")
            app.terminate()
            removeChannel()
        }
    }

    /// A real finger takes the bar (a hold, then a drag) and moves through the conversation:
    /// the bar follows the finger, the window follows the bar, and a tap or a swipe that starts
    /// on the bar's strip still scrolls the transcript.
    @MainActor
    func testARealFingerDragsTheIndicator() throws {
        defer { app?.terminate() }
        try launch(fresh: true, history: 6_000, environment: Self.probe)
        send("open")
        pause(2.5)
        send("deep", ["pages": 44], timeout: 120)
        send("bottom")
        pause(1.5)
        // The bar on screen, at the end of its track.
        send("knob", ["stay": true])
        send("wait", ["ms": 200])
        let start = try XCTUnwrap(state(), "the runner's state")
        let own = try XCTUnwrap(start["knobOwn"] as? [Double], "the app's bar on screen (state \(start))")
        let track = try XCTUnwrap(start["knobTrack"] as? [Double], "the bar's track (state \(start))")
        XCTAssertGreaterThan(own[4], 0.9, "the bar shows (state \(start))")
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let grab = origin.withOffset(CGVector(dx: own[0] + own[2] / 2, dy: own[1] + own[3] / 2))
        // To 15% of the track: 1,950 of the 2,300 messages known above it, more than a window
        // holds, so pages land on the way and the newest side leaves memory.
        let wanted = track[0] + 3 + (track[1] - 6 - own[3]) * 0.15
        let drop = origin.withOffset(CGVector(dx: own[0] + own[2] / 2, dy: wanted + own[3] / 2))
        send("begin", ["name": "finger-drag"])
        // The finger rests where it stopped while the pages on the way land (39 of them): 8 s, as
        // a host under load lands about 4 a second (25 in the 4.6 s a 2.5 s hold gave, where a
        // quiet one landed 37), and the bar is held to the place, not to how fast it got there.
        grab.press(forDuration: 0.5, thenDragTo: drop, withVelocity: XCUIGestureVelocity(rawValue: 220), thenHoldForDuration: 8)
        // The runner writes its state when it answers a command: one more, so the state read
        // next is the state after the finger left.
        send("wait", ["ms": 600])
        send("end")
        shot("finger-dragged")
        let there = try XCTUnwrap(state(), "the runner's state")
        let bar = try XCTUnwrap(Self.knobNow(there)["anchored"], "the app's bar (state \(there))")
        XCTAssertEqual(track[0] + bar[0], wanted, accuracy: 12, "the bar is where the finger left it (state \(there))")
        XCTAssertEqual(there["atNewest"] as? Bool, false, "1,950 messages up, the window left the newest message (state \(there))")
        XCTAssertLessThan(there["oldest"] as? Int ?? .max, 4_300, "pages landed on the way: the rows reach the place (state \(there))")
        XCTAssertLessThanOrEqual(there["messages"] as? Int ?? .max, 1_600, "the window is bounded after the drag (state \(there))")
        // A swipe that starts on the bar scrolls the transcript, as anywhere else: only a finger
        // that rests on it takes it.
        send("wait", ["ms": 1600])
        send("knob", ["stay": true])
        send("wait", ["ms": 200])
        let shown = try XCTUnwrap(state(), "the runner's state")
        let again = try XCTUnwrap(shown["knobOwn"] as? [Double], "the app's bar on screen (state \(shown))")
        let before = try XCTUnwrap(Self.knobNow(shown)["anchored"], "the app's bar (state \(shown))")
        let onBar = origin.withOffset(CGVector(dx: again[0] + again[2] / 2, dy: again[1] + again[3] / 2))
        onBar.press(forDuration: 0.01, thenDragTo: origin.withOffset(CGVector(dx: again[0] + again[2] / 2, dy: again[1] + again[3] / 2 + 250)),
                    withVelocity: XCUIGestureVelocity(rawValue: 1500), thenHoldForDuration: 0)
        pause(2)
        send("wait", ["ms": 300])
        let swiped = try XCTUnwrap(state(), "the runner's state")
        let after = try XCTUnwrap(Self.knobNow(swiped)["anchored"], "the app's bar (state \(swiped))")
        // 250 pt of 480,000: a tenth of a point of the bar's travel is 100 pt of scroll.
        XCTAssertLessThan(after[0], before[0] - 0.1, "a swipe that starts on the bar scrolled toward older messages (bar top \(before[0]) to \(after[0]))")
        let result = try finish("knob-finger")
        let finger = Self.knob(result, kind: "anchored", phases: ["finger-drag"])
        XCTAssertNil(finger.events["page-older-new"], "every page on the way was known (\(finger.events))")
        XCTAssertGreaterThan(finger.events.filter { $0.key.contains("page-older-known") }.reduce(0) { $0 + $1.value.count }, 5, "the drag read pages on its way (\(finger.events))")
    }

    /// A finger that drags the indicator past the rows held reaches them: pages land on the
    /// way, the bar ends where the finger put it, and its end is the newest message.
    @MainActor
    func testAFingerOnTheIndicatorReachesRowsNotHeld() throws {
        defer { app?.terminate() }
        try launch(fresh: true, history: 6_000, environment: Self.probe)
        send("open")
        pause(2.5)
        send("deep", ["pages": 60], timeout: 180)
        send("bottom")
        pause(1.5)
        let start = try XCTUnwrap(state(), "the runner's state")
        let oldest = try XCTUnwrap(start["knownOldest"] as? Int), newest = try XCTUnwrap(start["knownNewest"] as? Int)
        XCTAssertGreaterThan(newest - oldest, 2_900, "60 pages up and back, the phone knows 3,000 messages (state \(start))")
        XCTAssertGreaterThan(start["oldest"] as? Int ?? 0, oldest + 1_000, "back at the newest message the window is away from the oldest known (state \(start))")
        send("begin", ["name": "seek-up"])
        send("seek", ["place": 0.3, "tries": 600], timeout: 120)
        send("wait", ["ms": 600])
        send("end")
        let there = try XCTUnwrap(state(), "the runner's state")
        let track = try XCTUnwrap(there["knobTrack"] as? [Double]), bar = try XCTUnwrap((there["knob"] as? [String: [Double]])?["anchored"])
        let place = (bar[0] - 3) / (track[1] - 6 - bar[1])
        XCTAssertEqual(place, 0.3, accuracy: 0.02, "dragged to 0.3 of the conversation, the reader is at \(place) (state \(there))")
        XCTAssertEqual(there["atNewest"] as? Bool, false, "0.3 of 3,000 messages is outside a window at the newest message (state \(there))")
        shot("seek-up")
        send("seek", ["place": 1.0, "tries": 600], timeout: 120)
        send("wait", ["ms": 800])
        let back = try XCTUnwrap(state(), "the runner's state")
        XCTAssertEqual(back["atNewest"] as? Bool, true, "dragged to the end, the window holds the newest message (state \(back))")
        XCTAssertEqual(back["newest"] as? Int, back["head"] as? Int, "dragged to the end, the newest row is the conversation's newest message (state \(back))")
        let result = try finish("knob-seek")
        // The window moved under the finger; the conversation stayed what it was.
        let seek = Self.knob(result, kind: "anchored", phases: ["seek-up"])
        XCTAssertNil(seek.events["page-older-new"], "every page on the way was known (\(seek.events))")
        XCTAssertGreaterThan(seek.events["page-older-known"]?.count ?? 0, 10, "the drag read pages on its way (\(seek.events))")
    }
}

/// The long scenarios: the numbers `verify/chief-bench.md` quotes.
final class ChiefScrollKnobDeepUITests: ChiefScrollKnobCase {
    /// The same on the bench's 20,000 messages, 10,000 of them up and back: the numbers
    /// `verify/chief-bench.md` quotes. Long (several minutes).
    @MainActor
    func testTenThousandMessagesUpAndBack() throws {
        defer { app?.terminate() }
        try launch(fresh: true, environment: Self.probe)
        send("open")
        pause(2.5)
        try trip(pages: 200)
        let result = try finish("knob-deep")
        judgeKnob(result, expecting: ["trim-older", "trim-newer", "page-older-known", "page-newer-known"])
        judge(result, still: ["knob-rest-up", "knob-rest-down"])
    }

    /// A relaunch: the phone holds history this run has not measured. The indicator starts at
    /// the place in all of it, and reading up through it changes nothing but the scroll, with
    /// the heights the earlier run measured and without them.
    @MainActor
    func testHistoryFromAnEarlierRunHoldsStill() throws {
        defer { app?.terminate() }
        for (name, extra) in [("kept", [String: String]()), ("kept-estimated", ["CMUX_CONVERSATION_KNOB_NO_STORED_HEIGHTS": "1"])] {
            try launch(fresh: true, history: 6_000, environment: Self.probe)
            send("open")
            pause(2.5)
            send("deep", ["pages": 44], timeout: 120)
            send("bottom")
            pause(2)
            let first = try XCTUnwrap(state(), "the runner's state")
            let known = try XCTUnwrap(first["knownOldest"] as? Int, "the indicator's model knows a stretch (state \(first))")
            XCTAssertLessThanOrEqual(known, 3_850, "44 pages up, the phone knows the conversation from message \(known)")
            // The app leaves the foreground (history and the measured heights are kept), then a cold launch.
            XCUIDevice.shared.press(.home)
            _ = app.wait(for: .runningBackground, timeout: 10)
            pause(1.5)
            app.terminate()
            removeChannel()

            try launch(fresh: false, history: 6_000, environment: Self.probe.merging(extra) { $1 })
            send("open")
            send("wait", ["ms": 3000])
            let opened = try XCTUnwrap(state(), "the runner's state")
            let stored = try XCTUnwrap(opened["knownOldest"] as? Int, "the indicator's model knows a stretch (state \(opened))")
            XCTAssertLessThanOrEqual(stored, known, "\(name): on a relaunch the indicator counts the history the phone holds, from message \(known); it counts from \(stored)")
            send("begin", ["name": "\(name)-up"])
            send("deep", ["pages": 40], timeout: 120)
            send("end")
            send("begin", ["name": "\(name)-rest", "still": true])
            pause(2)
            send("end")
            send("begin", ["name": "\(name)-flings"])
            for _ in 0..<5 {
                fling(towardOlder: false)
                pause(0.25)
            }
            for _ in 0..<5 {
                fling(towardOlder: true)
                pause(0.25)
            }
            pause(2)
            send("end")
            send("begin", ["name": "\(name)-down"])
            send("deep", ["pages": 80, "newer": true], timeout: 120)
            pause(1)
            send("end")
            let result = try finish("knob-\(name)")
            judgeKnob(result, expecting: ["page-older-known", "trim-newer"], system: false)
            // Every page read on the way up was known when the conversation opened.
            let up = Self.knob(result, kind: "anchored", phases: ["\(name)-up"])
            XCTAssertNil(up.events["page-older-new"], "\(name): a page of history the phone already held counted as new (\(up.events))")
            judge(result, still: ["\(name)-rest"])
            app.terminate()
            removeChannel()
        }
    }
}

/// Recordings of each indicator (`video`).
final class ChiefScrollKnobTourUITests: ChiefScrollKnobCase {
    /// The indicator through real flings, recorded (`video`) and traced frame by frame, light
    /// and dark: pages the phone knows land under the flings, and the bar goes on as if the
    /// conversation were held whole.
    @MainActor
    func testTourOfTheAppsIndicator() throws {
        for result in try tour(mode: "app") {
            judgeKnob(result, expecting: ["page-older-known"])
        }
    }

    /// The same with the system's indicator (`devswitch.conversation.knob` `system`): the bar
    /// jumps as each page lands. Nothing is held to a number; the recording is the "before".
    @MainActor
    func testTourOfTheSystemsIndicator() throws {
        for result in try tour(mode: "system") {
            let held = Self.knob(result, kind: "held")
            XCTAssertGreaterThan(held.events["page-older-known"]?.top ?? 0, 5, "the system's place did not move as pages landed (\(held.events)): the recording shows nothing")
        }
    }
}
