import XCTest

/// Aziz, 2026-12-04 (Claude Code on his phone, keyboard up): the page pinned
/// the app's first rows over a bottom-pinned body, so two parts of the grid
/// that are not next to each other sat next to each other, a hairline
/// between them. "never do anything artificial like this since TUI programs
/// constantly change." This reverses the 2026-11-15 no-resize call (#43454):
/// the soft keyboard gives a full-screen app the rows above it, one real
/// resize per settled toggle, and the app redraws its own screen; a shell
/// never resizes for the keyboard. What is on screen is one contiguous slice
/// of the app's grid in every frame.
///
/// The terminal demo (`-CmuxMobileTerminalDemoMac`: the mock answers a resize
/// as the Mac does, a round trip later) shows and hides the keyboard five
/// times; the last step reads `done.rz<before>-<after>.redraw=<ms,...>.steps=...`:
/// the grid sizes the page sent, and how long each redraw took to reach the
/// screen after the keyboard stopped. `-CmuxMobileTerminalDemoRowCodes` ends
/// every row in two colored cells that give its number, for the continuity
/// check on the frames (tools/ios-terminal-row-codes.py in cmuxterm-hq).
final class TerminalKeyboardTUIResizeUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testTheKeyboardResizesVimOncePerToggle() throws {
        try runKeyboardRounds(phase: "kbtui", name: "vim")
    }

    /// htop reports the mouse and redraws every 0.9 s on its own.
    @MainActor
    func testTheKeyboardResizesHtopOncePerToggle() throws {
        try runKeyboardRounds(phase: "kbtui", name: "htop", arguments: ["-CmuxMobileTerminalDemoTUI", "htop"])
    }

    /// A screen with a header box on its first rows and the input box on its
    /// last: the app redraws both for the rows above the keyboard.
    @MainActor
    func testAnAgentWithAHeaderBoxRedrawsItAboveTheKeyboard() throws {
        try runKeyboardRounds(phase: "kbclaude", name: "claude")
    }

    /// Claude Code as it draws: no fixed header (its welcome box scrolls
    /// away), the whole screen redrawn at once.
    @MainActor
    func testClaudeCodeRedrawsAboveTheKeyboard() throws {
        try runKeyboardRounds(phase: "kbclaudereal", name: "claude-real")
    }

    /// The same, a new line every 120 ms through every toggle.
    @MainActor
    func testAStreamingClaudeCodeRedrawsAboveTheKeyboard() throws {
        try runKeyboardRounds(phase: "kbclauderealstream", name: "claude-real-stream")
    }

    /// In a light terminal theme (the Mac's Solarized Light).
    @MainActor
    func testAStreamingClaudeCodeRedrawsAboveTheKeyboardInALightTheme() throws {
        try runKeyboardRounds(phase: "kbclauderealstream", name: "claude-real-stream-light", arguments: ["-CmuxMobileTerminalDemoLight"])
    }

    /// The same with the Mac 250 ms away: what the redraw costs on a slow link.
    @MainActor
    func testAStreamingClaudeCodeRedrawsAboveTheKeyboardOnASlowLink() throws {
        try runKeyboardRounds(phase: "kbclauderealstream", name: "claude-real-stream-slow", arguments: ["-CmuxMobileTerminalDemoMacMs", "250"])
    }

    @MainActor
    func testTheKeyboardResizesVimOncePerToggleInLightMode() throws {
        try runKeyboardRounds(phase: "kbtui", name: "vim-light", arguments: ["-CmuxMobileTerminalDemoLight"])
    }

    /// A shell keeps its rows: the keyboard covers the bottom of its
    /// document, which scrolls.
    @MainActor
    func testTheKeyboardNeverResizesAShell() throws {
        try runKeyboardRounds(phase: "kbshell", name: "shell", arguments: ["-CmuxMobileTerminalDemoShell", "codes"], fullScreen: false)
    }

    @MainActor
    func testTheKeyboardNeverResizesAShellInLightMode() throws {
        try runKeyboardRounds(phase: "kbshell", name: "shell-light", arguments: ["-CmuxMobileTerminalDemoShell", "codes", "-CmuxMobileTerminalDemoLight"],
                              fullScreen: false)
    }

    @MainActor
    private func runKeyboardRounds(phase: String, name: String, arguments: [String] = [], fullScreen: Bool = true) throws {
        XCUIDevice.shared.orientation = .portrait
        // The phone's look follows the terminal's theme: dark with the dark
        // theme, light with the light one (the Mac's Solarized Light).
        XCUIDevice.shared.appearance = arguments.contains("-CmuxMobileTerminalDemoLight") ? .light : .dark
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-CmuxMobileTerminalDemo", "-CmuxMobileTerminalDemoEmbedded",
                                "-CmuxMobileTerminalDemoMac", "-CmuxMobileTerminalDemoRowCodes",
                                "-CmuxMobileTerminalDemoPhases", phase] + arguments
        app.launchArguments += ZeroArm.arguments
        app.launch()

        let probe = app.staticTexts["debug.terminal-demo"]
        XCTAssertTrue(probe.waitForExistence(timeout: 30), "the terminal demo's step label\n\(app.debugDescription)")

        // Screenshots: keyboard down; keyboard up at once (the app's redraw
        // on its way: the grid it has, top clipped) and settled (redrawn);
        // keyboard down again. And the keyboard's state then.
        var shot: Set<String> = []
        var keyboardShown: [String: Bool] = [:]
        var demo = ""
        let start = fullScreen ? "tui." : "shell."
        let deadline = Date().addingTimeInterval(150)
        while Date() < deadline, !demo.hasPrefix("done.") {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            demo = probe.label
            if demo.hasPrefix("show0"), !shot.contains("show0-early") {
                attach(app, "\(name)-keyboard-up-early")
                shot.insert("show0-early")
            }
            for step in [start, "show0", "hide0"] where demo.hasPrefix(step) && !shot.contains(step) {
                // The keyboard's animation, the resize settle and the
                // redraw are over by then; the next step is 2.5 s after this one.
                RunLoop.current.run(until: Date().addingTimeInterval(1.0))
                keyboardShown[step] = app.keyboards.firstMatch.exists
                attach(app, step == start ? "\(name)-keyboard-down" : step == "show0" ? "\(name)-keyboard-up" : "\(name)-keyboard-down-again")
                shot.insert(step)
            }
        }
        print("kbd-tui demo (\(phase)): \(demo) keyboard: \(keyboardShown)")
        XCTContext.runActivity(named: "demo: \(demo)") { _ in }
        XCTAssertTrue(demo.hasPrefix("done.rz"), "the demo finished (\(demo))")
        XCTAssertTrue(shot.isSuperset(of: [start, "show0", "hide0"]), "each keyboard state was captured (\(shot.sorted()), \(demo))")
        XCTAssertEqual(keyboardShown["show0"], true, "the keyboard toggle showed the soft keyboard (\(keyboardShown))")
        XCTAssertEqual(keyboardShown["hide0"], false, "the keyboard toggle hid the soft keyboard (\(keyboardShown))")
        // `done.rz<before>-<after>.redraw=...`: the counts before the step log.
        let rz = demo.dropFirst("done.rz".count).split(separator: ".").first ?? ""
        let counts = rz.split(separator: "-").compactMap { Int($0) }
        XCTAssertEqual(counts.count, 2, "resize counts in \(demo)")
        XCTAssertGreaterThan(counts.first ?? 0, 0, "the page claimed its grid on attach (\(demo))")
        let steps = demo.components(separatedBy: ".steps=").dropFirst().first?.split(separator: ",").compactMap { item -> Int? in
            let kv = item.split(separator: ":")
            return kv.count == 2 ? Int(kv[1]) : nil
        } ?? []
        XCTAssertEqual(steps.count, 10, "five shows and five hides (\(demo))")
        guard fullScreen else {
            XCTAssertEqual(counts.last, counts.first, "the keyboard resized a shell (\(demo))")
            return
        }
        // Ten toggles, ten resizes: one per settled keyboard move.
        XCTAssertEqual(steps, Array(repeating: 1, count: 10), "one resize per toggle (\(demo))")
        XCTAssertEqual((counts.last ?? 0) - (counts.first ?? 0), 10, "resizes for ten toggles (\(demo))")
        // The redraw reached the screen after each move, and soon.
        let redraw = demo.components(separatedBy: ".redraw=").dropFirst().first?
            .components(separatedBy: ".steps=").first?.split(separator: ",").compactMap { Int($0) } ?? []
        XCTAssertEqual(redraw.count, 10, "a redraw for each keyboard move (\(demo))")
        XCTAssertTrue(redraw.allSatisfy { $0 >= 0 && $0 < 1500 }, "the app's redraw came \(redraw) ms after the keyboard stopped (\(demo))")
        let summary = XCTAttachment(string: "redraw-ms=\(redraw.map(String.init).joined(separator: ","))\n\(demo)\n")
        summary.name = "\(name)-redraw-ms.txt"
        summary.lifetime = .keepAlways
        add(summary)
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
