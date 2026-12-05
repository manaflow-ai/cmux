import XCTest

/// The phone says exactly why a Mac is offline when the Mac said (PROTOCOL.md "Why a Mac is
/// offline"; Aziz, 2026-12-04, the cold Mac app work: "take all measures for the cold mac app
/// scenario"). Before, every reason read the same "Your Macs are offline" / "… is offline".
///
/// Each case launches the mock account through a DemoDriver scene (`-cmux-mobile-demo
/// offline-reason-*`, DemoDriver+OfflineReasons.swift) and saves a named screenshot
/// (`offline-reason-<scene>-<look>`):
/// - Workspaces with the team's one Mac ("Mac Studio") offline for each reason, its kept rows under
///   the Mac's own note, and the fold line's reason; `asleep-online` is the Mac listed online with
///   `sleep` (its socket half open while it sleeps), which reads as asleep;
/// - Workspaces with nothing kept (the page's empty state in the Mac's words);
/// - two Macs offline for two reasons: "Your Macs are offline", each line its own reason;
/// - Home for the Mac, nothing kept; Settings → Devices with one Mac per reason.
///
///     scripts/ci/ios-sim-run --ref SHA --arg test --arg ui=MacOfflineReasonsUITests --arg video
final class MacOfflineReasonsUITests: XCTestCase {
    /// Scene word, the note's title, its message, and the fold line's words.
    static let reasons: [(word: String, title: String, message: String, line: String)] = [
        ("quit", "cmux isn't open on Mac Studio", "Open cmux on Mac Studio to use it from here.", "cmux isn't open"),
        ("sleep", "Mac Studio is asleep", "Wake it to use it.", "Asleep"),
        ("connections-off", "iPhone connections are off on Mac Studio",
         "Turn on Settings > Mobile > Allow iPhone Connections on Mac Studio.", "iPhone connections off"),
        ("signed-out", "Mac Studio is signed out of cmux", "Sign in on Mac Studio.", "Signed out"),
        ("asleep-online", "Mac Studio is asleep", "Wake it to use it.", "Asleep"),
    ]

    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor func testEachReasonOnWorkspacesLight() { workspaces("light") }
    @MainActor func testEachReasonOnWorkspacesDark() { workspaces("dark") }
    @MainActor func testEachReasonWithNothingKeptLight() { nothingKept("light") }
    @MainActor func testSeveralMacsKeepTheGenericNoteLight() { several("light") }
    @MainActor func testSeveralMacsKeepTheGenericNoteDark() { several("dark") }
    @MainActor func testEachReasonOnHomeLight() { home("light") }
    @MainActor func testDevicesSayEachReasonLight() { devices("light") }
    @MainActor func testDevicesSayEachReasonDark() { devices("dark") }

    // MARK: Cases

    @MainActor
    private func workspaces(_ look: String) {
        for reason in Self.reasons {
            let name = "offline-reason-\(reason.word)-\(look)"
            let app = launch(look, "offline-reason-\(reason.word)")
            if expect(app, saying: reason.title, name) {
                expect(app, saying: reason.message, name)
                // The Mac's line says why, and its rows stay open under the note.
                expect(app, saying: "Mac Studio · \(reason.line) · Last seen 5m ago", name)
                XCTAssertTrue(app.buttons.matching(identifier: "workspace.row.ws-cmux").firstMatch.waitForExistence(timeout: 5),
                              "\(name): the Mac's kept rows are open\n\(app.debugDescription)")
                expectNoGenericNote(app, name)
                settle(1)
                attach(app.screenshot(), name)
            }
            app.terminate()
        }
    }

    @MainActor
    private func nothingKept(_ look: String) {
        for reason in Self.reasons where reason.word != "asleep-online" {
            let name = "offline-reason-\(reason.word)-empty-\(look)"
            let app = launch(look, "offline-reason-\(reason.word)", ["-cmux-mobile-mock-no-workspaces", "YES"])
            if expect(app, saying: reason.title, name) {
                // The page's empty state also says when the Mac was last seen.
                expect(app, saying: "Last seen 5m ago. \(reason.message)", name)
                expectNoGenericNote(app, name)
                settle(1)
                attach(app.screenshot(), name)
            }
            app.terminate()
        }
    }

    @MainActor
    private func several(_ look: String) {
        let name = "offline-reason-several-\(look)"
        let app = launch(look, "offline-reason-several")
        defer { app.terminate() }
        guard expect(app, saying: "Your Macs are offline", name) else { return }
        expect(app, saying: "Mac Studio · cmux isn't open · Last seen 5m ago", name)
        expect(app, saying: "MacBook Pro · Asleep · Last seen 2h ago", name)
        settle(1)
        attach(app.screenshot(), name)
    }

    @MainActor
    private func home(_ look: String) {
        for reason in Self.reasons {
            let name = "offline-reason-home-\(reason.word)-\(look)"
            let app = launch(look, "offline-reason-home-\(reason.word)", tab: "home")
            if expect(app, saying: reason.title, name) {
                expect(app, saying: reason.message, name)
                settle(1)
                attach(app.screenshot(), name)
            }
            app.terminate()
        }
    }

    @MainActor
    private func devices(_ look: String) {
        let name = "offline-reason-devices-\(look)"
        let app = launch(look, "offline-reason-devices", tab: "settings")
        defer { app.terminate() }
        let rows = [
            "cmux isn't open · Last seen 5m ago", "Asleep · Last seen 2h ago", "iPhone connections off · Last seen 30m ago",
            "Signed out · Last seen", "Last seen 3h ago",
        ]
        guard expect(app, saying: rows[0], name) else { return }
        for row in rows.dropFirst() { expect(app, saying: row, name) }
        settle(1)
        attach(app.screenshot(), name)
    }

    // MARK: Helpers

    @MainActor
    private func launch(_ look: String, _ demo: String, _ args: [String] = [], tab: String = "workspaces") -> XCUIApplication {
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore", "-cmux-mobile-tab", tab,
                                "-cmuxMobile.settings.appearance", look,
                                "-AppleInterfaceStyle", look == "dark" ? "Dark" : "Light",
                                "-cmux-mobile-demo", demo] + args
        app.launch()
        return app
    }

    /// Something on screen says `text` (an element whose label contains it: a combined note or a
    /// row says its parts together).
    @discardableResult @MainActor
    private func expect(_ app: XCUIApplication, saying text: String, _ name: String) -> Bool {
        let element = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
        if element.waitForExistence(timeout: 30) { return true }
        attach(app.screenshot(), "\(name)-missing")
        XCTFail("\(name): nothing says \"\(text)\"\n\(app.debugDescription)")
        return false
    }

    /// One Mac that said why never reads as the generic "Your Macs are offline".
    @MainActor
    private func expectNoGenericNote(_ app: XCUIApplication, _ name: String) {
        let generic = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Your Macs are offline")).firstMatch
        XCTAssertFalse(generic.exists, "\(name): says \"Your Macs are offline\" for one Mac that said why\n\(app.debugDescription)")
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
