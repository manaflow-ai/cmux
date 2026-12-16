import XCTest

/// Aziz, 2026-12-15: "hitting jump to top in consecutive fashion in chief makes the app hang and crash".
/// Jump to top is a tap on the status bar over a chat. Tapped again and again, each tap must take over from the
/// one before it, never pile work on it: the app stays responsive and the reader ends on the oldest turn this
/// phone holds.
///
/// `testBurstsOfTapsLandAndStayResponsive`: the chat's own bench (`ChatScrollBench`, the `jumprapid` pass) taps
/// the status bar ten times 0.15 s (and 0.1 s) apart through UIKit's own handler, from the newest row, at the
/// top, after older pages went to this phone's disk, from the middle and while a turn streams, and reports each
/// burst's landing and its worst frame. `testTapsOnTheStatusBarKeepTheAppAnswering`: the same through real
/// taps on the status bar, as fast as XCUITest makes them.
final class ChatJumpTopRapidUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    /// The longest a frame may take during a burst (a hang is a main thread held for 250 ms or more).
    private static let worstFrameLimitMs = 250

    @MainActor
    private func launch(passes: String, edgeSeconds: Int = 5) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_STRESS_MOCK"] = "3"
        app.launchEnvironment["CMUX_MOBILE_STRESS_MOCK_RATE"] = "0"
        app.launchEnvironment["CMUX_MOBILE_STRESS_HISTORY"] = "400"
        app.launchEnvironment["CMUX_MOBILE_STRESS_STREAM"] = "0"
        app.launchEnvironment["CMUX_MOBILE_STRESS_RICH"] = "hosted"
        app.launchEnvironment["CMUX_MOBILE_CHAT_BENCH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_CHAT_BENCH_PASSES"] = passes
        app.launchEnvironment["CMUX_MOBILE_CHAT_BENCH_EDGE_S"] = "\(edgeSeconds)"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES"]
        app.launch()
        return app
    }

    private func shot(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor
    func testBurstsOfTapsLandAndStayResponsive() {
        let app = launch(passes: "jumprapid", edgeSeconds: 45)
        defer { app.terminate() }
        let mark = app.staticTexts["chat-bench-rapid"]
        let ended = mark.waitForExistence(timeout: 300)
        shot(app, "jump-top-rapid-end")
        XCTAssertEqual(app.state, .runningForeground, "the app stopped during the taps")
        XCTAssertTrue(ended, "the bench never ended: the app hung or the transcript went away\n\(app.debugDescription)")
        let summary = app.staticTexts["chat-bench-top"].label
        XCTAssertTrue(summary.hasSuffix("ok 1"), summary)
        let bursts = mark.label.split(separator: ";").map { $0.split(separator: " ").map(String.init) }
        XCTAssertEqual(bursts.count, 5, mark.label)
        for burst in bursts {
            guard burst.count == 4, let worst = Int(burst[3]) else { return XCTFail("unreadable: \(mark.label)") }
            XCTAssertEqual(burst[1], "1", "\(burst[0]): the taps never came to rest on the chat's top (\(mark.label))")
            XCTAssertEqual(burst[2], "1", "\(burst[0]): rested short of the oldest turn held (\(mark.label))")
            XCTAssertLessThan(worst, Self.worstFrameLimitMs, "\(burst[0]): the main thread stood still \(worst) ms (\(mark.label))")
        }
    }

    @MainActor
    func testTapsOnTheStatusBarKeepTheAppAnswering() {
        // The bench only opens the chat here and rests (`openstill`) while the test taps.
        let app = launch(passes: "openstill", edgeSeconds: 600)
        defer { app.terminate() }
        let field = app.textViews["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 90), "the chat never opened\n\(app.debugDescription)")
        Thread.sleep(forTimeInterval: 2)
        // Up through a few older pages, then back to the newest row: pages go to this phone's disk.
        for _ in 0..<12 {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
                .press(forDuration: 0.01, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)),
                       withVelocity: .fast, thenHoldForDuration: 0)
        }
        Thread.sleep(forTimeInterval: 1)
        let toBottom = app.buttons["Jump to bottom"].firstMatch
        if toBottom.waitForExistence(timeout: 3) { toBottom.tap() }
        Thread.sleep(forTimeInterval: 1.5)
        shot(app, "jump-top-taps-before")
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let bar = springboard.statusBars.firstMatch
        let viaBar = bar.waitForExistence(timeout: 2)
        let began = Date()
        for _ in 0..<12 {
            if viaBar { bar.tap() } else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.14, dy: 0.02)).tap() }
        }
        let tapsSeconds = Date().timeIntervalSince(began)
        // The app answers: a query of its tree within a few seconds, and the composer still there.
        let asked = Date()
        let answers = field.waitForExistence(timeout: 10)
        let answerSeconds = Date().timeIntervalSince(asked)
        Thread.sleep(forTimeInterval: 2)
        shot(app, "jump-top-taps-after")
        let note = String(format: "12 taps in %.2f s; the app answered in %.2f s", tapsSeconds, answerSeconds)
        XCTContext.runActivity(named: note) { _ in }
        print("JUMPTOP-RAPID \(note)")
        XCTAssertEqual(app.state, .runningForeground, "the app stopped during the taps (\(note))")
        XCTAssertTrue(answers, "the app stopped answering after the taps (\(note))")
        XCTAssertLessThan(answerSeconds, 3, note)
        XCTAssertLessThan(tapsSeconds, 30, "each tap waited on a busy app (\(note))")
        // Still in the chat, and it still scrolls: Jump to bottom is offered from the top and goes.
        XCTAssertTrue(toBottom.waitForExistence(timeout: 5), "no Jump to bottom after the taps: not at the top (\(note))")
    }
}
