import XCTest

/// Workspaces while cmux on a Mac is still starting (the cold Mac app, T16).
///
/// Aziz, 2026-12-04: "if the GUI on mac is cold, the iOS app should be able to warm it up and make it work."
/// A Mac whose cmux was launched at login with no window, or that just rebooted, restores its workspaces
/// before its daemon answers. The phone showed that Mac offline for the whole restore, then "the Mac didn't
/// send its workspaces" with Retry at 10 s. Now the Mac's host says cmux is starting and the phone says so:
/// "Starting cmux on <Mac>…", then "Restoring workspaces on <Mac>…", and waits.
///
/// Each case launches the mock account with one scene (`-cmux-mobile-demo retry-mac-starting…`,
/// `DemoDriver+MacStarting.swift`) and attaches a named screenshot (`mac-starting-<case>-<look>`):
/// - `empty`: nothing kept for the Mac: the placeholder rows say "Starting cmux on …";
/// - `restoring`: the same a step later: "Restoring workspaces on …";
/// - `cached`: the rows this phone kept, under "Restoring workspaces on …" in the subtitle;
/// - `ready`: the Mac answers: the note goes and its rows show.
///
///     cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh --ref SHA \
///       --arg test --arg ui=MacStartingUITests --arg video --artifact artifacts/ios-sim/evidence.zip
final class MacStartingUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor func testStartingLight() { says("retry-mac-starting", "Starting cmux on", "empty", "light") }
    @MainActor func testStartingDark() { says("retry-mac-starting", "Starting cmux on", "empty", "dark") }
    @MainActor func testRestoringLight() { says("retry-mac-starting-restoring", "Restoring workspaces on", "restoring", "light") }
    @MainActor func testRestoringDark() { says("retry-mac-starting-restoring", "Restoring workspaces on", "restoring", "dark") }
    @MainActor func testCachedLight() { says("retry-mac-starting-cached", "Restoring workspaces on", "cached", "light") }
    @MainActor func testCachedDark() { says("retry-mac-starting-cached", "Restoring workspaces on", "cached", "dark") }

    /// The Mac answers: the note goes, and nothing says the Mac failed or is offline.
    @MainActor func testTheNoteGoesWhenTheMacAnswers() {
        let app = launch("light", "retry-mac-starting-ready")
        defer { app.terminate() }
        XCTAssertTrue(text(app, "Starting cmux on").waitForExistence(timeout: 15), "the Mac never said it was starting\n\(app.debugDescription)")
        attach(app.screenshot(), "mac-starting-ready-before-light")
        let gone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: text(app, "Starting cmux on"))
        wait(for: [gone], timeout: 15)
        attach(app.screenshot(), "mac-starting-ready-after-light")
        XCTAssertFalse(text(app, "didn't send its workspaces").exists, "the list said the Mac failed")
    }

    @MainActor
    private func says(_ demo: String, _ words: String, _ name: String, _ look: String) {
        let app = launch(look, demo)
        defer { app.terminate() }
        let note = text(app, words)
        XCTAssertTrue(note.waitForExistence(timeout: 15), "\(name): \"\(words) …\" never showed\n\(app.debugDescription)")
        XCTAssertFalse(text(app, "didn't send its workspaces").exists, "\(name): the list said the Mac failed")
        attach(app.screenshot(), "mac-starting-\(name)-\(look)")
    }

    @MainActor
    private func text(_ app: XCUIApplication, _ prefix: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@ OR label CONTAINS %@", prefix, prefix)).firstMatch
    }

    @MainActor
    private func launch(_ look: String, _ demo: String) -> XCUIApplication {
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore", "-cmux-mobile-tab", "workspaces",
                                "-cmuxMobile.settings.appearance", look,
                                "-AppleInterfaceStyle", look == "dark" ? "Dark" : "Light",
                                "-cmux-mobile-demo", demo]
        app.launch()
        return app
    }

    @MainActor
    private func attach(_ shot: XCUIScreenshot, _ name: String) {
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
