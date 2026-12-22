import XCTest

/// Live Build (`LiveBuildDemoRoot`): voice beside the app the agent builds. The Mac, the agent and
/// the voice are scripted; the page loads through the real `localhost` forwarder and updates in
/// place. Run it on iPhone Duo (`device=iPhone,Duo`) for both displays and on any iPhone for the switch.
final class LiveBuildUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    private static let prompts = "Make the header feel like a sunrise.|Add a menu with three drinks.|Now let me order."

    /// Three spoken prompts, each changing the page with no reload; the last page takes taps.
    @MainActor
    func testSpokenPromptsChangeTheApp() {
        let app = launch("demo", prompts: Self.prompts)
        showApp(app)
        for (step, text) in ["Good morning.", "Flat white", "Order · $0.00"].enumerated() {
            XCTAssertTrue(page(app, text).waitForExistence(timeout: 45), "step \(step + 1): \(text)\n\(app.debugDescription)")
            pause(1)
            attach(app, "demo-\(step + 1)")
        }
        XCTAssertTrue(page(app, "Loads: 1").exists, "every edit came in place: a reload would count\n\(app.debugDescription)")
        page(app, "Flat white").tap()
        XCTAssertTrue(page(app, "Order · $4.50").waitForExistence(timeout: 5), "the app takes taps")
        attach(app, "demo-ordered")
    }

    /// Nothing runs at first; the tab the agent opens shows by itself.
    @MainActor
    func testTheAppTheAgentOpensShows() {
        let app = launch("start", prompts: "Start the app.")
        showApp(app)
        XCTAssertTrue(app.textFields["liveBuild.address"].waitForExistence(timeout: 15))
        attach(app, "start-empty")
        XCTAssertTrue(page(app, "Good morning.").waitForExistence(timeout: 45), app.debugDescription)
    }

    /// A permission is answered beside the voice.
    @MainActor
    func testAPermissionIsAnsweredHere() {
        let app = launch("permission", prompts: "Make the header feel like a sunrise.")
        let allow = app.buttons["Allow once"].firstMatch
        XCTAssertTrue(allow.waitForExistence(timeout: 30), app.debugDescription)
        attach(app, "permission")
        allow.tap()
        showApp(app)
        XCTAssertTrue(page(app, "Good morning.").waitForExistence(timeout: 30))
    }

    /// The way in and out in the app itself: the chat's tab menu opens it, and closed, the
    /// workspace shows its web page again (Live Build had its one web view).
    @MainActor
    func testOpensFromTheChatsMenuAndGivesThePagesBack() {
        let app = XCUIApplication()
        app.launchEnvironment = ["CMUX_MOBILE_MOCK_AUTH": "1", "CMUX_MOBILE_MOCK_STRIP": "1", "CMUX_MOBILE_VOICE_MODE_DEMO": "1",
                                 "CMUX_MOBILE_VOICE_MODE_DEMO_PROMPT": "Hello."]
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore", "-cmuxMobile.settings.horizontalTabs", "<true/>",
                                "-devswitch.shell.toolbarPlacement", "top", "-devswitch.features.voice", "on"]
        app.launch()
        app.passFirstRunSetup()
        let workspace = app.buttons["workspace.row.ws-strip"]
        XCTAssertTrue(workspace.waitForExistence(timeout: 30), app.debugDescription)
        workspace.tap()
        let strip = app.descendants(matching: .any)["tabs.strip"].firstMatch
        XCTAssertTrue(strip.waitForExistence(timeout: 15), app.debugDescription)
        pause(1.5)
        let row = app.buttons["tabs.tabMenu.chat.liveBuild"].firstMatch
        for _ in 0 ..< 3 where !row.exists {
            let active = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.'")).allElementsBoundByIndex.first { $0.isSelected }
            app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: active?.frame.midX ?? app.frame.midX, dy: strip.frame.midY)).tap()
            _ = row.waitForExistence(timeout: 3)
        }
        XCTAssertTrue(row.exists, "the chat's menu offers Live Build\n\(app.debugDescription)")
        attach(app, "menu")
        row.tap()
        let close = app.buttons["liveBuild.close"].firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 15), app.debugDescription)
        // Its picker lists the workspace's page; with nothing that looks like the app, the pane is empty.
        XCTAssertTrue(app.descendants(matching: .any)["voicePane"].firstMatch.waitForExistence(timeout: 10))
        pause(1)
        attach(app, "opened")
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 10), "Close closes it")
        // One tab at a time, as a person pages: a tap on the chip after the selected one.
        let order = ["t-strip-wellbeing", "t-strip-ho", "t-strip-greeting", "t-strip-zsh", "t-strip-docs"]
        for (from, to) in zip(order, order.dropFirst()) {
            XCTAssertTrue(app.buttons["tabs.strip.chip.\(from)"].firstMatch.isSelected, "on \(from)")
            let next = app.buttons["tabs.strip.chip.\(to)"].firstMatch
            XCTAssertTrue(next.waitForExistence(timeout: 5), "\(to) is listed\n\(app.debugDescription)")
            // The middle of its visible part, left of the New Tab chip at the trailing edge.
            let newTab = app.descendants(matching: .any)["tabs.strip.new"].firstMatch
            let end = min(next.frame.maxX, strip.frame.maxX, newTab.exists ? newTab.frame.minX + 10 : .infinity)
            app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: (max(next.frame.minX, strip.frame.minX) + end) / 2, dy: strip.frame.midY)).tap()
            let landed = expectation(for: NSPredicate(format: "isSelected == true"), evaluatedWith: next)
            wait(for: [landed], timeout: 10)
            pause(1)
        }
        XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 15), "the workspace has its page back\n\(app.debugDescription)")
        attach(app, "closed-page")
    }

    /// Every state that is not the happy path, light and dark.
    @MainActor
    func testStates() {
        for look in ["light", "dark"] {
            for (scene, element) in [("empty", "liveBuild.address"), ("slow", "liveBuild.app.loading"),
                                     ("server-down", "browser.native.problem"), ("offline", "liveBuild.app.offline")] {
                let app = launch(scene, prompts: "", look: look)
                showApp(app)
                XCTAssertTrue(app.descendants(matching: .any)[element].firstMatch.waitForExistence(timeout: 25), "\(scene)\n\(app.debugDescription)")
                pause(1)
                attach(app, "\(scene)-\(look)")
                app.terminate()
            }
            for (voice, name, button) in [("fail", "voice-failed", "voicePane.start"), (nil, "voice-no-key", "Open Settings")] {
                let app = launch("demo", voice: voice, prompts: "", look: look)
                XCTAssertTrue(app.buttons[button].firstMatch.waitForExistence(timeout: 25), "\(name)\n\(app.debugDescription)")
                pause(1)
                attach(app, "\(name)-\(look)")
                app.terminate()
            }
        }
    }

    /// The Talk | App switch (cover display, every other iPhone) goes to the app; both halves need nothing.
    @MainActor private func showApp(_ app: XCUIApplication) {
        _ = app.descendants(matching: .any)["voicePane"].firstMatch.waitForExistence(timeout: 20)
        let side = app.segmentedControls["liveBuild.side"]
        if side.exists { side.buttons.element(boundBy: 1).tap() }
    }

    @MainActor private func page(_ app: XCUIApplication, _ text: String) -> XCUIElement {
        app.webViews.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    @MainActor private func launch(_ scene: String, voice: String? = "1", prompts: String, look: String = "light") -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-cmux-mobile-live-build", scene, "-cmux-mobile-gallery-appearance", look]
        app.launchEnvironment["CMUX_MOBILE_VOICE_MODE_DEMO"] = voice
        app.launchEnvironment["CMUX_MOBILE_VOICE_MODE_DEMO_PROMPT"] = prompts
        app.launch()
        return app
    }

    @MainActor private func pause(_ seconds: TimeInterval) {
        let wait = XCTestExpectation(description: "settle")
        wait.isInverted = true
        _ = XCTWaiter.wait(for: [wait], timeout: seconds)
    }

    @MainActor private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
