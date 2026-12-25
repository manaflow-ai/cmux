import XCTest

/// Aziz, 2026-12-11, on a phone with `devswitch.chat.jumpTop` at `swap`: Jump to top a second after a chat
/// opened landed on the chat's second turn, under the edge's spinner, and the first turn went in above it
/// 3.5 s later. The chat was whole on the phone: its first turn waited above the list for its rows'
/// heights, and the jump went to the oldest row in the list.
///
/// The chat's own bench drives the jump in the app (`ChatScrollBench`, the `jumptop` pass, 0.6 s after the
/// chat's rows show) and counts, frame by frame, the frames the list rested with its first row on screen
/// while the oldest turn this phone holds was not in it, and the rows put in above after the landing. Both are 0.
final class ChatJumpTopLandsUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    private func run(history: Int, early: Int, extra: [String: String] = [:]) -> String {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_STRESS_MOCK"] = "3"
        app.launchEnvironment["CMUX_MOBILE_STRESS_MOCK_RATE"] = "0"
        app.launchEnvironment["CMUX_MOBILE_STRESS_HISTORY"] = "\(history)"
        app.launchEnvironment["CMUX_MOBILE_STRESS_STREAM"] = "0"
        app.launchEnvironment["CMUX_MOBILE_STRESS_RICH"] = "hosted"
        app.launchEnvironment["CMUX_MOBILE_CHAT_BENCH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_CHAT_BENCH_PASSES"] = "jumptop"
        app.launchEnvironment["CMUX_MOBILE_CHAT_BENCH_EDGE_S"] = "5"
        app.launchEnvironment["CMUX_MOBILE_CHAT_BENCH_EARLY_MS"] = "\(early)"
        app.launchEnvironment["CMUX_MOBILE_CHAT_JUMPTOP"] = "swap"
        for (name, value) in extra { app.launchEnvironment[name] = value }
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES"]
        app.launch()
        defer { app.terminate() }
        let mark = app.staticTexts["chat-bench-top"]
        XCTAssertTrue(mark.waitForExistence(timeout: 90), "the bench ended\n\(app.debugDescription)")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "jump-top-\(history)-turns-landed"
        shot.lifetime = .keepAlways
        add(shot)
        return mark.label
    }

    /// A short chat, whole on the phone, tapped in its first moment (the phone's case).
    @MainActor
    func testAJumpInAShortChatsFirstMomentLandsOnItsFirstTurn() {
        let result = run(history: 5, early: 600)
        XCTAssertTrue(result.hasPrefix("short 0 inserts 0 "), "Jump to top rested short of the first turn, or rows went in above after: \(result)")
        XCTAssertTrue(result.hasSuffix("ok 1"), result)
    }

    /// A long chat with older pages still on the Mac (Aziz, 2026-12-15: "jump to top should jump to the top
    /// of the highest traversed page ... instead of trying to traverse through all pages forcibly and with
    /// delay"): the jump lands on the oldest turn this phone holds at once, and no row goes in above it
    /// after. The Mac's first page would come 2 s late if it were asked for; nothing waits for it.
    ///
    /// The tap comes 0.5 s after the rows show, and again 0.25 s after: while the chat still opens.
    /// `CMUX_MOBILE_CHAT_BENCH_OPEN_EVENT` makes every launch open with an event planted behind the history,
    /// and `chat.stackStill` at `on` keeps the rows still while the composer settles (see the history of
    /// this test for the 7 frames of motion it caught at 8012a22176c0).
    @MainActor
    func testAJumpInALongChatLandsOnTheOldestTurnHeldAtOnce() {
        for early in [500, 250] {
            let result = run(history: 300, early: early, extra: [
                "CMUX_MOBILE_STRESS_FIRST_PAGE_MS": "2000", "CMUX_MOBILE_CHAT_BENCH_OPEN_EVENT": "1", "CMUX_MOBILE_CHAT_STACKSTILL": "on",
            ])
            XCTAssertTrue(result.hasPrefix("short 0 inserts 0 holdMoves 0 "),
                          "tap \(early) ms after the rows: the jump rested short of the oldest turn held, moved during a hold, or rows went in above after: \(result)")
            XCTAssertTrue(result.hasSuffix("ok 1"), result)
        }
    }
}
