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
