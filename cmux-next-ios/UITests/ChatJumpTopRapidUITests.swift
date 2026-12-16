import XCTest

/// Aziz, 2026-12-15: "hitting jump to top in consecutive fashion in chief makes the app hang and crash".
/// Jump to top is a tap on the status bar over a chat. Tapped again and again, a tap while a jump lands joins it and
/// piles no work on it: the app stays responsive and the reader ends on the oldest turn this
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

    /// The app's own record of main-thread stalls (`ChatFrameSampler.stallDump`): what it ran while it did
    /// not answer, added up from a millisecond sampler. The app writes it into this runner's temporary
    /// directory, which a simulator app can reach; on a device the file stays empty.
    private var stallPath = ""

    override func tearDown() {
        let text = (try? String(contentsOfFile: stallPath, encoding: .utf8)) ?? "no stall over 1 s"
        let stalls = XCTAttachment(string: text)
        stalls.name = "main-thread-stalls"
        stalls.lifetime = .keepAlways
        add(stalls)
        print("JUMPTOP-RAPID stalls:\n\(text)")
    }

    @MainActor
    private func launch(passes: String, edgeSeconds: Int = 5) -> XCUIApplication {
        stallPath = NSTemporaryDirectory() + "jump-top-stalls-\(UUID().uuidString).txt"
        try? FileManager.default.removeItem(atPath: stallPath)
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
        app.launchEnvironment["CMUX_MOBILE_STALL_DUMP"] = stallPath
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
        // The composer, as its field or (folded, as iOS 26 shows it at first) as its collapsed button.
        let field = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier IN %@", ["chat.composer.field", "agentChat.composer.collapsed"])).firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 90), "the chat never opened\n\(app.debugDescription)")
        Thread.sleep(forTimeInterval: 2)
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let bar = springboard.statusBars.firstMatch
        let toBottom = app.buttons["Jump to bottom"].firstMatch
        // How a tap on the status bar reaches the app differs by system: the system's status bar element (iOS
        // 27), or the app's own top edge under the clock (iOS 26). The first tap of the first round finds which
        // one moves the list (Jump to bottom shows once it is up the chat).
        var route: String?
        func tapStatusBar(_ way: String) {
            if way == "bar" { bar.tap() } else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.14, dy: 0.012)).tap() }
        }
        // Three rounds: up through older pages (they go to this phone's disk), back to the newest row, then
        // the status bar tapped twenty times as fast as XCUITest taps.
        var notes: [String] = []
        for round in 1...3 {
            for _ in 0..<12 {
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
                    .press(forDuration: 0.01, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)),
                           withVelocity: .fast, thenHoldForDuration: 0)
            }
            Thread.sleep(forTimeInterval: 1)
            if toBottom.waitForExistence(timeout: 3) { toBottom.tap() }
            Thread.sleep(forTimeInterval: 1.5)
            if round == 1 { shot(app, "jump-top-taps-before") }
            if route == nil {
                for way in (bar.waitForExistence(timeout: 2) ? ["bar", "edge"] : ["edge"]) {
                    tapStatusBar(way)
                    if toBottom.waitForExistence(timeout: 3) { route = way; break }
                }
                guard let route else { return XCTFail("no tap on the status bar moved the list up the chat") }
                XCTContext.runActivity(named: "status bar taps go by \(route)") { _ in }
                toBottom.tap()
                Thread.sleep(forTimeInterval: 1.5)
            }
            let began = Date()
            for _ in 0..<20 { tapStatusBar(route ?? "edge") }
            let tapsSeconds = Date().timeIntervalSince(began)
            // The app answers: a query of its tree within a few seconds, and the composer still there.
            let asked = Date()
            let answers = field.waitForExistence(timeout: 10)
            let answerSeconds = Date().timeIntervalSince(asked)
            let note = String(format: "round %d: 20 taps (%@) in %.2f s; the app answered in %.2f s", round, route ?? "-", tapsSeconds, answerSeconds)
            notes.append(note)
            XCTContext.runActivity(named: note) { _ in }
            print("JUMPTOP-RAPID \(note)")
            Thread.sleep(forTimeInterval: 2)
            shot(app, "jump-top-taps-after-round-\(round)")
            XCTAssertEqual(app.state, .runningForeground, "the app stopped during the taps (\(note))")
            XCTAssertTrue(answers, "the app stopped answering after the taps (\(note))")
            XCTAssertLessThan(answerSeconds, 3, note)
            XCTAssertLessThan(tapsSeconds, 40, "each tap waited on a busy app (\(note))")
        }
        let summary = XCTAttachment(string: notes.joined(separator: "\n"))
        summary.name = "jump-top-taps-timings"
        summary.lifetime = .keepAlways
        add(summary)
        // The taps took the reader up the chat: Jump to bottom is offered there.
        XCTAssertTrue(toBottom.waitForExistence(timeout: 5), "no Jump to bottom after the taps: the reader is not up the chat")
    }
}
