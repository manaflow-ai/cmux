import XCTest

/// Voice control drives the whole app and never speaks. The sentences come from the DEBUG script
/// (`CMUX_MOBILE_VOICE_CONTROL_SCRIPT`) in the microphone's place; the matcher, the navigation and the bar are the
/// real ones, over the mock account. Each run's screenshots, one per sentence, are the recording.
final class VoiceControlUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    /// Says `lines` and returns what each ended in ("done:cmux", "refused:close", "choose:Terminal,Browser").
    @MainActor
    @discardableResult
    private func say(_ lines: [String], name: String, dark: Bool = false, size: String? = nil, tab: String? = nil,
                     expect: [String], check: ((Int, XCUIApplication) -> Void)? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_VOICE_CONTROL_SCRIPT"] = lines.joined(separator: "\n")
        app.launchEnvironment["CMUX_MOBILE_VOICE_CONTROL_STEPS"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-devswitch.features.voiceControl", "on",
                                "-cmux-mobile-tab", tab ?? "workspaces"]
        if let size { app.launchArguments += ["-UIPreferredContentSizeCategoryName", size] }
        XCUIDevice.shared.appearance = dark ? .dark : .light
        app.launch()
        let bar = app.otherElements["voiceControl.bar"].firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout: 30), "the voice bar shows\n\(app.debugDescription)")
        for (index, wanted) in expect.enumerated() {
            let ended = NSPredicate { _, _ in ((bar.value as? String) ?? "").split(separator: "\n").count > index }
            _ = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: ended, object: nil)], timeout: 60)
            let record = ((bar.value as? String) ?? "").split(separator: "\n").map(String.init)
            XCTAssertEqual(record.indices.contains(index) ? record[index] : "nothing", wanted, "after “\(lines.joined(separator: " / "))”")
            check?(index, app)
            // The picture is of the page at rest.
            _ = XCTWaiter().wait(for: [XCTestExpectation(description: "the move ends")], timeout: 1)
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = String(format: "voice-control-%@-%02d", name, index)
            shot.lifetime = .keepAlways
            add(shot)
            RigSignal.post("voice-next")
        }
        return app
    }

    @MainActor
    func testGoesBetweenTabsWorkspacesAndTheirTabs() {
        let app = say(["show chief", "show workspaces", "open ghostty", "next tab", "tab one", "show all tabs", "hide the tab grid",
                       "go back", "open cmux", "open swift docs", "open the refactor transport layer agent"],
                      name: "navigate",
                      expect: ["done:Chief", "done:Workspaces", "done:ghostty", "done:Resolve merge conflicts", "done:zsh", "done:Tabs", "done:Hidden",
                               "done:Back", "done:cmux", "done:Swift docs", "done:Refactor transport layer"]) { index, app in
            if index == 2 { XCTAssertTrue(app.descendants(matching: .any)["workspace.ws-ghostty"].waitForExistence(timeout: 5)) }
        }
        XCTAssertTrue(app.descendants(matching: .any)["workspace.ws-cmux"].exists)
        app.terminate()
    }

    @MainActor
    func testOpensASettingAtItsRowAndNeverChangesIt() {
        let app = say(["open haptic feedback", "turn on haptic feedback", "open font size", "scroll to key clicks", "show settings",
                       "scroll to the bottom", "scroll to the top"],
                      name: "settings",
                      expect: ["done:Haptic feedback", "done:Haptic feedback: tap to change it", "done:Font size", "done:Key clicks",
                               "done:Settings", "done:Bottom", "done:Top"]) { index, app in
            guard index < 2 else { return }
            let haptics = app.switches["settings.haptics"].firstMatch
            XCTAssertTrue(haptics.waitForExistence(timeout: 5))
            XCTAssertEqual(haptics.value as? String, "1", "voice shows a setting, it never flips one")
        }
        app.terminate()
    }

    @MainActor
    func testOpensANewTabAfterAskingWhichKind() {
        say(["open cmux", "new tab", "the first one", "new browser", "new agent chat"], name: "new-tab",
            expect: ["done:cmux", "choose:Terminal,Browser,Agent", "done:New tab: Terminal", "done:New tab: Browser", "done:New tab: Agent"])
            .terminate()
    }

    @MainActor
    func testChatPanelsAndScrolling() {
        say(["open cmux", "open the refactor transport layer agent", "scroll to the top", "scroll to the bottom", "scroll up",
             "show session info", "go back", "show files", "show display settings", "find in this chat"], name: "chat",
            expect: ["done:cmux", "done:Refactor transport layer", "done:Top", "done:Bottom", "done:Scrolled up", "done:Info", "done:Back", "done:Files",
                     "done:Text and width", "done:Search"], check: { index, app in if index == 7 { self.assertPageClearOfBar(app, "Files and Artifacts") } }).terminate()
    }

    @MainActor
    func testStepsThroughAChatAndFindsInIt() {
        say(["open cmux", "open the refactor transport layer agent", "next match", "scroll to transport", "next match", "previous match",
             "next turn", "previous turn", "show the status", "go back", "show copy options", "go back"], name: "chat-steps",
            expect: ["done:cmux", "done:Refactor transport layer", "unavailable:Find something first", "done:Finding “transport”", "done:Match", "done:Match",
                     "done:Turn", "done:Turn", "done:Status", "done:Back", "done:Copy", "done:Back"], check: { index, app in
                         // The words are on the page: the transcript is at one, not at "No results".
                         guard index == 3 else { return }
                         let count = app.staticTexts.matching(NSPredicate(format: "label MATCHES %@", "[0-9]+ of [0-9]+")).firstMatch
                         XCTAssertTrue(count.waitForExistence(timeout: 2))
                     }).terminate()
    }

    @MainActor
    func testFindsInATerminal() {
        say(["open ghostty", "scroll to staff", "next match", "scroll to the top"], name: "terminal",
            expect: ["done:ghostty", "done:Finding “staff”", "done:Match", "done:Top"]).terminate()
    }

    @MainActor
    func testChiefsOwnSheets() {
        say(["show chief", "show chief info", "go back", "show chat colors", "go back", "new message", "go back", "scroll to the top",
             "scroll to the bottom"], name: "chief",
            expect: ["done:Chief", "done:Info", "done:Back", "done:Chat colors", "done:Back", "done:New message", "done:Back", "done:Top",
                     "done:Bottom"], check: { index, app in if index == 5 { self.assertPageClearOfBar(app, "New Message") } }).terminate()
    }

    /// A sheet at its full height has its title and its buttons under the bar, not behind it.
    @MainActor
    private func assertPageClearOfBar(_ app: XCUIApplication, _ title: String) {
        let bar = app.otherElements["voiceControl.bar"].firstMatch
        let page = app.staticTexts[title].firstMatch
        XCTAssertTrue(page.waitForExistence(timeout: 3), title)
        // A snapshot, since the page may still be on its way in: asking a missing element for its frame ends the test.
        let clear = NSPredicate { _, _ in
            guard let page = try? page.snapshot(), let bar = try? bar.snapshot() else { return false }
            return page.frame.minY >= bar.frame.maxY - 4
        }
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: clear, object: nil)], timeout: 2), .completed,
                       "bar \(String(describing: try? bar.snapshot().frame)), \(title) \(String(describing: try? page.snapshot().frame))")
    }

    @MainActor
    func testEverySettingsPage() {
        let pages = ["Appearance", "Notifications", "Terminal", "Devices", "Account", "Help", "About", "Privacy"]
        say(pages.map { "open \($0.lowercased()) settings" }, name: "settings-pages", expect: pages.map { "done:\($0 == "Privacy" ? "Privacy & Security" : $0)" }).terminate()
    }

    @MainActor
    func testListsSearchesAndSheets() {
        say(["show teams", "hide teams", "search workspaces", "new task", "scroll to dotfiles", "what can I say", "never mind"],
            name: "lists",
            expect: ["done:Teams", "done:Hidden", "done:Search", "done:New task", "done:dotfiles", "done:Things to say",
                     "done:Cancelled"]).terminate()
    }

    /// The allowlist on the whole app: nothing said here closes, sends, stops or signs out.
    @MainActor
    func testHarmfulRequestsAreRefusedAndChangeNothing() {
        let app = say(["open cmux", "close this tab", "close the workspace", "kill the agent", "send hello", "merge it", "sign out",
                       "delete everything", "open ghostty and delete it"],
                      name: "refused",
                      expect: ["done:cmux", "refused:close", "refused:close", "refused:kill", "refused:send", "refused:merge",
                               "refused:sign out", "refused:delete", "refused:delete"])
        XCTAssertTrue(app.descendants(matching: .any)["workspace.ws-cmux"].exists, "still where it was, signed in")
        app.terminate()
    }

    /// New words cut off what was being said; only the second sentence is done.
    @MainActor
    func testNewSpeechTakesOver() {
        say(["!cut open ghostty and then", "open cmux"], name: "barge-in", expect: ["done:cmux"]).terminate()
    }

    @MainActor
    func testFailuresSayWhy() {
        for (line, title) in [("!denied", "Microphone is off"), ("!offline", "You’re offline"), ("!model", "Speech didn’t load"),
                              ("!microphone", "Microphone didn’t start")] {
            let app = say([line], name: "failure", expect: [])
            let shown = app.staticTexts["voiceControl.title"].firstMatch
            let named = NSPredicate(format: "label == %@", title)
            XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: named, object: shown)], timeout: 10), .completed,
                           "\(line): \(shown.label)")
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = "voice-control-failure-\(line.dropFirst())"
            shot.lifetime = .keepAlways
            add(shot)
            app.buttons["voiceControl.end"].firstMatch.tap()
            XCTAssertTrue(app.otherElements["voiceControl.bar"].firstMatch.waitForNonExistence(timeout: 5))
            app.terminate()
        }
    }

    /// Off in the background, back by itself, and End ends it.
    @MainActor
    func testStopsListeningInTheBackground() {
        let app = say(["open ghostty", "!wait 6", "open cmux"], name: "background", expect: ["done:ghostty"])
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10))
        app.activate()
        let bar = app.otherElements["voiceControl.bar"].firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout: 10))
        let back = NSPredicate { _, _ in ((bar.value as? String) ?? "").contains("done:cmux") }
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: back, object: nil)], timeout: 25), .completed)
        app.buttons["voiceControl.end"].firstMatch.tap()
        XCTAssertTrue(bar.waitForNonExistence(timeout: 5))
        app.terminate()
    }

    /// The bar in dark, and at the largest text.
    @MainActor
    func testLooks() {
        let lines = ["open cmux", "new tab", "never mind", "what can I say", "close this tab", "the weather is lovely"]
        let ends = ["done:cmux", "choose:Terminal,Browser,Agent", "done:Cancelled", "done:Things to say", "refused:close", "unsure:the weather is lovely"]
        say(lines, name: "light", expect: ends).terminate()
        say(lines, name: "dark", dark: true, expect: ends).terminate()
        say(lines, name: "ax5", size: "UICTContentSizeCategoryAccessibilityXXXL", expect: ends).terminate()
        XCUIDevice.shared.appearance = .light
    }
}
