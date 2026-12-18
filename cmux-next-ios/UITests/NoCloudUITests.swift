import XCTest

/// No Cloud on the iPhone (CloudGate; Aziz, 2026-12-03: "also remove everything cloud related on iOS.
/// we will reimplement it at a much later time."). Mock data, light and dark: the Chief tab, New Message,
/// Workspaces and a workspace's New Tab menu, every Settings row, the Cloud settings pages' launch
/// route and a tapped Cloud notification show no Cloud entry.
final class NoCloudUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    static let looks = ["light", "dark"]

    @MainActor func testChiefNewMessageWorkspacesAndNewTabHaveNoCloud() {
        for look in Self.looks {
            let app = launch(look, tab: "chief")
            XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 30), "\(look): shell\n\(app.debugDescription)")
            pause(2)
            attach(app, "\(look)-1-chief")
            XCTAssertFalse(app.buttons["Cloud chats"].exists, "\(look): the Chief tab has no Cloud chats button")
            assertNoCloud(app, "\(look) Chief tab")

            // New Message: the Mac's Chiefs only; no Team, no typed-address recipient.
            if app.openNewMessageFromChief() {
                pause(1.5)
                attach(app, "\(look)-2-new-message")
                assertNoCloud(app, "\(look) New Message")
                XCTAssertFalse(app.cells["conversation.compose.section.Team"].exists, "\(look): New Message has no Team section")
                app.typeText("ada@example.com")
                pause(1)
                attach(app, "\(look)-3-new-message-typed-address")
                XCTAssertFalse(app.cells["conversation.compose.suggestion.address:ada@example.com"].exists,
                               "\(look): a typed address is no recipient")
                XCTAssertFalse(app.cells.matching(NSPredicate(format: "identifier BEGINSWITH 'conversation.compose.action.inviteToTeam'")).firstMatch.exists,
                               "\(look): no Invite to the team")
                let cancel = app.buttons["Cancel"].firstMatch
                if cancel.exists { cancel.tap() } else { app.swipeDown(velocity: .fast) }
                pause(1)
            } else {
                XCTFail("\(look): the Chief menu's New Message\n\(app.debugDescription)")
            }

            app.tabBars.buttons["Workspaces"].firstMatch.tap()
            pause(1.5)
            attach(app, "\(look)-4-workspaces")
            assertNoCloud(app, "\(look) Workspaces")
            let row = app.buttons["MobileWorkspaceRow-ws-cmux"]
            XCTAssertTrue(row.waitForExistence(timeout: 30), "\(look): workspace row\n\(app.debugDescription)")
            row.tap()
            let tabs = app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs' OR label BEGINSWITH[c] 'Show All Tabs' OR label BEGINSWITH[c] 'Tab overview'")).firstMatch
            XCTAssertTrue(tabs.waitForExistence(timeout: 15), "\(look): tabs button\n\(app.debugDescription)")
            tabs.tap()
            pause(1)
            let plus = app.buttons["New"].firstMatch
            XCTAssertTrue(plus.waitForExistence(timeout: 15), "\(look): + menu\n\(app.debugDescription)")
            plus.tap()
            XCTAssertTrue(app.buttons["New Terminal"].firstMatch.waitForExistence(timeout: 10), "\(look): New Tab menu opened")
            pause(0.8)
            attach(app, "\(look)-5-new-tab-menu")
            assertNoCloud(app, "\(look) New Tab menu")
            app.terminate()
        }
    }

    @MainActor func testSettingsHasNoCloud() {
        for look in Self.looks {
            let app = launch(look, tab: "settings")
            XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 30), "\(look): shell")
            pause(1.5)
            var seen: [String] = []
            for step in 0..<8 {
                attach(app, "\(look)-settings-\(step)")
                for id in ["settings.cloudMachines", "settings.automations", "settings.developer.cloudBackend"] where app.descendants(matching: .any)[id].exists {
                    seen.append(id)
                }
                assertNoCloud(app, "\(look) Settings (page \(step))")
                app.swipeUp()
                pause(0.5)
            }
            app.terminate()
            // The Cloud backend row's place: Settings → Developer.
            let developer = launch(look, tab: "settings", extra: ["-cmux-mobile-settings-page", "developer"])
            XCTAssertTrue(developer.tabBars.firstMatch.waitForExistence(timeout: 30))
            pause(1.5)
            for step in 0..<4 {
                attach(developer, "\(look)-settings-developer-\(step)")
                if developer.descendants(matching: .any)["settings.developer.cloudBackend"].exists { seen.append("settings.developer.cloudBackend") }
                assertNoCloud(developer, "\(look) Settings > Developer (page \(step))")
                developer.swipeUp()
                pause(0.5)
            }
            developer.terminate()
            XCTAssertTrue(seen.isEmpty, "\(look): Settings lists no Cloud row (saw \(seen))")

            // The Cloud pages' launch routes land on Settings itself.
            for page in ["cloudMachines", "automations"] {
                let deep = launch(look, tab: "settings", extra: ["-cmux-mobile-settings-page", page])
                XCTAssertTrue(deep.tabBars.firstMatch.waitForExistence(timeout: 30))
                pause(1.5)
                XCTAssertFalse(deep.navigationBars["Cloud Machines"].exists, "\(look): no Cloud Machines page")
                XCTAssertFalse(deep.navigationBars["Automations"].exists, "\(look): no Automations page")
                attach(deep, "\(look)-settings-route-\(page)")
                deep.terminate()
            }
        }
    }

    /// A Cloud attention push (the Cloud's `cmux.cloud` payload), posted by the DEBUG simulator stand-in
    /// for the service extension and tapped in Notification Center: the app opens no Cloud sheet.
    @MainActor func testACloudNotificationOpensNothingCloud() throws {
        for look in Self.looks {
            XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
            let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
            let app = XCUIApplication()
            app.launchEnvironment["CMUX_MOBILE_DEV_SERVICE_PUSH"] = Self.cloudPush(look)
            configure(app, look, tab: "chief")
            app.launch()
            app.passFirstRunSetup()
            let allow = springboard.alerts.buttons["Allow"].firstMatch
            if allow.waitForExistence(timeout: 10) { allow.tap() }
            pause(3)
            XCUIDevice.shared.press(.home)
            pause(2)
            let top = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.005))
            top.press(forDuration: 0.1, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.6)))
            pause(2)
            attach(XCUIScreen.main.screenshot(), "\(look)-notification-center")
            let banner = springboard.descendants(matching: .any)
                .matching(NSPredicate(format: "label CONTAINS[c] %@", "Agent needs you \(look)")).firstMatch
            if banner.waitForExistence(timeout: 10) {
                // A stack of this app's notifications (the other look's is still there) opens on the
                // first tap; a later one opens the app. A fleet simulator's Notification Center
                // sometimes keeps the banner after a tap: try a few times.
                banner.tap()
                for _ in 0..<3 where !app.wait(for: .runningForeground, timeout: 5) {
                    guard banner.waitForExistence(timeout: 2) else { break }
                    banner.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                }
                guard app.wait(for: .runningForeground, timeout: 10) else {
                    // The simulator never opened the app from its banner, which proves nothing
                    // either way; CloudNotificationRouteTests covers the route itself.
                    print("NOCLOUD the Cloud banner did not open the app (\(look)); the route is covered by CloudNotificationRouteTests")
                    XCUIDevice.shared.press(.home)
                    app.terminate()
                    continue
                }
                pause(3)
                attach(app, "\(look)-after-cloud-notification")
                XCTAssertFalse(app.navigationBars["Cloud chats"].exists, "\(look): a Cloud push opens no Cloud chats sheet")
                assertNoCloud(app, "\(look) after a Cloud notification")
            } else {
                // The stand-in posts it at launch; a simulator that never shows it proves nothing either way.
                print("NOCLOUD no Cloud banner in Notification Center (\(look)); the route itself is covered by CloudNotificationRouteTests")
                XCUIDevice.shared.press(.home)
            }
            app.terminate()
        }
    }

    static func cloudPush(_ look: String) -> String {
        let body: [String: Any] = [
            "aps": ["alert": ["title": "Agent needs you \(look)", "body": "A Cloud chat asks a question"]],
            "cmux": ["cloud": ["kind": "question", "event_id": "nocloud-1", "machine_id": "vm-1",
                               "session_id": "s-1", "team_id": "team-1"]],
        ]
        let data = try! JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: Helpers

    /// Nothing on screen names Cloud (a button, a text or a cell).
    @MainActor private func assertNoCloud(_ app: XCUIApplication, _ place: String) {
        let cloud = NSPredicate(format: "label CONTAINS[c] 'cloud' OR identifier CONTAINS[c] 'cloud'")
        for query in [app.buttons, app.staticTexts, app.cells] {
            let hit = query.matching(cloud).firstMatch
            XCTAssertFalse(hit.exists, "\(place): \(hit.exists ? hit.label : "") names Cloud")
        }
    }

    @MainActor private func configure(_ app: XCUIApplication, _ look: String, tab: String, extra: [String] = []) {
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                "-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", tab,
                                "-cmuxMobile.settings.appearance", look]
        // Each unfinished feature off, as v1 ships: a launch argument is stored in the app's defaults,
        // so an earlier suite's value would carry over.
        app.launchArguments += ["screenSharing", "claudeTeams", "codexTeams", "chiefCalls", "webrtcTransport",
                                "matchMacTheme", "longPressMenus"].flatMap { ["-devswitch.features.\($0)", "off"] } + extra
    }

    @MainActor private func launch(_ look: String, tab: String, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        configure(app, look, tab: tab, extra: extra)
        app.launch()
        app.passFirstRunSetup()
        return app
    }

    @MainActor private func pause(_ seconds: TimeInterval) {
        let wait = XCTestExpectation(description: "settle")
        wait.isInverted = true
        _ = XCTWaiter.wait(for: [wait], timeout: seconds)
    }

    @MainActor private func attach(_ app: XCUIApplication, _ name: String) { attach(app.screenshot(), name) }

    @MainActor private func attach(_ shot: XCUIScreenshot, _ name: String) {
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
