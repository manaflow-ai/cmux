import XCTest

/// Starting cmux on an offline Mac from the phone (PROTOCOL.md and SECURITY.md "Starting cmux from a phone",
/// Mac setting Let Your Phone Start cmux, `mobile.startFromPhone`, off by default).
///
/// Aziz, 2026-12-04: "if the GUI on mac is cold, the iOS app should be able to warm it up and make it work".
/// Before this, a Mac whose cmux was quit only said "Your Macs are offline. Open cmux on a Mac…": the phone had
/// no way to start it. Now, when that Mac's standby helper is connected, Workspaces offers Start cmux; a tap shows
/// "Starting cmux on {Mac}…" until the Mac comes online, or says why it did not start. Start cmux shows again only
/// where asking again can help (too many starts, no answer, cmux slow to open), never as a bare "Try Again". A Mac
/// with no helper (the setting off, or the Mac asleep) shows the plain offline state, with no button.
///
/// Mock mode (`-cmux-mobile-mock-macs-offline YES`, `-cmux-mobile-mock-mac-standby starts|refuses|busy`): the Mac
/// Studio's helper is connected, and a start brings it online after 4 s, is refused (not paired), or is refused
/// for too many starts. Each case attaches named screenshots (`start-mac-<case>-<step>-<look>`).
///
///     cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh --ref SHA --pool aziz \
///       --arg test --arg ui=StartMacFromPhoneUITests --arg video --artifact artifacts/ios-sim/evidence.zip
final class StartMacFromPhoneUITests: XCTestCase {
    static let mac = "Aziz's Mac Studio"

    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor func testStartFromTheEmptyPageLight() { startFromEmptyPage("light") }
    @MainActor func testStartFromTheEmptyPageDark() { startFromEmptyPage("dark") }
    @MainActor func testStartUnderKeptRowsLight() { startUnderKeptRows("light") }
    @MainActor func testStartUnderKeptRowsDark() { startUnderKeptRows("dark") }
    @MainActor func testARefusedStartSaysSoLight() { refused("light") }
    @MainActor func testARefusedStartSaysSoDark() { refused("dark") }
    @MainActor func testTooManyStartsOffersStartAgainLight() { busy("light") }
    @MainActor func testTooManyStartsOffersStartAgainDark() { busy("dark") }
    @MainActor func testNoHelperNoButton() { noHelper("light") }

    // MARK: Cases

    /// Nothing kept, every Mac offline: the page says cmux isn't open on the Mac Studio, Start cmux starts it.
    @MainActor
    private func startFromEmptyPage(_ look: String) {
        let name = "start-mac-empty"
        let app = launch(look, ["-cmux-mobile-mock-no-workspaces", "YES", "-cmux-mobile-mock-mac-standby", "starts"])
        defer { app.terminate() }
        let title = text(app, "cmux isn't open on \(Self.mac)")
        guard title.waitForExistence(timeout: 30) else { return missing(app, "\(name)-available-\(look)") }
        let start = app.buttons["Start cmux"]
        XCTAssertTrue(start.waitForExistence(timeout: 5), "\(name): Start cmux\n\(app.debugDescription)")
        settle(1)
        attach(app.screenshot(), "\(name)-available-\(look)")
        start.tap()
        let starting = text(app, "Starting cmux on \(Self.mac)…")
        XCTAssertTrue(starting.waitForExistence(timeout: 5), "\(name): Starting…\n\(app.debugDescription)")
        attach(app.screenshot(), "\(name)-starting-\(look)")
        // The Mac comes online: the offline page goes.
        XCTAssertTrue(starting.waitForNonExistence(timeout: 15), "\(name): still starting\n\(app.debugDescription)")
        XCTAssertFalse(title.exists, "\(name): still says cmux isn't open")
        settle(1)
        attach(app.screenshot(), "\(name)-online-\(look)")
    }

    /// Rows kept, every Mac offline: "Your Macs are offline" over the rows with Start cmux on the Mac Studio under it.
    @MainActor
    private func startUnderKeptRows(_ look: String) {
        let name = "start-mac-rows"
        let app = launch(look, ["-cmux-mobile-mock-mac-standby", "starts"])
        defer { app.terminate() }
        let start = app.buttons["workspaces.asleep.start"]
        guard start.waitForExistence(timeout: 30) else { return missing(app, "\(name)-available-\(look)") }
        XCTAssertEqual(start.label, "Start cmux on \(Self.mac)")
        let note = app.descendants(matching: .any).matching(identifier: "workspaces.asleep.note").firstMatch
        XCTAssertTrue(note.exists)
        XCTAssertLessThan(note.frame.maxY, start.frame.minY + 1, "\(name): the button sits under the note")
        settle(1)
        attach(app.screenshot(), "\(name)-available-\(look)")
        start.tap()
        let starting = app.descendants(matching: .any).matching(identifier: "workspaces.asleep.starting").firstMatch
        XCTAssertTrue(starting.waitForExistence(timeout: 5), "\(name): Starting…\n\(app.debugDescription)")
        attach(app.screenshot(), "\(name)-starting-\(look)")
        // A Mac online: the "every Mac offline" note goes with its button.
        XCTAssertTrue(note.waitForNonExistence(timeout: 15), "\(name): still offline\n\(app.debugDescription)")
        settle(1)
        attach(app.screenshot(), "\(name)-online-\(look)")
    }

    @MainActor
    private func refused(_ look: String) {
        let name = "start-mac-refused"
        let app = launch(look, ["-cmux-mobile-mock-no-workspaces", "YES", "-cmux-mobile-mock-mac-standby", "refuses"])
        defer { app.terminate() }
        let start = app.buttons["Start cmux"]
        guard start.waitForExistence(timeout: 30) else { return missing(app, "\(name)-\(look)") }
        start.tap()
        let failed = text(app, "cmux didn't start on \(Self.mac)")
        XCTAssertTrue(failed.waitForExistence(timeout: 10), "\(name): the refusal\n\(app.debugDescription)")
        XCTAssertTrue(text(app, "\(Self.mac) doesn't allow this phone to start cmux. Open cmux on the Mac and pair again.").exists)
        // Asking again gets the same refusal: no button, the line says what to do on the Mac.
        XCTAssertFalse(app.buttons["Start cmux"].exists, "\(name): a button that cannot help\n\(app.debugDescription)")
        XCTAssertFalse(app.buttons["Try Again"].exists, "\(name): a bare Try Again")
        settle(1)
        attach(app.screenshot(), "\(name)-\(look)")
    }

    /// Refused for too many starts: the line says to wait, and Start cmux is offered again (a real start, the
    /// person's call: it opens cmux on the Mac).
    @MainActor
    private func busy(_ look: String) {
        let name = "start-mac-busy"
        let app = launch(look, ["-cmux-mobile-mock-no-workspaces", "YES", "-cmux-mobile-mock-mac-standby", "busy"])
        defer { app.terminate() }
        let start = app.buttons["Start cmux"]
        guard start.waitForExistence(timeout: 30) else { return missing(app, "\(name)-\(look)") }
        start.tap()
        let failed = text(app, "cmux didn't start on \(Self.mac)")
        XCTAssertTrue(failed.waitForExistence(timeout: 10), "\(name): the refusal\n\(app.debugDescription)")
        XCTAssertTrue(text(app, "\(Self.mac) was asked to start cmux too often. Wait a minute before you start it again.").exists)
        XCTAssertTrue(app.buttons["Start cmux"].exists, "\(name): Start cmux again\n\(app.debugDescription)")
        XCTAssertFalse(app.buttons["Try Again"].exists, "\(name): a bare Try Again")
        settle(1)
        attach(app.screenshot(), "\(name)-\(look)")
    }

    /// The setting off (or the Mac asleep): no helper, so the plain offline state and no button.
    @MainActor
    private func noHelper(_ look: String) {
        let name = "start-mac-no-helper"
        let app = launch(look, ["-cmux-mobile-mock-no-workspaces", "YES"])
        defer { app.terminate() }
        let offline = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "Your Macs are offline")).firstMatch
        guard offline.waitForExistence(timeout: 30) else { return missing(app, "\(name)-\(look)") }
        settle(1)
        attach(app.screenshot(), "\(name)-\(look)")
        XCTAssertFalse(app.buttons["Start cmux"].exists, "\(name): a Start button with no helper\n\(app.debugDescription)")
        XCTAssertFalse(app.buttons["workspaces.asleep.start"].exists)
    }

    // MARK: Helpers

    @MainActor
    private func launch(_ look: String, _ args: [String]) -> XCUIApplication {
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore", "-cmux-mobile-tab", "workspaces",
                                "-cmuxMobile.settings.appearance", look, "-AppleInterfaceStyle", look == "dark" ? "Dark" : "Light",
                                "-cmux-mobile-mock-macs-offline", "YES"] + args
        app.launchArguments += ZeroArm.arguments
        app.launch()
        return app
    }

    @MainActor
    private func text(_ app: XCUIApplication, _ label: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", label)).firstMatch
    }

    @MainActor
    private func missing(_ app: XCUIApplication, _ name: String) {
        attach(app.screenshot(), "\(name)-missing")
        XCTFail("\(name): never showed\n\(app.debugDescription)")
    }

    private func settle(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "settle")], timeout: seconds)
    }

    @MainActor
    private func attach(_ shot: XCUIScreenshot, _ name: String) {
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
