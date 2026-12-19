import XCTest

/// Aziz, 2026-12-18, a Codex chat whose first turn was 107,000 records: the first older page above
/// a turn longer than one page read back through the whole turn (353 reads, 83 MB) before it
/// showed anything, so the chat sat on its "loading earlier" spinner for minutes. The page now
/// shows after one read and the turn's prompt alone (`AcpmuxSessionSource+TurnStart.swift`).
///
/// The stress Mac's chat opens on its newest turn under a long one (`CMUX_MOBILE_STRESS_LONG_TURN`:
/// its recorded records 1,500 times, about 45,000 records: over 100 older pages of 400), each older read 300 ms late as over the
/// relay (`CMUX_MOBILE_STRESS_PAGE_MS`). The chat bench's `topwait` pass is the reader: in the app, on
/// the display link, a finger takes the chat up to the top of what the open loaded and rests there
/// for the page above. XCUITest's own drags wait for the app to go idle, which it does not while a
/// page is read (a drag a minute on the fleet, 2026-12-19), so the test only looks. It times from the
/// chat's rows showing until the long turn's end ("End of the long turn.") is in the transcript, and
/// notes when its prompt ("Long turn: ...") shows. One `LONGTURN_TIMING` line per variant goes to the
/// test log, an attachment of that name, and (when it never landed) the failure.
///
/// Run: `cmux-next-ios-sim.sh test ui=ChatLongTurnOlderPageUITests video`.
final class ChatLongTurnOlderPageUITests: XCTestCase {
    /// The most seconds from the ask until the older page is in.
    private static let budget: TimeInterval = 10
    /// How long the test waits for a page that does not come.
    private static let window: TimeInterval = 90

    override func setUp() {
        // On: a page that never lands still leaves its timing line and screenshots.
        continueAfterFailure = true
    }

    @MainActor
    func testOlderPageAboveALongTurnLandsLight() { run("light", look: "light") }

    @MainActor
    func testOlderPageAboveALongTurnLandsDark() { run("dark", look: "dark") }

    /// The link drops as the older page is asked for (the stress Mac leaves that read unanswered) and
    /// comes back 5 s later: the page still lands once it is back, within the budget after it.
    @MainActor
    func testOlderPageAboveALongTurnLandsAfterTheLinkReturns() { run("reconnect", look: "light", downFor: 5) }

    /// With the chat's older pages read ahead to disk as well (the switch's default): recorded, as
    /// the read-ahead's page reads go on beside the reader's.
    @MainActor
    func testOlderPageAboveALongTurnLandsWithReadAhead() { run("readahead", look: "light", readAhead: true) }

    @MainActor
    private func run(_ name: String, look: String, downFor: TimeInterval? = nil, readAhead: Bool = false) {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        // One chat: the stress Mac writes every chat's history at the seed, 45,000 records each.
        app.launchEnvironment["CMUX_MOBILE_STRESS_MOCK"] = "1"
        app.launchEnvironment["CMUX_MOBILE_STRESS_MOCK_RATE"] = "0"
        app.launchEnvironment["CMUX_MOBILE_STRESS_HISTORY"] = "3"
        app.launchEnvironment["CMUX_MOBILE_STRESS_LONG_TURN"] = "1500"
        app.launchEnvironment["CMUX_MOBILE_STRESS_PAGE_MS"] = "300"
        app.launchEnvironment["CMUX_MOBILE_STRESS_STREAM"] = "0"
        app.launchEnvironment["CMUX_MOBILE_STRESS_RICH"] = "hosted"
        // Opens the first stress chat at launch (`ChatBenchLaunch`), and its bench waits at the top.
        app.launchEnvironment["CMUX_MOBILE_CHAT_BENCH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_CHAT_BENCH_PASSES"] = "topwait"
        app.launchEnvironment["CMUX_MOBILE_CHAT_BENCH_EDGE_S"] = "\(Int(Self.window))"
        if let downFor {
            app.launchEnvironment["CMUX_MOBILE_STRESS_DROP_AT_OLDER"] = "1"
            app.launchEnvironment["CMUX_MOBILE_STRESS_DROP_FOR_S"] = "\(Int(downFor))"
        }
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmuxMobile.setupComplete", "YES",
                                "-cmuxMobile.settings.appearance", look]
        // The reader's own read (`loadEarlierHistory`): with pages read ahead, their reads kept the app
        // busy past XCUITest's idle waits (a drag a minute on the fleet, 2026-12-19).
        if !readAhead { app.launchArguments += ["-devswitch.chat.pagesAhead", "off"] }
        // The hub's stall watch writes each probe and rebind here (`AcpmuxHub.traceStall`).
        let stallTrace = (NSTemporaryDirectory() as NSString).appendingPathComponent("stall-\(name)-\(UUID().uuidString).txt")
        app.launchEnvironment["CMUX_MOBILE_STALL_TRACE"] = stallTrace
        defer { try? FileManager.default.removeItem(atPath: stallTrace) }
        app.launch()
        defer { app.terminate() }

        // The chat open on its newest turn, its rows drawn: a text of the transcript's under the header
        // (the newest answer's end is on screen; its "Worked for" line is a screen up).
        let rows = app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'rows' OR label CONTAINS 'Part ' OR label CONTAINS 'Worked for'")).firstMatch
        // (The composer at rest is its collapsed button, `agentChat.composer.collapsed`, not the field.)
        guard rows.waitForExistence(timeout: 240) else {
            attach(app, "\(name)-never-opened")
            return timing(name, "seconds=-1 landed=0 reason=chat-never-opened")
        }
        let tail = text(app, "End of the long turn")
        let prompt = text(app, "Long turn:")
        XCTAssertFalse(tail.exists, "the long turn is not in before the ask")
        attach(app, "\(name)-1-chat-opened")

        // The ask: the bench's finger, from the open. The test looks, a few times a second, and touches nothing.
        let asked = Date()
        var loadingShot = false
        var offlineShot = false
        var landed: TimeInterval?
        var reachedPrompt: TimeInterval?
        // The link's own line on screen, first and last seen: `back_seconds` is the page's time after it went.
        var downSeen: TimeInterval?
        var downLast: TimeInterval?
        let deadline = asked.addingTimeInterval(Self.window + (downFor ?? 0))
        while Date() < deadline {
            let now = Date().timeIntervalSince(asked)
            // One look per pass: asked twice, a prompt that showed between the two asks was timed a
            // pass (about 0.6 s) later as the page than as the prompt (seconds=3.98 prompt_seconds=3.22).
            let hasPrompt = prompt.exists
            let hasTail = hasPrompt || tail.exists
            // In: the long turn's end, or its prompt (the page is the two of them with the newest records).
            if landed == nil, hasTail {
                landed = now
                attach(app, "\(name)-3-older-page-landed")
            }
            if reachedPrompt == nil, hasPrompt {
                reachedPrompt = now
                attach(app, "\(name)-4-long-turn-prompt")
            }
            if landed != nil, reachedPrompt != nil || now - landed! > 5 { break }
            if !loadingShot, now >= 3, landed == nil {
                loadingShot = true
                attach(app, "\(name)-2-loading")
            }
            if downFor != nil, landed == nil,
               app.descendants(matching: .any)["agentChat.olderNeedsMac"].exists
               || app.descendants(matching: .any)["agentChat.connectionLine"].exists {
                if downSeen == nil { downSeen = now }
                downLast = now
                if !offlineShot {
                    offlineShot = true
                    attach(app, "\(name)-2b-link-down")
                }
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        if landed == nil { attach(app, "\(name)-3-never-landed") }
        let seconds = landed.map { String(format: "%.2f", $0) } ?? "-1"
        let promptSeconds = reachedPrompt.map { String(format: "%.2f", $0) } ?? "-1"
        let down = downSeen.map { String(format: " down_seen=%.2f down_last=%.2f", $0, downLast ?? $0) } ?? ""
        let back = landed.flatMap { at in downLast.map { String(format: " back_seconds=%.2f", at - $0) } } ?? ""
        let stall = (try? String(contentsOfFile: stallTrace, encoding: .utf8)) ?? ""
        func count(_ word: String) -> Int { stall.split(separator: "\n").filter { $0.contains(word) }.count }
        // `watched`: reads the stall watch ran on (the trace file is written at all).
        let watch = " watched=\(count(" watch ")) probes=\(count(" probe window")) alive=\(count(" probe alive")) rebinds=\(count(" rebind "))"
        timing(name, "seconds=\(seconds) prompt_seconds=\(promptSeconds) landed=\(landed == nil ? 0 : 1)\(down)\(back)\(watch)")
        if !stall.isEmpty {
            let trace = XCTAttachment(string: stall)
            trace.name = "STALL_TRACE \(name)"
            trace.lifetime = .keepAlways
            add(trace)
        }
        let allowed = Self.budget + (downFor ?? 0)
        XCTAssertNotNil(landed, "the older page above the long turn never landed in \(Int(Self.window)) s\n\(app.debugDescription)")
        if let landed {
            XCTAssertLessThanOrEqual(landed, allowed, "the older page above the long turn took \(seconds) s (budget \(Int(allowed)) s)")
        }
    }

    /// One `LONGTURN_TIMING` line: the test's log, an attachment of its own (in the evidence's
    /// ui-attachments), and an issue's message (ui-tests-failures.txt), so it greps from each.
    @MainActor
    private func timing(_ name: String, _ fields: String) {
        let line = "LONGTURN_TIMING name=\(name) \(fields)"
        print(line)
        NSLog("%@", line)
        let note = XCTAttachment(string: line)
        note.name = line
        note.lifetime = .keepAlways
        add(note)
        if fields.contains("landed=0") { XCTFail(line) }
    }

    /// The transcript's row whose text holds `fragment` (an answer or a prompt).
    @MainActor
    private func text(_ app: XCUIApplication, _ fragment: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", fragment)).firstMatch
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
