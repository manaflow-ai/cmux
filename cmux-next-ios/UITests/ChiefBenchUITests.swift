import XCTest

/// The Chief conversation bench (`cmux-next-ios/verify/chief-bench.md`): the shipped conversation
/// screen, store and SQLite history over a bench Chief (`ChiefBenchBackend`) that holds a history
/// of any length and streams and bursts as fast as asked. Each test is one scenario; inside the
/// app `ChiefBenchRunner` runs the commands sent here and `ChiefBenchRecorder` measures each phase
/// (frames and main-thread time per frame, how far rows moved, memory and what the window holds).
///
/// Every scenario prints `CMUX_CHIEF_BENCH_JSON {...}` and attaches the same JSON
/// (`chief-bench-<scenario>`); `scripts/chief-bench.py` turns runs into the before/after table.
/// A scenario fails on what does not depend on the host: a row that moved under a still reader
/// by more than 0.5 pt, and a window or kept-history count past its cap. Frame times on a shared
/// simulator host are reported, never asserted.
///
/// No element query runs inside a measured phase (a query snapshots the app on its main thread):
/// touches go to coordinates, and typing is the runner's.
final class ChiefBenchUITests: ChiefBenchCase {
    // MARK: Scenarios

    /// Open: a first open on a long history, the tab left and shown again, and a relaunch
    /// that shows the kept rows while the server's page is 1.5 s away.
    @MainActor
    func testOpen() throws {
        defer { app?.terminate() }
        try launch(fresh: true)
        send("begin", ["name": "open-cold", "still": true, "trace": true])
        send("open")
        pause(3)
        send("end")
        shot("open-cold")
        send("close")
        pause(1.2)
        send("begin", ["name": "open-again", "still": true, "trace": true])
        send("open")
        pause(2.5)
        send("end")
        let first = try finish("open")

        // The app leaves the foreground (the transcript is kept), then a cold launch.
        XCUIDevice.shared.press(.home)
        _ = app.wait(for: .runningBackground, timeout: 10)
        pause(1.5)
        app.terminate()
        removeChannel()
        try launch(fresh: false, pageDelayMs: 1500)
        send("begin", ["name": "open-kept", "still": true, "trace": true])
        send("open")
        pause(4)
        send("end")
        shot("open-kept")
        let kept = try finish("open-kept")
        judge(first, still: ["open-cold", "open-again"])
        judge(kept, still: ["open-kept"])
    }

    /// History: flings toward older messages and back, then a reader who goes 10,000 messages
    /// up, rests there, comes 3,000 back down, and returns to the newest message.
    @MainActor
    func testHistory() throws {
        defer { app?.terminate() }
        try launch(fresh: true)
        send("open")
        pause(2.5)
        send("begin", ["name": "fling-older", "trace": true])
        for _ in 0..<12 {
            fling(towardOlder: true)
            pause(0.25)
        }
        pause(2)
        send("end")
        send("begin", ["name": "fling-newer"])
        for _ in 0..<14 {
            fling(towardOlder: false)
            pause(0.25)
        }
        pause(2)
        send("end")
        shot("history-back-at-bottom")
        send("begin", ["name": "deep-older", "trace": true])
        send("deep", ["pages": 200], timeout: 300)
        send("end")
        send("begin", ["name": "deep-rest", "still": true])
        pause(3)
        send("end")
        shot("history-deep")
        send("begin", ["name": "deep-fling"])
        for _ in 0..<6 {
            fling(towardOlder: false)
            pause(0.25)
        }
        for _ in 0..<6 {
            fling(towardOlder: true)
            pause(0.25)
        }
        pause(2)
        send("end")
        // Back down through what left memory: pages read from the phone's history.
        send("begin", ["name": "deep-newer"])
        send("deep", ["pages": 60, "newer": true], timeout: 300)
        send("end")
        send("begin", ["name": "newer-fling", "trace": true])
        for _ in 0..<8 {
            fling(towardOlder: false)
            pause(0.25)
        }
        pause(2)
        send("end")
        shot("history-coming-down")
        send("begin", ["name": "return-newest"])
        send("bottom")
        pause(3)
        send("end")
        shot("history-returned")
        judge(try finish("history"), still: ["deep-rest"])
    }

    /// Replies for a reader at the bottom (typing dots, then the message: nothing draws a reply
    /// before its message arrives): one, twelve at once, then bursts of fifty messages ten times
    /// a second.
    @MainActor
    func testStreaming() throws {
        defer { app?.terminate() }
        try launch(fresh: true)
        send("open")
        pause(2.5)
        send("begin", ["name": "stream-one", "trace": true])
        send("stream", ["runs": 1, "words": 400, "wps": 200, "wait": true], timeout: 60)
        pause(1.2)
        send("end")
        shot("stream-one-landed")
        send("begin", ["name": "stream-bulk", "trace": true])
        send("stream", ["runs": 12, "words": 300, "wps": 600, "wait": true], timeout: 60)
        pause(1.2)
        send("end")
        shot("stream-bulk-landed")
        send("begin", ["name": "burst-follow"])
        send("burst", ["count": 50, "times": 20, "gapMs": 100, "wait": true], timeout: 60)
        pause(1.5)
        send("end")
        shot("burst-landed")
        send("begin", ["name": "after-rest", "still": true])
        pause(2)
        send("end")
        judge(try finish("streaming"), still: ["after-rest"])
    }

    /// A reader in history while Chief streams and bursts: nothing on screen may move while they
    /// hold still, and their flings stay smooth while it all arrives.
    @MainActor
    func testReading() throws {
        defer { app?.terminate() }
        try launch(fresh: true)
        send("open")
        pause(2.5)
        for _ in 0..<3 {
            fling(towardOlder: true)
            pause(0.3)
        }
        pause(2)
        send("begin", ["name": "burst-reading", "trace": true])
        send("burst", ["count": 50, "times": 20, "gapMs": 100, "wait": true], timeout: 60)
        pause(1)
        send("end")
        send("begin", ["name": "stream-reading", "trace": true])
        send("stream", ["runs": 12, "words": 300, "wps": 600, "wait": true], timeout: 60)
        pause(1)
        send("end")
        shot("reading-while-streaming")
        send("begin", ["name": "stream-flinging"])
        send("stream", ["runs": 8, "words": 1500, "wps": 300])
        send("burst", ["count": 20, "times": 20, "gapMs": 200])
        for _ in 0..<5 {
            fling(towardOlder: true)
            pause(0.3)
        }
        for _ in 0..<5 {
            fling(towardOlder: false)
            pause(0.3)
        }
        send("end", timeout: 60)
        judge(try finish("reading"), still: [], reader: ["burst-reading", "stream-reading", "stream-flinging"])
    }

    /// The keyboard: up, the composer growing to four lines, replies streaming above it, down.
    @MainActor
    func testKeyboard() throws {
        defer { app?.terminate() }
        try launch(fresh: true)
        send("open")
        pause(2.5)
        let field = app.textViews["conversation.composer.text"]
        XCTAssertTrue(field.waitForExistence(timeout: 30), "Chief's composer\n\(app.debugDescription)")
        let frame = field.frame
        let point = CGVector(dx: frame.midX, dy: frame.minY + min(14, frame.height / 3))
        // Unmeasured: a fresh simulator covers its first keyboard with a tip, and the first
        // keyboard of a launch loads its process.
        tap(point)
        let tip = app.buttons["Continue"].firstMatch
        if tip.waitForExistence(timeout: 3) { tip.tap() }
        pause(0.8)
        send("endEditing")
        pause(1.5)

        send("begin", ["name": "keyboard-open", "trace": true])
        send("focus")
        pause(1.5)
        send("end")
        send("begin", ["name": "composer-grow", "trace": true])
        send("type", ["text": "Run the link tests again on the mini\nthen merge the base in\nand tell me which one fails\nbefore you push anything", "keyMs": 25], timeout: 30)
        pause(0.8)
        send("end")
        send("begin", ["name": "keyboard-stream", "trace": true])
        send("stream", ["runs": 4, "words": 300, "wps": 300, "wait": true], timeout: 60)
        send("burst", ["count": 5, "times": 10, "gapMs": 120, "wait": true], timeout: 60)
        pause(1.2)
        send("end")
        shot("keyboard-up")
        // Before the phase: emptying the composer moves it (it shrinks to one line), and the
        // phase's response is what answers the one action it begins with, the keyboard's
        // dismissal. Inside the phase, the shrink read as that response's first movement and
        // the turn that dismisses the keyboard as a late frame in something moving.
        send("clear")
        pause(0.4)
        send("begin", ["name": "keyboard-close", "trace": true])
        send("endEditing")
        pause(1.5)
        send("end")
        shot("keyboard-down")
        judge(try finish("keyboard"), still: [])
    }

    /// Every state, light and dark, for the report: empty, short, a long history, a streaming
    /// reply, many at once, and the keyboard up.
    @MainActor
    func testStates() throws {
        defer { app?.terminate() }
        for appearance in ["light", "dark"] {
            for (name, count) in [("empty", 0), ("short", 6)] {
                try launch(fresh: true, history: count, appearance: appearance)
                send("open")
                pause(2.5)
                shot("state-\(name)-\(appearance)")
                app.terminate()
                removeChannel()
            }
            try launch(fresh: true, appearance: appearance)
            send("open")
            pause(2.5)
            shot("state-long-\(appearance)")
            send("stream", ["runs": 1, "words": 260, "wps": 45])
            pause(2.5)
            shot("state-streaming-\(appearance)")
            send("drain", timeout: 60)
            pause(1)
            shot("state-streamed-\(appearance)")
            send("stream", ["runs": 12, "words": 400, "wps": 90])
            pause(2.5)
            shot("state-bulk-\(appearance)")
            send("drain", timeout: 60)
            let field = app.textViews["conversation.composer.text"]
            if field.waitForExistence(timeout: 10) {
                field.tap()
                let tip = app.buttons["Continue"].firstMatch
                if tip.waitForExistence(timeout: 2) { tip.tap() }
                pause(1)
                send("stream", ["runs": 1, "words": 260, "wps": 45])
                pause(2.5)
                shot("state-keyboard-\(appearance)")
                send("drain", timeout: 60)
            }
            for _ in 0..<3 {
                send("endEditing")
                fling(towardOlder: true)
                pause(0.3)
            }
            pause(1.5)
            shot("state-history-\(appearance)")
            app.terminate()
            removeChannel()
        }
    }
}

/// The flow `chief-conversation-window-bounded` (FlowSuite): a short run of the same rig that
/// fails on what no host changes. A reader goes far enough up a long conversation for the newest
/// side to leave memory, holds still while messages arrive and replies stream, comes back down
/// through pages read from the phone's history, and returns to the newest message. The window
/// and the kept-history copies stay within their caps throughout, no row moves under the still
/// reader, and the conversation ends on its newest message.
final class ChiefConversationBoundUITests: ChiefBenchCase {
    @MainActor
    func testAReaderFarUpStaysBoundedAndStill() throws {
        defer { app?.terminate() }
        try launch(fresh: true, history: 6_000)
        send("open")
        pause(2.5)
        send("begin", ["name": "bound-older"])
        send("deep", ["pages": 44], timeout: 120)
        send("end")
        // Off the window's edge, as a reader rests: nothing may move from here.
        send("scroll", ["screens": 3, "times": 1])
        pause(1.5)
        let far = try XCTUnwrap(state(), "the runner's state")
        XCTAssertEqual(far["atNewest"] as? Bool, false, "44 pages up, the newest side left memory (state \(far))")
        send("begin", ["name": "bound-reading", "trace": true])
        send("burst", ["count": 50, "times": 6, "gapMs": 100, "wait": true], timeout: 60)
        send("stream", ["runs": 4, "words": 200, "wps": 400, "wait": true], timeout: 60)
        pause(1)
        send("end")
        shot("bound-reading")
        send("begin", ["name": "bound-newer"])
        send("deep", ["pages": 80, "newer": true], timeout: 120)
        pause(1)
        send("end")
        shot("bound-returned")
        let back = try XCTUnwrap(state(), "the runner's state")
        XCTAssertEqual(back["atNewest"] as? Bool, true, "back down, the window holds the newest message again (state \(back))")
        XCTAssertEqual(back["newest"] as? Int, back["head"] as? Int, "the newest row is the conversation's newest message (state \(back))")
        // A second trip up, then the jump a send or the scroll-to-bottom button makes.
        send("deep", ["pages": 44], timeout: 120)
        send("begin", ["name": "bound-jump"])
        send("bottom")
        pause(2)
        send("end")
        shot("bound-jumped")
        let jumped = try XCTUnwrap(state(), "the runner's state")
        XCTAssertEqual(jumped["atNewest"] as? Bool, true, "the jump shows the newest messages (state \(jumped))")
        XCTAssertEqual(jumped["newest"] as? Int, jumped["head"] as? Int, "the jump ends on the conversation's newest message (state \(jumped))")
        XCTAssertEqual(jumped["pinned"] as? Bool, true, "the jump leaves the reader following the newest message (state \(jumped))")
        // Left for another tab from far up, and back. Chief's conversation is its tab's root, so
        // the tab keeps the screen: the reader comes back to where they were, the window still
        // far up in history, and the jump still ends on the newest message. (A screen built
        // anew over a store that outlived the last one opens on the newest message:
        // `ConversationWindowBoundTests`.)
        send("deep", ["pages": 44], timeout: 120)
        let away = try XCTUnwrap(state(), "the runner's state")
        XCTAssertEqual(away["atNewest"] as? Bool, false, "44 pages up again, the newest side left memory (state \(away))")
        send("close")
        pause(1.2)
        send("open")
        // The runner writes its state when a command ends, and `open` ends before the tab has
        // changed: a wait that ends with the screen up writes the state the checks below read.
        send("wait", ["ms": 2500])
        shot("bound-reopened")
        let reopened = try XCTUnwrap(state(), "the runner's state")
        XCTAssertEqual(reopened["atNewest"] as? Bool, false, "back on the tab, the window is where the reader left it (state \(reopened))")
        send("bottom")
        send("wait", ["ms": 2000])
        let ended = try XCTUnwrap(state(), "the runner's state")
        XCTAssertEqual(ended["atNewest"] as? Bool, true, "from there the jump shows the newest messages (state \(ended))")
        XCTAssertEqual(ended["newest"] as? Int, ended["head"] as? Int, "from there the jump ends on the conversation's newest message (state \(ended))")
        XCTAssertEqual(ended["pinned"] as? Bool, true, "from there the jump leaves the reader following the newest message (state \(ended))")
        judge(try finish("bound"), still: [], reader: ["bound-reading"])
    }
}

/// A long working conversation (`bodies=long`, verify/chief-bench.md): Chief's messages are
/// reports a screen or more tall, and each older page takes 250 ms, as over a link. Aziz,
/// 2026-12-14, on his phone: "In this video I Still experience hitches": while he flung toward
/// older messages the display held for 50 to 67 ms about every 0.3 s. The default history
/// (mostly one-liners, pages at once) never showed it.
final class ChiefBenchLongHistoryUITests: ChiefBenchCase {
    /// Flings toward older messages (long bubbles shown for the first time), then a reader
    /// faster than the pages: up through pages from the server, back down, and after a
    /// relaunch up again through pages from the phone's history.
    @MainActor
    func testReadsUpThroughLongMessages() throws {
        defer { app?.terminate() }
        try launch(fresh: true, history: 6_000, pageDelayMs: 250, bodies: "long")
        send("open")
        pause(2.5)
        shot("long-newest")
        send("begin", ["name": "long-fling-older", "trace": true])
        for _ in 0..<6 {
            fling(towardOlder: true)
            pause(0.25)
        }
        pause(2)
        send("end")
        shot("long-older")
        // Two screens a display frame: the reader reaches the loaded rows' edge and each page
        // lands under a moving transcript, one after the other.
        send("begin", ["name": "long-walk-older", "trace": true])
        send("scroll", ["screens": -2.0, "times": 600, "gapMs": 16], timeout: 90)
        pause(1.5)
        send("end")
        send("begin", ["name": "long-walk-newer", "trace": true])
        send("scroll", ["screens": 2.0, "times": 200, "gapMs": 16], timeout: 90)
        pause(1.5)
        send("end")
        send("begin", ["name": "long-rest", "still": true])
        pause(3)
        send("end")
        let first = try finish("long-history")

        // The app leaves the foreground (the transcript is kept), then a cold launch: the pages
        // read above are in the phone's history.
        XCUIDevice.shared.press(.home)
        _ = app.wait(for: .runningBackground, timeout: 10)
        pause(1.5)
        app.terminate()
        removeChannel()
        try launch(fresh: false, history: 6_000, pageDelayMs: 250, bodies: "long")
        send("open")
        pause(3)
        send("begin", ["name": "long-walk-kept", "trace": true])
        send("scroll", ["screens": -2.0, "times": 600, "gapMs": 16], timeout: 90)
        pause(1.5)
        send("end")
        let kept = try finish("long-history-kept")

        // Once more, and this time the server's copy of every fifth message has a tapback the
        // phone's history lacks (done from another device while the phone was away): each page
        // from the phone's history is followed, a round trip later, by the server's copy, which
        // changes six or seven of its messages in place, at the top of the rows held, while the
        // transcript moves.
        XCUIDevice.shared.press(.home)
        _ = app.wait(for: .runningBackground, timeout: 10)
        pause(1.5)
        app.terminate()
        removeChannel()
        try launch(fresh: false, history: 6_000, pageDelayMs: 250, bodies: "long", away: 5)
        send("open")
        pause(3)
        send("begin", ["name": "long-walk-kept-away", "trace": true])
        send("scroll", ["screens": -2.0, "times": 600, "gapMs": 16], timeout: 90)
        pause(1.5)
        send("end")
        shot("long-kept-away")
        let away = try finish("long-history-kept-away")
        judge(first, still: ["long-rest"])
        judge(kept, still: [])
        judge(away, still: [])
    }
}

/// Pressure (`CMUX_MOBILE_CHIEF_BENCH=...,pressure=3`, verify/chief-bench.md): the bench Chief
/// streams and bursts by itself, as it does for a person trying the conversation by hand on a
/// phone. No stream or burst command is sent here: the conversation grows on its own, a reader
/// resting on the newest message follows it, a reader resting in history is not moved, and the
/// window stays within its cap.
final class ChiefBenchPressureUITests: ChiefBenchCase {
    @MainActor
    func testTheChiefDrivesItselfAndAStillReaderStaysStill() throws {
        defer { app?.terminate() }
        try launch(fresh: true, history: 6_000, pressure: 3)
        send("open")
        send("wait", ["ms": 2500])
        let opened = try XCTUnwrap(state()?["head"] as? Int, "the bench Chief's newest message (state \(state() ?? [:]))")
        send("begin", ["name": "pressure-follow", "trace": true])
        send("wait", ["ms": 12_000], timeout: 40)
        send("end")
        shot("pressure-follow")
        let followed = try XCTUnwrap(state(), "the runner's state")
        let head = try XCTUnwrap(followed["head"] as? Int)
        // 12 s at level 3: two bursts of 40 and a dozen replies.
        XCTAssertGreaterThan(head, opened + 60, "the Chief sent messages by itself (\(opened) → \(head))")
        XCTAssertEqual(followed["pinned"] as? Bool, true, "the reader at the bottom still follows the newest message (state \(followed))")

        for _ in 0..<3 {
            fling(towardOlder: true)
            pause(0.3)
        }
        pause(2)
        send("begin", ["name": "pressure-reading", "trace": true])
        send("wait", ["ms": 12_000], timeout: 40)
        send("end")
        shot("pressure-reading")
        let read = try XCTUnwrap(state()?["head"] as? Int)
        XCTAssertGreaterThan(read, head + 60, "it kept sending while the reader was in history (\(head) → \(read))")
        send("bottom")
        send("wait", ["ms": 2000])
        shot("pressure-returned")
        let back = try XCTUnwrap(state(), "the runner's state")
        XCTAssertEqual(back["pinned"] as? Bool, true, "the jump leaves the reader following the newest message (state \(back))")
        judge(try finish("pressure"), still: [], reader: ["pressure-reading"])
    }
}

/// A tap on the status bar goes to the top of what is loaded, and no further. The page above is
/// asked for once the scroll is there, shows the spinner while it is on its way, and lands with
/// every row on screen where it was. On a phone (2026-12-09) the transcript went on scrolling
/// after the page replaced the spinner: the scroll counted as over a pixel short of the top,
/// frames of UIKit's animation still to come, and those frames ran after the page had landed.
/// Once with pages that land at once (inside that animation's last frames) and once with pages
/// 700 ms away (the spinner waits on screen); each taps twice, from the newest message and from
/// where the first tap's pages left the reader.
final class ChiefBenchTopTapUITests: ChiefBenchCase {
    @MainActor
    func testAStatusBarTapEndsAtTheTopOfWhatIsLoaded() throws {
        try tapTwice(pageDelayMs: 0, phases: ["top-tap", "top-tap-again"])
    }

    @MainActor
    func testAStatusBarTapWaitsForThePageAboveWithoutMoving() throws {
        try tapTwice(pageDelayMs: 700, phases: ["top-tap-waiting", "top-tap-waiting-again"])
    }

    @MainActor
    private func tapTwice(pageDelayMs: Int, phases names: [String]) throws {
        defer { app?.terminate() }
        try launch(fresh: true, history: 6_000, pageDelayMs: pageDelayMs)
        send("open")
        send("wait", ["ms": 2500])
        var oldest: [String: (before: Int, after: Int)] = [:]
        for name in names {
            let before = try XCTUnwrap(state()?["oldest"] as? Int, "the oldest loaded message (state \(state() ?? [:]))")
            send("begin", ["name": name, "trace": true])
            tapStatusBar()
            // The scroll, then the page the top asks for (it lands once the reader is within
            // `ConversationHistoryPrefetch.landWithin` points of the top of what is loaded).
            send("wait", ["ms": 3000 + 5 * pageDelayMs], timeout: 40)
            send("end")
            shot(name)
            let after = try XCTUnwrap(state()?["oldest"] as? Int, "the oldest loaded message (state \(state() ?? [:]))")
            oldest[name] = (before, after)
        }
        let result = try finish(pageDelayMs == 0 ? "top" : "top-waiting")
        let phases = result["phases"] as? [[String: Any]] ?? []
        for name in names {
            let phase = try XCTUnwrap(phases.first { $0["name"] as? String == name }, "the phase \(name)")
            func number(_ key: String) -> Double { (phase[key] as? NSNumber)?.doubleValue ?? 0 }
            XCTAssertGreaterThan(number("topRestFrames"), 0, "\(name): the tap brought the transcript to the top of what was loaded")
            XCTAssertEqual(number("topRestLostFrames"), 0,
                           "\(name): the transcript jumped away from the rows it showed at the top of what was loaded, in \(Int(number("topRestLostFrames"))) frames")
            XCTAssertLessThanOrEqual(number("topRestShiftMax"), shiftBar,
                                     "\(name): a row moved \(number("topRestShiftMax")) pt from its place after the scroll had come to the top")
            if let seen = oldest[name] {
                XCTAssertLessThan(seen.after, seen.before, "\(name): the page above landed once the scroll was at the top (oldest \(seen.before) → \(seen.after))")
            }
        }
        XCTAssertEqual(state()?["pinned"] as? Bool, false, "the reader stays in history after the taps (state \(state() ?? [:]))")
        judge(result, still: [])
    }

    /// A real tap on the status bar (the system's, as a finger's).
    @MainActor
    private func tapStatusBar() {
        let bar = XCUIApplication(bundleIdentifier: "com.apple.springboard").statusBars.firstMatch
        if bar.waitForExistence(timeout: 2) { bar.tap() } else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.14, dy: 0.02)).tap() }
    }
}

/// Aziz, 2026-12-16: "i still experience the crash when double jumping to top in super successive fashion". Taps
/// on the status bar over Chief's conversation as fast as a thumb makes them, through UIKit's own handler
/// (`benchStatusBarTap`): XCUITest waits for the app to go idle before each of its taps (about 0.4 s apart), too
/// slow for this. Twenty taps a round, four rounds; after each the app must answer the next command at once, the
/// window must stay within its cap and the app's memory bounded. A phone that crashed (2026-12-16) had read 24 of
/// its history's pages in 0.6 s right before it went.
final class ChiefTopTapStormUITests: ChiefBenchCase {
    @MainActor
    func testTapsThirtyMillisecondsApartInALongWorkingChat() throws {
        try storm(gapMs: 30, bodies: "long", pageDelayMs: 0)
    }

    @MainActor
    func testTapsInOneTurnOfTheMainQueue() throws {
        try storm(gapMs: 0, bodies: "long", pageDelayMs: 0)
    }

    @MainActor
    func testTapsSixtyMillisecondsApartWithShortMessages() throws {
        try storm(gapMs: 60, bodies: "", pageDelayMs: 0)
    }

    @MainActor
    func testTapsWhilePagesComeFromTheMac() throws {
        try storm(gapMs: 40, bodies: "long", pageDelayMs: 120)
    }

    @MainActor
    private func storm(gapMs: Int, bodies: String, pageDelayMs: Int) throws {
        defer { app?.terminate() }
        try launch(fresh: true, history: 20_000, pageDelayMs: pageDelayMs, bodies: bodies)
        send("open")
        send("wait", ["ms": 2500])
        let startMB = (state()?["footprintMB"] as? NSNumber)?.doubleValue ?? 0
        var notes: [String] = []
        var peakMB = startMB
        var peakMessages = 0
        for round in 1...4 {
            let began = Date()
            send("begin", ["name": "storm-\(round)", "trace": false])
            // A hang shows here: the runner does not finish the taps, or the next command, in time.
            send("toptaps", ["count": 20, "gapMs": gapMs], timeout: 20)
            send("wait", ["ms": 1500], timeout: 20)
            send("end", timeout: 20)
            let seconds = Date().timeIntervalSince(began)
            let now = state() ?? [:]
            let mb = (now["footprintMB"] as? NSNumber)?.doubleValue ?? 0
            let messages = now["messages"] as? Int ?? 0
            peakMB = max(peakMB, mb)
            peakMessages = max(peakMessages, messages)
            let note = String(format: "round %d: 20 taps %d ms apart (bodies %@, pages %d ms): %.2f s; %d messages, oldest %@, %.0f MB",
                              round, gapMs, bodies.isEmpty ? "short" : bodies, pageDelayMs, seconds, messages,
                              "\(now["oldest"] ?? "-")", mb)
            notes.append(note)
            print("CHIEF-TOPTAP-STORM \(note)")
            XCTContext.runActivity(named: note) { _ in }
            shot("storm-\(round)")
            XCTAssertEqual(app.state, .runningForeground, "the app stopped during the taps (\(note))")
            XCTAssertLessThan(seconds, 2.6 + Double(20 * gapMs) / 1000 + 3, "the app was slow to answer after the taps (\(note))")
        }
        let summary = XCTAttachment(string: notes.joined(separator: "\n"))
        summary.name = "chief-toptap-storm"
        summary.lifetime = .keepAlways
        add(summary)
        let result = try finish("toptap-storm")
        // The window stays within its cap, and memory does not run away (a jetsam kill looks like a crash).
        judge(result, still: [])
        XCTAssertLessThan(peakMB - startMB, 600, "memory grew \(Int(peakMB - startMB)) MB over the taps (\(notes.joined(separator: "; ")))")
    }
}

/// The page above lands near the top of what is loaded, not screens before it. A reader going up
/// saw the scroll indicator jump down while still three quarters of the way up (Aziz, on his
/// phone, 2026-12-12: "the scroll indicator position changes early before I reach the top"): the
/// page was asked for four screens ahead and landed there, and the content grew under the
/// indicator. Now it is read four screens ahead and held, and lands within 800 pt of the top.
final class ChiefOlderPageLandsNearTheTopUITests: ChiefBenchCase {
    /// `ConversationHistoryPrefetch.landWithin`.
    static let landWithin = 800.0

    @MainActor
    func testAPageLandsOnlyNearTheTopOfWhatIsLoaded() throws {
        try walkUp(pageDelayMs: 0, name: "older-lands-near-top")
    }

    /// With the server 700 ms away the page is read while the reader is still screens from the
    /// top, so it is there when they come near it.
    @MainActor
    func testASlowPageIsReadAheadAndLandsNearTheTop() throws {
        try walkUp(pageDelayMs: 700, name: "older-read-ahead")
    }

    @MainActor
    private func walkUp(pageDelayMs: Int, name: String) throws {
        defer { app?.terminate() }
        try launch(fresh: true, history: 6_000, pageDelayMs: pageDelayMs)
        send("open")
        send("wait", ["ms": 2500])
        func number(_ key: String) throws -> Double {
            try XCTUnwrap((state()?[key] as? NSNumber)?.doubleValue, "\(key) (state \(state() ?? [:]))")
        }
        let viewport = try number("viewport")
        XCTAssertGreaterThan(viewport, 300, "the transcript is on screen")
        // Half a screen at a time, as a reader dragging up: each step's place and what the
        // rows showed before it and after it settled. A page of the bench's messages is about
        // ten screens tall, so three pages are some sixty steps.
        let step = 0.5
        var landings: [(gapBefore: Double, oldest: Int)] = []
        var farSteps = 0
        send("begin", ["name": name, "trace": true])
        for _ in 0..<120 where landings.count < 3 {
            let gapBefore = try number("topGap"), oldestBefore = Int(try number("rowsOldest"))
            send("scroll", ["screens": -step, "times": 1, "gapMs": 60])
            // The page's rows are measured before they show, and a slow page was read ahead.
            send("wait", ["ms": 250])
            // Where the step ended, before any page moved the top.
            let reached = max(0, gapBefore - step * viewport)
            var oldestAfter = Int(try number("rowsOldest"))
            // Near the top the page is due: its rows are measured off the main thread first,
            // which a busy host stretches.
            let due = Date().addingTimeInterval(2)
            while reached < Self.landWithin, oldestAfter == oldestBefore, Date() < due {
                send("wait", ["ms": 100])
                oldestAfter = Int(try number("rowsOldest"))
            }
            if oldestAfter < oldestBefore {
                landings.append((gapBefore, oldestAfter))
                XCTAssertLessThan(reached, Self.landWithin + 1,
                                  "a page landed with the reader \(Int(reached)) pt from the top of what was loaded (\(oldestBefore) → \(oldestAfter)); it lands within \(Int(Self.landWithin)) pt")
            } else if reached >= Self.landWithin {
                farSteps += 1
            } else {
                XCTFail("the reader came within \(Int(reached)) pt of the top of what was loaded and no page landed (oldest \(oldestBefore), state \(state() ?? [:]))")
            }
        }
        send("end")
        shot(name)
        XCTAssertEqual(landings.count, 3, "three pages landed on the way up (state \(state() ?? [:]))")
        XCTAssertGreaterThan(farSteps, 4, "the reader crossed screens of loaded history with no page landing")
        judge(try finish(name), still: [])
    }
}

/// The composer's field is glass, as Messages' is: a message behind it shows through. On iOS 26
/// over a dark background the field drew its surface itself at all times, and a reader up in
/// history saw an opaque box over the messages under it (a phone on iOS 26, 2026-12-09). Read
/// from the screen's pixels: along the field's inner top and bottom edges, clear of its text,
/// the plain background gives one level, and a bubble that ends behind the field gives two.
final class ChiefComposerGlassUITests: ChiefBenchCase {
    /// How far the levels along the field may differ over the plain background (0-255).
    static let quiet = 3.0
    /// And the least a bubble behind the field moves them. Over black the glass's fill reads 19,
    /// over a dark bubble's gray about 30.
    static let shows = 5.0

    @MainActor func testAMessageBehindTheFieldShowsThroughItDark() throws { try showsThrough(appearance: "dark") }
    @MainActor func testAMessageBehindTheFieldShowsThroughItLight() throws { try showsThrough(appearance: "light") }

    @MainActor
    private func showsThrough(appearance: String) throws {
        defer { app?.terminate() }
        try launch(fresh: true, history: 400, appearance: appearance)
        send("open")
        pause(2.5)
        let field = app.textViews["conversation.composer.text"]
        XCTAssertTrue(field.waitForExistence(timeout: 10), "the composer's field")
        let frame = field.frame
        let atRest = spread(frame, name: "glass-rest-\(appearance)")
        XCTAssertLessThanOrEqual(atRest, Self.quiet, "on the newest message the plain background is behind the field: one level along it")
        // The reader goes up a little at a time; at one of these places a bubble ends behind the field.
        var most = 0.0
        for step in 1...5 {
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.36))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.36 + (step == 1 ? 0.16 : 0.035)))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.4)
            pause(0.8)
            most = max(most, spread(frame, name: "glass-behind-\(appearance)-\(step)"))
        }
        XCTAssertGreaterThanOrEqual(most, Self.shows, "a message behind the field shows through it (levels along the field differ by \(most))")
    }

    /// The largest difference between levels along the field's inner top and bottom edges, where no
    /// text is drawn, from a screenshot attached as `name`.
    @MainActor
    private func spread(_ field: CGRect, name: String) -> Double {
        let screen = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screen)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        let window = app.windows.firstMatch.frame
        guard let image = screen.image.cgImage, window.width > 0 else {
            XCTFail("\(name): no pixels")
            return 0
        }
        let width = image.width, height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else {
            XCTFail("\(name): no pixels")
            return 0
        }
        let scale = Double(width) / Double(window.width)
        func luma(_ x: Double, _ y: Double) -> Double {
            let column = min(max(Int(x * scale), 0), width - 1), row = min(max(Int(y * scale), 0), height - 1)
            let i = (row * width + column) * 4
            return 0.2126 * Double(bytes[i]) + 0.7152 * Double(bytes[i + 1]) + 0.0722 * Double(bytes[i + 2])
        }
        var most = 0.0
        var readings: [String] = []
        for y in [Double(field.minY) + 3, Double(field.minY) + 5, Double(field.maxY) - 5, Double(field.maxY) - 3] {
            var low = 255.0, high = 0.0
            // Clear of the field's round corners (the text view sits inside them already).
            var x = Double(field.minX) + 16
            while x <= Double(field.maxX) - 16 {
                let level = luma(x, y)
                low = min(low, level)
                high = max(high, level)
                x += 2
            }
            most = max(most, high - low)
            readings.append(String(format: "y %.0f: %.0f-%.0f", y, low, high))
        }
        print("CMUX_COMPOSER_GLASS \(name) spread \(String(format: "%.1f", most)) (\(readings.joined(separator: ", ")))")
        return most
    }
}

/// What the bench's test classes share: the channel to the app's runner, touches, captures and
/// the judging of a result.
class ChiefBenchCase: XCTestCase {
    /// The history every scenario opens on (`TEST_RUNNER_CMUX_CHIEF_BENCH_HISTORY` overrides).
    var history: Int { Int(ProcessInfo.processInfo.environment["CMUX_CHIEF_BENCH_HISTORY"] ?? "") ?? 20_000 }
    /// The largest distance a row may move under a reader who is not scrolling (pt).
    let shiftBar = 0.5

    /// The app under test; `launch` makes it (an `XCUIApplication` is the main actor's).
    var app: XCUIApplication!
    var channel = ""
    var nextID = 0

    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    override func tearDown() {
        removeChannel()
    }

    // MARK: Judging

    /// Holds a scenario to what no host changes: `still` phases may not move a row at all,
    /// `reader` phases may not move one under a reader who is not scrolling, and the window and
    /// the kept-history copies stay within their caps in every phase.
    func judge(_ result: [String: Any], still: [String], reader: [String] = []) {
        let limits = result["limits"] as? [String: Int] ?? [:]
        let cap = limits["windowCap"] ?? limits["windowTrimThreshold"] ?? 1500
        // A page may land before the trim that follows it.
        let slack = limits["windowSlack"] ?? 200
        for phase in result["phases"] as? [[String: Any]] ?? [] {
            let name = phase["name"] as? String ?? ""
            func number(_ key: String) -> Double { (phase[key] as? NSNumber)?.doubleValue ?? 0 }
            if still.contains(name) || reader.contains(name) {
                XCTAssertLessThanOrEqual(number("stillShiftMax"), shiftBar, "\(name): a row moved \(number("stillShiftMax")) pt in one frame under a still reader")
                XCTAssertLessThanOrEqual(number("readerShiftMax"), shiftBar, "\(name): an update moved a row \(number("readerShiftMax")) pt for a reader not at the bottom")
                XCTAssertLessThanOrEqual(number("rigidShiftMax"), shiftBar, "\(name): rows moved \(number("rigidShiftMax")) pt against each other")
            }
            if still.contains(name) {
                XCTAssertEqual(number("behindAtEnd"), 0, "\(name): at rest the transcript was \(Int(number("behindAtEnd"))) messages behind what Chief had sent")
            }
            XCTAssertLessThanOrEqual(number("messagesMax"), Double(cap + slack), "\(name): the window held \(Int(number("messagesMax"))) messages (cap \(cap))")
            let keptCap = limits["keptCap"] ?? cap + slack
            XCTAssertLessThanOrEqual(number("keptMax"), Double(keptCap), "\(name): the kept-history cache held \(Int(number("keptMax"))) messages in memory (cap \(keptCap))")
        }
    }

    // MARK: The channel to the app's runner

    @MainActor
    func launch(fresh: Bool, history count: Int? = nil, pageDelayMs: Int = 0, appearance: String = "light", pressure: Int = 0,
                bodies: String = "", away: Int = 0, environment: [String: String] = [:], arguments: [String] = []) throws {
        channel = "/tmp/cmux-chief-bench-\(UUID().uuidString)"
        nextID = 0
        FileManager.default.createFile(atPath: channel + ".cmd", contents: Data())
        app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_CHIEF_BENCH"] = "history=\(count ?? history),seed=7,pageDelayMs=\(pageDelayMs),fresh=\(fresh ? 1 : 0)"
            + (pressure > 0 ? ",pressure=\(pressure)" : "") + (bodies.isEmpty ? "" : ",bodies=\(bodies)") + (away > 0 ? ",away=\(away)" : "")
        app.launchEnvironment["CMUX_MOBILE_CHIEF_BENCH_CHANNEL"] = channel
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmuxMobile.setupComplete", "YES",
                                "-cmux-mobile-no-restore", "-cmuxMobile.settings.appearance", appearance,
                                // Chief's conversation is the Chief tab's root: the app starts on
                                // Workspaces, so the screen is first built when the runner opens it.
                                "-cmux-mobile-tab", "workspaces",
                                "-cmux-mobile-demo", "chief-bench"] + arguments
        // The app keeps a developer switch a launch named (`DevSwitches.prepareAtLaunch`), so a
        // launch that names none runs with whatever an earlier test left: the bench names the
        // conversation's scroll indicator every time, the shipped one unless a test asks.
        if !arguments.contains("-devswitch.conversation.knob") { app.launchArguments += ["-devswitch.conversation.knob", "app"] }
        for (key, value) in environment { app.launchEnvironment[key] = value }
        app.launch()
        app.passFirstRunSetup(appearTimeout: 6)
        let deadline = Date().addingTimeInterval(120)
        while state() == nil, Date() < deadline { pause(0.1) }
        XCTAssertNotNil(state(), "the bench runner started (DEBUG build, -cmux-mobile-demo chief-bench)\n\(app.debugDescription)")
    }

    /// Sends one command and waits until the runner has done it.
    @MainActor
    func send(_ op: String, _ fields: [String: Any] = [:], timeout: TimeInterval = 30) {
        nextID += 1
        var command = fields
        command["op"] = op
        command["id"] = nextID
        guard let data = try? JSONSerialization.data(withJSONObject: command, options: [.sortedKeys]),
              let handle = FileHandle(forWritingAtPath: channel + ".cmd") else {
            return XCTFail("the bench command file \(channel).cmd")
        }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data + Data([0x0A]))
        try? handle.close()
        post()
        let deadline = Date().addingTimeInterval(timeout)
        var posted = Date()
        while Date() < deadline {
            if let ack = state()?["ack"] as? Int, ack >= nextID { return }
            pause(0.03)
            // A notification lost while the app was busy: ask again.
            if Date().timeIntervalSince(posted) > 0.5 {
                post()
                posted = Date()
            }
        }
        XCTFail("the runner did not finish `\(op)` in \(Int(timeout)) s (state \(state() ?? [:]))")
    }

    func post() {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFNotificationName("dev.cmux.mobile.chief-bench.command" as CFString), nil, nil, true)
    }

    func state() -> [String: Any]? {
        guard let data = FileManager.default.contents(atPath: channel + ".state") else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Ends the scenario: the runner writes its phases, which are printed and attached.
    @MainActor
    func finish(_ scenario: String) throws -> [String: Any] {
        send("finish", timeout: 60)
        let data = try XCTUnwrap(FileManager.default.contents(atPath: channel + ".json"), "the bench result \(channel).json")
        var result = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        result["scenario"] = scenario
        let line = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
        print("CMUX_CHIEF_BENCH_JSON \(String(decoding: line, as: UTF8.self))")
        let attachment = XCTAttachment(data: line, uniformTypeIdentifier: "public.json")
        attachment.name = "chief-bench-\(scenario)"
        attachment.lifetime = .keepAlways
        add(attachment)
        // Each traced phase's frames (one JSON line a frame), for a closer look at a number.
        let folder = (channel as NSString).deletingLastPathComponent
        let prefix = (channel as NSString).lastPathComponent + "."
        for file in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] where file.hasPrefix(prefix) && file.hasSuffix(".trace.jsonl") {
            guard let trace = FileManager.default.contents(atPath: folder + "/" + file) else { continue }
            let attachment = XCTAttachment(data: trace, uniformTypeIdentifier: "public.plain-text")
            attachment.name = "chief-bench-trace-\(scenario)-\(file.dropFirst(prefix.count).dropLast(".trace.jsonl".count))"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        // Where the main thread was in each phase: folded call stacks (`chief-bench.py --stacks`).
        for file in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] where file.hasPrefix(prefix) && file.hasSuffix(".stacks.txt") {
            guard let stacks = FileManager.default.contents(atPath: folder + "/" + file) else { continue }
            let attachment = XCTAttachment(data: stacks, uniformTypeIdentifier: "public.plain-text")
            attachment.name = "chief-bench-stacks-\(scenario)-\(file.dropFirst(prefix.count).dropLast(".stacks.txt".count))"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        return result
    }

    func removeChannel() {
        guard !channel.isEmpty else { return }
        let folder = (channel as NSString).deletingLastPathComponent
        let prefix = (channel as NSString).lastPathComponent + "."
        for file in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] where file.hasPrefix(prefix) {
            try? FileManager.default.removeItem(atPath: folder + "/" + file)
        }
        channel = ""
    }

    // MARK: Touches and captures

    func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter().wait(for: [XCTestExpectation(description: "bench pause")], timeout: seconds)
    }

    /// A fast fling in the transcript: toward older messages the finger moves down.
    @MainActor
    func fling(towardOlder: Bool) {
        let (from, to): (CGFloat, CGFloat) = towardOlder ? (0.3, 0.72) : (0.72, 0.3)
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: from))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: to))
        // A hard flick (points a second): the coast covers screens, as a thumb's does.
        start.press(forDuration: 0.01, thenDragTo: end, withVelocity: XCUIGestureVelocity(rawValue: 4500), thenHoldForDuration: 0)
    }

    @MainActor
    func tap(_ point: CGVector) {
        app.coordinate(withNormalizedOffset: .zero).withOffset(point).tap()
    }

    @MainActor
    func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
