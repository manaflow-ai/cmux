import XCTest

/// The top bar never shows the New Tab chip's title cut under Tabs (App Store frames, 2026-12-05: "+ Ne"
/// beside a Codex terminal titled "bakery-site", "+ N" beside "Claude Code"). Beside the current tab, or
/// held at the trailing edge, the chip is its "+" alone; its title shows once the row brings the whole
/// chip in (`StripPaging.lastTitleOpacity`). A capture driver for the before and after frames: its notes
/// say where the chips are, the frames are the proof. Run it at the base and at the head, with `video`,
/// once per phone (`device=iPhone,17,Pro,Max`, `device=iPhone,17,Pro`, `device=iPhone,16e`):
///
///     scripts/ios-live/ios-live test --ref SHA test ui=NewTabTitleFitUITests video device=iPhone,17,Pro,Max
///
/// - Each scene at rest, light and dark: the titles agents set ("bakery-site", "Claude Code"), an agent
///   chat with a long title, a web page, a short title, and the first of four tabs (New Tab held).
/// - The two agent titles at the largest text size (the bar's sizes are fixed; nothing may move).
/// - A swipe past the last tab onto New Tab (its title comes in whole, its menu opens), a tap outside
///   (back to the tab), then a tap on the "+" (the menu again).
final class NewTabTitleFitUITests: XCTestCase {
    /// A scene: its name, the workspace's tabs (`KIND:TITLE|...`, "_" for a space; MockData's
    /// `CMUX_MOBILE_MOCK_STRIP_TITLES`) and the current tab (nil: the last).
    private struct Scene {
        var name: String
        var tabs: String
        var active: Int? = nil
    }

    private static let scenes = [
        Scene(name: "codex-terminal", tabs: "terminal:bakery-site"),
        Scene(name: "claude-terminal", tabs: "terminal:Claude_Code"),
        Scene(name: "agent-chat", tabs: "terminal:bakery-site|agent:On_phones_the_four_menu_cards_get_squeezed_into_narrow_columns"),
        Scene(name: "browser", tabs: "browser:localhost:5173"),
        Scene(name: "short-title", tabs: "terminal:zsh"),
        Scene(name: "held-first-of-four", tabs: "terminal:Claude_Code|agent:Fix_the_menu_grid|browser:localhost:5173|terminal:zsh",
              active: 0),
    ]

    override func setUp() {
        // Every state is a frame: one miss must not cost the rest.
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor func testAtRestDark() { atRest("dark") }
    @MainActor func testAtRestLight() { atRest("light") }

    /// The two agent titles at the largest accessibility text size.
    @MainActor func testLargestText() {
        for (scene, appearance) in [(Self.scenes[0], "dark"), (Self.scenes[1], "light")] {
            let app = open(scene, appearance, largestText: true)
            capture(app, "\(appearance)-ax5-\(scene.name)")
            app.terminate()
        }
    }

    /// Onto New Tab and back, then a tap on its "+", in the recording.
    @MainActor func testSwipeOntoNewTab() {
        for appearance in ["dark", "light"] {
            let scene = Self.scenes[0]
            let app = open(scene, appearance)
            guard let strip = strip(app) else { continue }
            capture(app, "\(appearance)-motion-1-at-rest")
            let center = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY))
            // A slow swipe past the last tab, held a moment before it lifts: the chip comes in.
            center.press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: -150, dy: 0)),
                         withVelocity: XCUIGestureVelocity(rawValue: 300), thenHoldForDuration: 0.8)
            pause(1.2)
            capture(app, "\(appearance)-motion-2-on-new-tab")
            // A tap outside the menu: back on the tab.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85)).tap()
            pause(1.4)
            capture(app, "\(appearance)-motion-3-back")
            // A tap on the "+": the row rolls to the chip and its menu opens.
            if let chip = newTabFrame(app) {
                app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: chip.minX + 25, dy: strip.frame.midY)).tap()
                pause(1.2)
                capture(app, "\(appearance)-motion-4-tapped-plus")
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85)).tap()
                pause(1.2)
            }
            app.terminate()
        }
    }

    @MainActor
    private func atRest(_ appearance: String) {
        for scene in Self.scenes {
            let app = open(scene, appearance)
            capture(app, "\(appearance)-\(scene.name)")
            app.terminate()
        }
    }

    // MARK: Helpers

    @MainActor
    private func open(_ scene: Scene, _ appearance: String, largestText: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP_TITLES"] = scene.tabs
        if let active = scene.active { app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP_ACTIVE"] = "\(active)" }
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", appearance,
                                "-cmuxMobile.settings.horizontalTabs", "<true/>"]
        if largestText {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        app.launch()
        app.passFirstRunSetup()
        let row = app.buttons["workspace.row.ws-strip"]
        if row.waitForExistence(timeout: 30) {
            row.tap()
        } else {
            note("\(scene.name)-open", "no workspace row\n\(app.debugDescription)")
        }
        _ = strip(app)
        pause(1.5)
        return app
    }

    @MainActor
    private func strip(_ app: XCUIApplication) -> XCUIElement? {
        let strip = app.descendants(matching: .any)["tabs.strip"]
        guard strip.waitForExistence(timeout: 15) else {
            note("strip", "no strip\n\(app.debugDescription)")
            return nil
        }
        return strip
    }

    @MainActor
    private func newTabFrame(_ app: XCUIApplication) -> CGRect? {
        let chip = app.descendants(matching: .any)["tabs.strip.new"]
        return chip.exists ? chip.frame : nil
    }

    /// The screen, and where the strip, the current chip, New Tab and Tabs are.
    @MainActor
    private func capture(_ app: XCUIApplication, _ name: String) {
        let screenshot = app.screenshot()
        print("CMUX_FIT_SHOT \(name) t=\(String(format: "%.3f", Date().timeIntervalSince1970))")
        let a = XCTAttachment(screenshot: screenshot)
        a.name = "fit-\(name)"
        a.lifetime = .keepAlways
        add(a)
        let strip = app.descendants(matching: .any)["tabs.strip"]
        let active = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.' AND selected == true")).firstMatch
        let tabs = app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
        note("\(name)-frames", "strip \(strip.exists ? "\(strip.frame) \(strip.value as? String ?? "-")" : "-"); "
             + "current \(active.exists ? "\(active.frame)" : "-"); New Tab \(newTabFrame(app).map { "\($0)" } ?? "-"); "
             + "Tabs \(tabs.exists ? "\(tabs.frame)" : "-")")
    }

    @MainActor
    private func note(_ name: String, _ text: String) {
        print("CMUX_FIT \(name) \(text)")
        let a = XCTAttachment(string: text)
        a.name = "fit-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
