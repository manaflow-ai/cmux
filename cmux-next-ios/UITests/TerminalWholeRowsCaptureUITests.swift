import XCTest

/// Leo 2026-11-29: "there's an extra row above and the thing clashes";
/// 2026-12-01: the phone shows the grid the Mac sends, scrolling line by line,
/// with no extra row or gap under the top bar. With `CmuxMobileTerminalWholeRows`
/// on, the page holds whole rows: the captures show row 0 starting right under
/// the bar, keyboard down and up, in a plain shell and in Claude Code.
final class TerminalWholeRowsCaptureUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testPlainShellWholeRowsKeyboardDownAndUp() throws {
        try capture(phase: "kbshell", first: "shell.", name: "shell", extra: ["-CmuxMobileTerminalDemoShell", "follow"])
    }

    @MainActor
    func testClaudeCodeWholeRowsKeyboardDownAndUp() throws {
        try capture(phase: "kbclaude", first: "tui.", name: "claude", extra: [])
    }

    @MainActor
    private func capture(phase: String, first: String, name: String, extra: [String]) throws {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-CmuxMobileTerminalWholeRows", "YES",
                                "-CmuxMobileTerminalDemo", "-CmuxMobileTerminalDemoEmbedded",
                                "-CmuxMobileTerminalDemoPhases", phase] + extra
        app.launch()

        let probe = app.staticTexts["debug.terminal-demo"]
        XCTAssertTrue(probe.waitForExistence(timeout: 30), "the terminal demo's step label\n\(app.debugDescription)")
        var shot: Set<String> = []
        var demo = ""
        let deadline = Date().addingTimeInterval(120)
        while Date() < deadline, !demo.hasPrefix("done.") {
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
            demo = probe.label
            for step in [first, "show0", "hide0"] where demo.hasPrefix(step) && !shot.contains(step) {
                RunLoop.current.run(until: Date().addingTimeInterval(1.0))
                let label = step == first ? "keyboard-down" : step == "show0" ? "keyboard-up" : "keyboard-down-again"
                let attachment = XCTAttachment(screenshot: app.screenshot())
                attachment.name = "whole-rows-\(name)-\(label)"
                attachment.lifetime = .keepAlways
                add(attachment)
                shot.insert(step)
            }
        }
        XCTAssertTrue(shot.isSuperset(of: [first, "show0", "hide0"]), "each keyboard state was captured (\(shot.sorted()), \(demo))")
    }
}
