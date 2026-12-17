import XCTest

/// A German phone reads the app in German: the strings that stayed English on every translated phone
/// (2026-12-16: Workspaces' sections and agent lines, the New Workspace panel, the Teams drawer's Macs,
/// the Settings root, Chief's chat). Each screen saves a frame, the evidence for those fixes.
final class GermanLocaleUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor
    private func launch(tab: String) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-AppleLanguages", "(de)", "-AppleLocale", "de_DE", "-cmuxMobile.setupComplete", "YES",
                                "-cmux-mobile-tab", tab, "-cmux-mobile-no-restore"]
        app.launch()
        return app
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func text(_ app: XCUIApplication, beginningWith prefix: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
    }

    @MainActor
    func testWorkspacesListAndNewWorkspacePanel() {
        let app = launch(tab: "workspaces")
        XCTAssertTrue(app.buttons["workspace.row.ws-cmux"].waitForExistence(timeout: 30), "workspace list\n\(app.debugDescription)")
        attach(app, "de-1-workspaces")
        XCTAssertTrue(text(app, beginningWith: "Braucht dich").exists, "the Needs You section in German\n\(app.debugDescription)")
        XCTAssertTrue(text(app, beginningWith: "Claude wartet").exists, "an agent's waiting line in German\n\(app.debugDescription)")
        XCTAssertFalse(text(app, beginningWith: "Needs You").exists, "the English section title is gone")

        app.descendants(matching: .any)["workspaces.new"].firstMatch.tap()
        let terminal = app.descendants(matching: .any)["workspaces.newTerminal"].firstMatch
        XCTAssertTrue(terminal.waitForExistence(timeout: 5), "the panel opens\n\(app.debugDescription)")
        attach(app, "de-2-new-workspace-panel")
        XCTAssertTrue(terminal.label.hasPrefix("Neuer Terminal-Arbeitsbereich"), "New Terminal Workspace in German: \(terminal.label)")
    }

    /// A workspace row's long-press menu: every title was a literal handed to UIKit's menu, so a German
    /// phone read "Rename", "Close Workspace", "Appearance", "Options" (2026-12-16).
    @MainActor
    func testWorkspaceRowMenuIsGerman() {
        let app = launch(tab: "workspaces")
        let row = app.buttons["workspace.row.ws-cmux"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "workspace list\n\(app.debugDescription)")
        row.press(forDuration: 1.0)
        let rename = app.buttons["Umbenennen"]
        let renameShown = rename.waitForExistence(timeout: 5)
        attach(app, "de-6-workspace-row-menu")
        XCTAssertTrue(renameShown, "Rename in German\n\(app.debugDescription)")
        XCTAssertTrue(app.buttons["Arbeitsbereich schließen"].exists, "Close Workspace in German\n\(app.debugDescription)")
        for english in ["Rename", "Close Workspace", "Appearance", "Options", "Move", "Copy", "New"] {
            XCTAssertFalse(app.buttons[english].exists, "no English \(english) in the menu")
        }
    }

    @MainActor
    func testTeamsDrawerReadsMacsInGerman() {
        let app = launch(tab: "workspaces")
        let teams = app.buttons["Teams"].firstMatch
        XCTAssertTrue(teams.waitForExistence(timeout: 30), "Teams button\n\(app.debugDescription)")
        teams.tap()
        let manaflow = app.buttons["Manaflow"].firstMatch
        XCTAssertTrue(manaflow.waitForExistence(timeout: 5), "the drawer's team row\n\(app.debugDescription)")
        attach(app, "de-3-teams-drawer")
        XCTAssertEqual(manaflow.value as? String, "1 von 2 Macs online")
    }

    @MainActor
    func testSettingsRootIsGerman() {
        let app = launch(tab: "settings")
        XCTAssertTrue(app.descendants(matching: .any)["settings.general"].waitForExistence(timeout: 30), "Settings root\n\(app.debugDescription)")
        attach(app, "de-4-settings")
        XCTAssertTrue(text(app, beginningWith: "Allgemein").exists, "General in German\n\(app.debugDescription)")
        XCTAssertTrue(text(app, beginningWith: "Geräte").exists, "Devices in German\n\(app.debugDescription)")
    }

    @MainActor
    func testChiefChatIsGerman() {
        let app = launch(tab: "chief")
        let composer = text(app, beginningWith: "Nachricht an Chief")
        XCTAssertTrue(composer.waitForExistence(timeout: 30), "Chief's composer placeholder in German\n\(app.debugDescription)")
        attach(app, "de-5-chief")
        XCTAssertFalse(text(app, beginningWith: "Today").exists, "no English day separator")
    }

    /// Signed out, the Welcome screen: its sign-in buttons and the terms line were English
    /// (the Onboarding package had no catalog).
    @MainActor
    func testWelcomeIsGerman() {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_CLEAR_AUTH"] = "1"
        app.launchArguments += ["-AppleLanguages", "(de)", "-AppleLocale", "de_DE", "-cmux-mobile-no-restore"]
        app.launch()
        XCTAssertTrue(app.buttons["Mit Google fortfahren"].waitForExistence(timeout: 30), "German Welcome\n\(app.debugDescription)")
        XCTAssertTrue(app.buttons["Mit E-Mail fortfahren"].exists, "German email button\n\(app.debugDescription)")
        XCTAssertFalse(app.buttons["Continue with Google"].exists, "English Welcome on a German phone")
        attach(app, "de-6-welcome")
    }
}
