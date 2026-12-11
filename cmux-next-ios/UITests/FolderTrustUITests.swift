import XCTest

/// T45 fix-forward (Aziz: "Everything should be allowed by default"): a new agent workspace the
/// Mac refuses for its folder's trust (`-cmux-mobile-mock-trust-pending`: the mock Mac's acpmux has
/// no folder trusted yet) asks the Mac's "Trust this folder?" on the phone. It is started from the
/// New Workspace compose button (the panel's New Workspace starts the Mac's agent in a chat).
/// Trust Folder records it and the workspace's agent starts; Not Now makes nothing and says why.
/// In a home folder (`-cmux-mobile-mock-trust-home`) it asks "Start in this home folder?" first,
/// as the Mac's pane does. Frames: `uistate~~Folder Trust~~<id>~~<look>`.
final class FolderTrustUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase
    private static let group = "Folder Trust"
    /// The first line of the toast for a workspace that wasn't made.
    private static let refused = "Couldn't create a workspace"

    @MainActor
    private func launch(_ look: Look, home: Bool = false) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = look.device
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                "-cmux-mobile-mock-trust-pending", "-cmuxMobile.settings.appearance", look.rawValue,
                                // Every Mac's folders allowed up front (onboarding's "Access all folders on your
                                // Macs"), so the first-use "Can See Folders" note isn't the alert these tests read
                                // (MacFolderAccessUITests covers the note).
                                "-cmuxMobile.settings.macFolderAccess.allMacs", "YES"]
        if home { app.launchArguments.append("-cmux-mobile-mock-trust-home") }
        app.launchArguments += ZeroArm.arguments
        app.launch()
        _ = app.wait(for: .runningForeground, timeout: 20)
        C.pause(2)
        pickTeamIfAsked(app)
        return app
    }

    /// The compose button's panel, then its New Workspace: the Mac's agent in a chat. The pill is
    /// found as a button and tapped once the panel has settled: tapped while the panel still grows,
    /// the tap lands where the pill was a moment before, and a row of the panel moves in under it.
    @MainActor
    private static func startAgentWorkspace(_ app: XCUIApplication) -> String? {
        let primary = app.buttons.matching(identifier: "workspaces.new.primary").firstMatch
        return steps([
            { tap(app.buttons.matching(identifier: "workspaces.new").firstMatch, "New Workspace compose button") },
            { primary.waitForExistence(timeout: 5) ? nil : "the compose panel did not open" },
            { settled(primary) ? nil : "the compose panel did not settle" },
            { tap(primary, "the compose panel's New Workspace") },
        ])
    }

    /// `element` keeps one frame for 0.3 s (its open animation has ended), within 5 s.
    @MainActor
    private static func settled(_ element: XCUIElement) -> Bool {
        var last = element.frame
        var still = 0
        for _ in 0..<50 {
            pause(0.1)
            let now = element.frame
            still = now == last && now.height > 0 ? still + 1 : 0
            if still >= 3 { return true }
            last = now
        }
        return false
    }

    /// The question's alert and one of its buttons (by identifier, else by its words).
    @MainActor
    private static func alertButton(_ app: XCUIApplication, id: String, title: String) -> XCUIElement {
        app.alerts.firstMatch.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@", id, title)).firstMatch
    }

    /// The new workspace's agent chat is on screen.
    @MainActor
    private static func chatShown(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'agentChat.'")).firstMatch
    }

    /// Back on the workspace list with no new workspace: the compose button is there again and the
    /// list has no row for a workspace being made.
    @MainActor
    private static func nothingMade(_ app: XCUIApplication) -> String? {
        guard any(app, "workspaces.new").waitForExistence(timeout: 10) else { return "not back on the workspace list" }
        let pending = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'workspace.row.new-'")).firstMatch
        return pending.exists ? "a row for the refused workspace stayed" : nil
    }

    /// New Workspace asks "Trust this folder?"; Trust Folder starts the agent in its workspace.
    @MainActor
    func testTrustFolderStartsTheAgent() {
        for look in Look.allCases {
            let app = launch(look)
            XCTAssertNil(Self.startAgentWorkspace(app), "\(look)")
            let alert = app.alerts.firstMatch
            XCTAssertTrue(alert.waitForExistence(timeout: 10), "\(look): the trust question shows")
            XCTAssertTrue(alert.staticTexts["Trust this folder?"].exists, "\(look): its title")
            attachShot(group: Self.group, id: "question", look: look, miss: nil)
            let trust = Self.alertButton(app, id: "folderTrust.trust", title: "Trust Folder")
            XCTAssertTrue(trust.exists, "\(look): Trust Folder")
            XCTAssertTrue(Self.alertButton(app, id: "folderTrust.notNow", title: "Not Now").exists, "\(look): Not Now")
            trust.tap()
            XCTAssertTrue(alert.waitForNonExistence(timeout: 5), "\(look): the question goes")
            XCTAssertTrue(Self.chatShown(app).waitForExistence(timeout: 20), "\(look): the workspace's agent chat opens")
            XCTAssertFalse(C.label(app, contains: Self.refused).waitForExistence(timeout: 4), "\(look): no refusal")
            XCTAssertFalse(app.alerts.firstMatch.exists, "\(look): nothing else asks")
            C.pause(1)
            attachShot(group: Self.group, id: "started", look: look, miss: nil)
            app.terminate()
        }
    }

    /// Review of #75803 at fe8c383a: a new workspace in the Mac's home folder asks "Start in this
    /// home folder?" first (Use Home Folder, Don't Start), then "Trust this folder?" in a fresh
    /// alert; Trust Folder starts the agent. Before, the phone refused it with no question.
    @MainActor
    func testAHomeFolderAsksToStartThereFirst() {
        for look in Look.allCases {
            let app = launch(look, home: true)
            XCTAssertNil(Self.startAgentWorkspace(app), "\(look)")
            let homeTitle = app.alerts.staticTexts["Start in this home folder?"]
            XCTAssertTrue(homeTitle.waitForExistence(timeout: 10), "\(look): the home question first")
            XCTAssertTrue(app.alerts.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "/Users/aziz")).firstMatch.exists,
                          "\(look): it names the folder")
            XCTAssertFalse(Self.alertButton(app, id: "folderTrust.trust", title: "Trust Folder").exists, "\(look): no Trust Folder yet")
            XCTAssertTrue(Self.alertButton(app, id: "folderTrust.dontStart", title: "Don’t Start").exists, "\(look): Don't Start")
            attachShot(group: Self.group, id: "home-question", look: look, miss: nil)
            Self.alertButton(app, id: "folderTrust.useHome", title: "Use Home Folder").tap()
            let trustTitle = app.alerts.staticTexts["Trust this folder?"]
            XCTAssertTrue(trustTitle.waitForExistence(timeout: 10), "\(look): then the trust question")
            XCTAssertTrue(homeTitle.waitForNonExistence(timeout: 5), "\(look): the home question went")
            C.pause(0.6)
            attachShot(group: Self.group, id: "home-trust", look: look, miss: nil)
            Self.alertButton(app, id: "folderTrust.trust", title: "Trust Folder").tap()
            XCTAssertTrue(app.alerts.firstMatch.waitForNonExistence(timeout: 5), "\(look): the question goes")
            XCTAssertTrue(Self.chatShown(app).waitForExistence(timeout: 20), "\(look): the workspace's agent chat opens")
            XCTAssertFalse(C.label(app, contains: Self.refused).waitForExistence(timeout: 4), "\(look): no refusal")
            XCTAssertFalse(app.alerts.firstMatch.exists, "\(look): nothing else asks")
            C.pause(1)
            attachShot(group: Self.group, id: "home-started", look: look, miss: nil)
            app.terminate()
        }
    }

    /// Don't Start on the home question: no trust question, no workspace, and the toast says why.
    @MainActor
    func testDontStartMakesNothing() {
        let app = launch(.light, home: true)
        XCTAssertNil(Self.startAgentWorkspace(app))
        XCTAssertTrue(app.alerts.staticTexts["Start in this home folder?"].waitForExistence(timeout: 10), "the home question shows")
        Self.alertButton(app, id: "folderTrust.dontStart", title: "Don’t Start").tap()
        // The toast is up for 5 s from the answer: looked for (and its frame taken) first.
        let toast = C.label(app, contains: Self.refused)
        XCTAssertTrue(toast.waitForExistence(timeout: 6), "the toast says the workspace wasn't made")
        attachShot(group: Self.group, id: "home-dont-start", look: .light, miss: nil)
        XCTAssertFalse(app.alerts.firstMatch.exists, "no trust question after Don't Start")
        XCTAssertNil(Self.nothingMade(app))
    }

    /// Not Now: no workspace, and the toast says why.
    @MainActor
    func testNotNowMakesNothing() {
        let app = launch(.light)
        XCTAssertNil(Self.startAgentWorkspace(app))
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 10), "the trust question shows")
        Self.alertButton(app, id: "folderTrust.notNow", title: "Not Now").tap()
        let toast = C.label(app, contains: Self.refused)
        XCTAssertTrue(toast.waitForExistence(timeout: 6), "the toast says the workspace wasn't made")
        attachShot(group: Self.group, id: "not-now", look: .light, miss: nil)
        XCTAssertFalse(alert.exists, "the question went")
        XCTAssertNil(Self.nothingMade(app))
    }
}
