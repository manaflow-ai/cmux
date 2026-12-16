import XCTest

/// Aziz, 2026-12-16: "i still experience the crash when double jumping to top in super successive fashion". Taps on
/// the status bar over Chief's conversation as fast as a thumb makes them: each real tap is followed by 20 more through
/// UIKit's own handler (`CMUX_MOBILE_CHIEF_TOP_TAP_STORM`, `ConversationViewController.stormAfterTap`), because XCUITest
/// waits for the app to go idle before each of its taps (about 0.4 s apart). A long history
/// (`CMUX_MOBILE_CHIEF_HISTORY`) pages up 50 messages at a time; each page is measured off the main thread before its
/// rows go in. No page above may be asked for while one is still on its way into the rows (`stale`): the rows' top is
/// stale then, and on a phone that read page after page (24 in 0.6 s) and the app hung and was killed.
final class ChiefTopTapStormUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor func testTapsThirtyMillisecondsApart() { storm("20,30") }
    @MainActor func testTapsOnTheNextTurnOfTheMainQueue() { storm("20,0") }
    @MainActor func testTapsSixtyMillisecondsApart() { storm("20,60") }

    @MainActor
    private func storm(_ spec: String) {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_CHIEF_HISTORY"] = "12000"
        app.launchEnvironment["CMUX_MOBILE_CHIEF_TOP_TAP_STORM"] = spec
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "chief-open"]
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.cells["conversation.message.msg_local_7"].waitForExistence(timeout: 60), "Chief's conversation opened\n\(app.debugDescription)")
        Thread.sleep(forTimeInterval: 2)
        let bar = XCUIApplication(bundleIdentifier: "com.apple.springboard").statusBars.firstMatch
        let transcript = app.collectionViews["conversation.transcript"]
        let parts = spec.split(separator: ",").compactMap { Double($0) }
        let stormSeconds = parts[0] * parts[1] / 1000 + 0.3
        var notes: [String] = []
        var lastMessages = 0
        var lastStale = 0
        for round in 1...4 {
            if bar.waitForExistence(timeout: 2) { bar.tap() } else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.14, dy: 0.012)).tap() }
            Thread.sleep(forTimeInterval: stormSeconds)
            let asked = Date()
            let answers = transcript.waitForExistence(timeout: 12)
            let answerSeconds = Date().timeIntervalSince(asked)
            Thread.sleep(forTimeInterval: 1.5)
            let fields = ((transcript.value as? String) ?? "").split(separator: " ").map(String.init)
            func value(_ key: String) -> Int { fields.firstIndex(of: key).flatMap { $0 + 1 < fields.count ? Int(fields[$0 + 1]) : nil } ?? -1 }
            let stale = value("stale"), messages = value("messages")
            let note = String(format: "round %d: storm %@: answered in %.2f s; %d messages (+%d), oldest %d, stale asks %d (+%d)",
                              round, spec, answerSeconds, messages, messages - lastMessages, value("oldest"), stale, stale - lastStale)
            notes.append(note)
            print("CHIEF-TOPTAP-STORM \(note)")
            XCTContext.runActivity(named: note) { _ in }
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "storm-\(round)"
            shot.lifetime = .keepAlways
            add(shot)
            XCTAssertEqual(app.state, .runningForeground, "the app stopped during the taps (\(note))")
            XCTAssertTrue(answers, "the app stopped answering after the taps (\(note))")
            XCTAssertLessThan(answerSeconds, 3, note)
            lastMessages = messages
            lastStale = stale
        }
        let summary = XCTAttachment(string: notes.joined(separator: "\n"))
        summary.name = "chief-toptap-storm"
        summary.lifetime = .keepAlways
        add(summary)
        XCTAssertEqual(lastStale, 0, "pages above were asked for while a landed page was not in the rows yet:\n\(notes.joined(separator: "\n"))")
    }
}
