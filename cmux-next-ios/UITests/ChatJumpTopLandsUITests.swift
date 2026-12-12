import XCTest

/// Aziz, 2026-12-11, on a phone with `devswitch.chat.jumpTop` at `swap`: Jump to top a second after a chat
/// opened landed on the chat's second turn, under the edge's spinner, and the first turn went in above it
/// 3.5 s later. The chat was whole on the phone: its first turn waited above the list for its rows'
/// heights, and the jump went to the oldest row in the list.
///
/// The chat's own bench drives the jump in the app (`ChatScrollBench`, the `jumptop` pass, 0.6 s after the
/// chat's rows show) and counts, frame by frame, the frames the list rested with its first row on screen
/// while the chat's first turn was not in it, and the rows put in above after the landing. Both are 0.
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

    /// A long chat whose first page is still on the Mac and comes 2 s late: the reader is held where they
    /// are (no row moves), then lands on the first turn.
    ///
    /// The tap comes 0.5 s after the rows show, and again 0.25 s after: while the chat still opens. At
    /// 8012a22176c0 this case counted 7 frames of rows moving in the hold. The hold moved nothing: the
    /// composer was collapsing on its spring (the history's `historyLoading` had landed before the composer's
    /// view update, so the collapse was not taken for the chat opening), the rows rode the stack down 47 pt,
    /// and a frame of that spring beside the list's reload placed them 2,449 pt off, to rise back in the hold.
    /// `CMUX_MOBILE_CHAT_BENCH_OPEN_EVENT` makes every launch open that way (3 of 16 did by themselves);
    /// `chat.stackStill` at `on` is what keeps the rows still.
    @MainActor
    func testAJumpBeforeTheFirstPageHoldsTheReaderThenLandsOnTheFirstTurn() {
        for early in [500, 250] {
            let result = run(history: 300, early: early, extra: [
                "CMUX_MOBILE_STRESS_FIRST_PAGE_MS": "2000", "CMUX_MOBILE_CHAT_BENCH_OPEN_EVENT": "1", "CMUX_MOBILE_CHAT_STACKSTILL": "on",
            ])
            XCTAssertTrue(result.hasPrefix("short 0 inserts 0 holdMoves 0 "),
                          "tap \(early) ms after the rows: the jump rested short, moved during its hold, or rows went in above after: \(result)")
            XCTAssertTrue(result.hasSuffix("ok 1"), result)
        }
    }
}
