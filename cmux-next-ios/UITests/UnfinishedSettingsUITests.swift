import XCTest

/// Five more things hidden for v1 (Aziz, 2026-12-03), each behind one DEV switch that Release
/// ignores (UnfinishedFeature): Chief calls, WebRTC in the transport picker, Match Mac theme,
/// Settings' Long-Press Menus, and Screen Sharing in Settings. Mock data, light and dark.
///
/// - Hidden (every switch off, as Release always is): Settings lists no Chief Calls or Screen Sharing
///   row, Appearance no Match Mac theme and General no Long-Press Menus; their launch routes land on Settings; the
///   Transport page offers WireGuard and Tailscale only, and a saved WebRTC choice reads as
///   WireGuard; a Chief's info page has no Call.
/// - Switches on: every row, the WebRTC choice and the Call action are back.
///
/// Every launch names each switch: a launch argument is stored in the app's defaults.
final class UnfinishedSettingsUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    static let switches = ["chiefCalls", "webrtcTransport", "matchMacTheme", "longPressMenus", "screenSharing"]
    static let rows = ["settings.chiefCalls.row", "settings.matchMacTheme", "settings.longPressMenus", "settings.screenSharing"]

    @MainActor func testHiddenByDefaultLightAndDark() {
        for look in ["light", "dark"] {
            let app = launch(look, on: false, tab: "settings")
            XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 30), "\(look): shell\n\(app.debugDescription)")
            pause(1.5)
            var seen = walkSettings(app, "hidden-\(look)")
            app.terminate()
            seen.formUnion(pageRows(look, on: false))
            XCTAssertTrue(seen.isEmpty, "\(look): Settings lists none of the hidden rows (saw \(seen))")

            for page in ["chiefCalls", "longPressMenus", "screenSharing"] {
                let deep = launch(look, on: false, tab: "settings", extra: ["-cmux-mobile-settings-page", page])
                XCTAssertTrue(deep.tabBars.firstMatch.waitForExistence(timeout: 30))
                pause(1.5)
                for title in ["Chief Calls", "Long-Press Menus", "Screen Sharing"] {
                    XCTAssertFalse(deep.navigationBars[title].exists, "\(look): the \(page) route opens no \(title) page")
                }
                attach(deep, "hidden-\(look)-route-\(page)")
                deep.terminate()
            }

            // A WebRTC choice saved before v1: the picker has no WebRTC and WireGuard is chosen.
            let transport = launch(look, on: false, tab: "settings",
                                   extra: ["-cmux-mobile-settings-page", "transport", "-cmuxMobile.settings.transport", "webrtc"])
            let wireguard = transport.buttons["settings.transport.wireguard"]
            XCTAssertTrue(wireguard.waitForExistence(timeout: 30), "\(look): Transport page\n\(transport.debugDescription)")
            pause(1)
            attach(transport, "hidden-\(look)-transport")
            XCTAssertFalse(transport.buttons["settings.transport.webrtc"].exists, "\(look): no WebRTC choice")
            XCTAssertTrue(wireguard.isSelected, "\(look): a saved WebRTC choice reads as WireGuard")
            transport.terminate()

            // A Chief's info page: Message and Stop, no Call.
            let chief = launch(look, on: false, tab: "chief", extra: ["-cmux-mobile-demo", "call-scope"])
            XCTAssertTrue(chief.buttons["chief.settings.message"].firstMatch.waitForExistence(timeout: 30)
                          || chief.buttons["chief.settings.stop"].firstMatch.waitForExistence(timeout: 5),
                          "\(look): the Chief's info page\n\(chief.debugDescription)")
            pause(1)
            attach(chief, "hidden-\(look)-chief-info")
            XCTAssertFalse(chief.buttons["chief.settings.call"].exists, "\(look): the Chief's info page has no Call")
            chief.terminate()
        }
    }

    @MainActor func testSwitchesOnShowEveryOneLightAndDark() {
        for look in ["light", "dark"] {
            let app = launch(look, on: true, tab: "settings")
            XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 30), "\(look): shell")
            pause(1.5)
            var seen = walkSettings(app, "on-\(look)")
            app.terminate()
            seen.formUnion(pageRows(look, on: true))
            // Screen Sharing's row needs a signed-in account's service; mock data has none.
            for row in Self.rows where row != "settings.screenSharing" {
                XCTAssertTrue(seen.contains(row), "\(look): with its switch on, Settings lists \(row) (saw \(seen))")
            }

            let transport = launch(look, on: true, tab: "settings", extra: ["-cmux-mobile-settings-page", "transport"])
            XCTAssertTrue(transport.buttons["settings.transport.webrtc"].waitForExistence(timeout: 30), "\(look): WebRTC listed")
            pause(1)
            attach(transport, "on-\(look)-transport")
            transport.terminate()

            let chief = launch(look, on: true, tab: "chief", extra: ["-cmux-mobile-demo", "call-scope"])
            XCTAssertTrue(chief.buttons["chief.settings.call"].firstMatch.waitForExistence(timeout: 30), "\(look): Call is back")
            pause(1)
            attach(chief, "on-\(look)-chief-info")
            chief.terminate()
        }
    }

    // MARK: Helpers

    /// Scrolls the Settings root top to bottom with a shot per screen; answers the hidden rows seen there.
    @MainActor private func walkSettings(_ app: XCUIApplication, _ name: String) -> Set<String> {
        var seen = Set<String>()
        for step in 0..<7 {
            for row in Self.rows where app.descendants(matching: .any)[row].firstMatch.exists { seen.insert(row) }
            attach(app, "\(name)-settings-\(step)")
            app.swipeUp()
            pause(0.5)
        }
        return seen
    }

    /// The hidden rows on the pages the root's rows push: Match Mac theme on Appearance, Long-Press Menus on General.
    @MainActor private func pageRows(_ look: String, on: Bool) -> Set<String> {
        var seen = Set<String>()
        for (page, title) in [("appearance", "Appearance"), ("general", "General")] {
            let app = launch(look, on: on, tab: "settings", extra: ["-cmux-mobile-settings-page", page])
            XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 30), "\(look): \(title) page\n\(app.debugDescription)")
            pause(1.5)
            for row in Self.rows where app.descendants(matching: .any)[row].firstMatch.exists { seen.insert(row) }
            attach(app, "\(on ? "on" : "hidden")-\(look)-\(page)")
            app.terminate()
        }
        return seen
    }

    @MainActor private func launch(_ look: String, on: Bool, tab: String, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                "-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", tab,
                                "-cmuxMobile.settings.appearance", look,
                                "-cmuxMobile.settings.transport", "wireguard"]
        app.launchArguments += Self.switches.flatMap { ["-devswitch.features.\($0)", on ? "on" : "off"] }
        app.launchArguments += extra
        app.launch()
        app.passFirstRunSetup()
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
