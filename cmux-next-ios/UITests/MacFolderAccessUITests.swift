import XCTest

/// Browse Folders… on a Mac (Aziz, 2026-12-04: "make it so that the ios app can access all folders the
/// mac can access but we should ask them for permission with a native alert the first time the folder
/// information is needed"). T45 (Aziz: "Everything should be allowed by default.") made that alert
/// inform-only: the first use shows "“cmux” Can See Folders on “<Mac>”" with one button, OK, which
/// opens the Mac's folders (every folder opens, `.ssh` and Library too; only the ones macOS protects
/// wait on Full Disk Access) and a folder opens as a new workspace. Don't Allow is a choice in
/// Settings > Folders on Macs only: it keeps today's menu, and Allow there opens the folders with no
/// note; the next launch keeps it. Mock data: the Mac Studio's mock folders (MockMacFolders.swift).
/// T99 (Aziz, 2026-12-15: "the default for folder access on ios should be full to make the
/// experience super seamless and frictionless") made Allow All Macs the default: a new phone opens
/// any folder of the Mac with no note, and the note shows only once the person turned Allow All
/// Macs off (`-cmuxMobile.settings.macFolderAccess.allMacs NO`). Every step in light and dark.
final class MacFolderAccessUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    private static let looks = ["light", "dark"]
    private static let mac = "Aziz's Mac Studio"
    /// Allow All Macs turned off by the person (T99: on by default).
    private static let allMacsOff = ["-cmuxMobile.settings.macFolderAccess.allMacs", "NO"]

    /// T99: a phone that never chose sees Settings > Folders on Macs at Allow All Macs, and its first
    /// Browse Folders… opens the Mac's home with no note; folders no workspace is in (~/Projects,
    /// ~/.ssh) open too.
    @MainActor
    func testANewPhoneBrowsesEveryFolderWithNoNote() {
        for look in Self.looks {
            let settings = launch(["-cmux-mobile-reset-folder-access", "-cmux-mobile-tab", "settings", "-cmux-mobile-settings-page", "folderAccess"],
                                  look: look, list: false)
            let all = settings.switches["settings.folders.allMacs"].firstMatch
            XCTAssertTrue(all.waitForExistence(timeout: 20), "\(look): Allow All Macs\n\(settings.debugDescription)")
            XCTAssertEqual(all.value as? String, "1", "\(look): Allow All Macs is on for a phone that never chose")
            let studio = element(settings, "settings.folders.mac.mac-studio")
            XCTAssertTrue(studio.waitForExistence(timeout: 10), "\(look): the Mac's row\n\(settings.debugDescription)")
            XCTAssertTrue(studio.label.contains("Allow") && !studio.label.contains("Don"), "\(look): the Mac reads Allow: \(studio.label)")
            attach(settings, "t99-1-settings-default-\(look)")
            studio.tap()
            let allow = element(settings, "settings.folders.choice.allow")
            XCTAssertTrue(allow.waitForExistence(timeout: 10), "\(look): the Mac's page\n\(settings.debugDescription)")
            XCTAssertTrue(allow.isSelected, "\(look): Allow is checked by default")
            XCTAssertTrue(element(settings, "settings.folders.choice.askFirst").exists, "\(look): Ask First stays a choice")
            XCTAssertTrue(element(settings, "settings.folders.choice.deny").exists, "\(look): Don't Allow stays a choice")
            attach(settings, "t99-2-settings-mac-default-\(look)")
            settings.terminate()

            let app = launch(["-cmux-mobile-reset-folder-access"], look: look)
            openBrowseFolders(app, look: look, capture: "t99-3-menu-\(look)")
            let projects = element(app, "folders.row.Projects")
            XCTAssertTrue(projects.waitForExistence(timeout: 15), "\(look): the Mac's home opens at once\n\(app.debugDescription)")
            XCTAssertFalse(app.alerts.firstMatch.exists, "\(look): no note on a new phone")
            attach(app, "t99-4-home-no-note-\(look)")
            projects.tap()
            let budget = element(app, "folders.row.budget-app")
            XCTAssertTrue(budget.waitForExistence(timeout: 10), "\(look): ~/Projects\n\(app.debugDescription)")
            budget.tap()
            XCTAssertTrue(element(app, "folders.row.main.py").waitForExistence(timeout: 10),
                          "\(look): a folder no workspace is in lists its files\n\(app.debugDescription)")
            XCTAssertFalse(app.alerts.firstMatch.exists)
            XCTAssertFalse(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'folders.error.'")).firstMatch.exists,
                           "\(look): no refusal")
            attach(app, "t99-5-outside-workspace-\(look)")
            app.terminate()
        }
    }

    @MainActor
    func testAskFirstNoteOKOpensEveryFolderOfTheMac() {
        for look in Self.looks { allow(look) }
    }

    @MainActor
    private func allow(_ look: String) {
        let app = launch(["-cmux-mobile-reset-folder-access"] + Self.allMacsOff, look: look)
        openBrowseFolders(app, look: look, capture: "0-menu-\(look)")
        let alert = expectAlert(app, look: look)
        attach(app, "1-alert-\(look)")
        alert.buttons["OK"].firstMatch.tap()

        let developer = element(app, "folders.row.Developer")
        XCTAssertTrue(developer.waitForExistence(timeout: 15), "\(look): OK opens the Mac's home folder\n\(app.debugDescription)")
        XCTAssertTrue(element(app, "folders.locked.Documents").exists, "\(look): Documents waits on Full Disk Access")
        XCTAssertTrue(element(app, "folders.row.Library").exists, "\(look): Library opens (T45)")
        XCTAssertFalse(element(app, "folders.locked.Library").exists, "\(look): Library is not locked")
        XCTAssertTrue(element(app, "folders.footer").exists, "\(look): the footer says why Documents waits")
        attach(app, "2-home-\(look)")

        // Hidden items: .ssh shows and opens, as any folder (T45).
        element(app, "folders.more").tap()
        let hidden = menuItem(app, "folders.showHidden", "Show Hidden Items")
        XCTAssertTrue(hidden.waitForExistence(timeout: 5), "\(look): Show Hidden Items\n\(app.debugDescription)")
        hidden.tap()
        let ssh = element(app, "folders.row..ssh")
        XCTAssertTrue(ssh.waitForExistence(timeout: 10), "\(look): .ssh shows, not locked\n\(app.debugDescription)")
        XCTAssertTrue(element(app, "folders.row..oh-my-zsh").exists, "\(look): a hidden folder that opens")
        XCTAssertTrue(element(app, "folders.row..config").exists, "\(look): .config opens (T45)")
        attach(app, "3-home-hidden-\(look)")

        developer.tap()
        let cmux = element(app, "folders.row.cmux")
        XCTAssertTrue(cmux.waitForExistence(timeout: 10), "\(look): a folder opens on a tap\n\(app.debugDescription)")
        attach(app, "4-developer-\(look)")
        cmux.tap()
        XCTAssertTrue(element(app, "folders.row.Packages").waitForExistence(timeout: 10), "\(look): ~/Developer/cmux\n\(app.debugDescription)")
        attach(app, "5-cmux-\(look)")

        element(app, "folders.open").tap()
        let page = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'workspace.new-'")).firstMatch
        XCTAssertTrue(page.waitForExistence(timeout: 20), "\(look): New Terminal pushes the new workspace\n\(app.debugDescription)")
        XCTAssertFalse(element(app, "folders.sheet").exists, "\(look): the browser closed")
        attach(app, "6-new-workspace-\(look)")
        app.terminate()

        // The next launch remembers Allow: no alert.
        let again = launch(Self.allMacsOff, look: look)
        openBrowseFolders(again, look: look)
        XCTAssertTrue(element(again, "folders.row.Developer").waitForExistence(timeout: 15), "\(look): allowed once, never asked again\n\(again.debugDescription)")
        XCTAssertFalse(again.alerts.firstMatch.exists)
        again.terminate()
    }

    @MainActor
    func testDontAllowChosenInSettingsKeepsTodaysMenuAndSettingsChangesIt() {
        for look in Self.looks { dontAllowThenSettings(look) }
    }

    @MainActor
    private func dontAllowThenSettings(_ look: String) {
        // Don't Allow is the person's own choice in Settings; the note never offers it.
        let choose = launch(["-cmux-mobile-reset-folder-access", "-cmux-mobile-tab", "settings", "-cmux-mobile-settings-page", "folderAccess"],
                            look: look, list: false)
        let studio = element(choose, "settings.folders.mac.mac-studio")
        XCTAssertTrue(studio.waitForExistence(timeout: 20), "\(look): the Mac's row\n\(choose.debugDescription)")
        XCTAssertTrue(studio.label.contains("Allow") && !studio.label.contains("Don"), "\(look): the row says Allow (T99): \(studio.label)")
        studio.tap()
        let deny = element(choose, "settings.folders.choice.deny")
        XCTAssertTrue(deny.waitForExistence(timeout: 10), "\(look): the Mac's page\n\(choose.debugDescription)")
        deny.tap()
        XCTAssertTrue(deny.isSelected, "\(look): Don't Allow is checked")
        attach(choose, "7a-settings-mac-dont-allow-\(look)")
        choose.terminate()

        let app = launch([], look: look)
        openMenu(app)
        XCTAssertTrue(menuItem(app, "workspaces.openFolder", "Open Folder…").waitForExistence(timeout: 5), "\(look): Open Folder… stays\n\(app.debugDescription)")
        XCTAssertFalse(menuItem(app, "workspaces.browseFolders", "Browse Folders…").exists, "\(look): Browse Folders… leaves the menu after Don't Allow")
        attach(app, "7-menu-after-dont-allow-\(look)")
        app.terminate()

        // Settings > Folders on Macs shows Don't Allow and changes it to Allow.
        let settings = launch(["-cmux-mobile-tab", "settings", "-cmux-mobile-settings-page", "folderAccess"], look: look, list: false)
        let row = element(settings, "settings.folders.mac.mac-studio")
        XCTAssertTrue(row.waitForExistence(timeout: 20), "\(look): the Mac's row\n\(settings.debugDescription)")
        XCTAssertTrue(row.label.contains("Don't Allow"), "\(look): the row says Don't Allow: \(row.label)")
        attach(settings, "8-settings-dont-allow-\(look)")
        row.tap()
        let allow = element(settings, "settings.folders.choice.allow")
        XCTAssertTrue(allow.waitForExistence(timeout: 10), "\(look): the Mac's page\n\(settings.debugDescription)")
        allow.tap()
        XCTAssertTrue(allow.isSelected, "\(look): Allow is checked")
        attach(settings, "9-settings-mac-allow-\(look)")
        settings.terminate()

        let after = launch([], look: look)
        openBrowseFolders(after, look: look)
        XCTAssertTrue(element(after, "folders.row.Developer").waitForExistence(timeout: 15), "\(look): Allow from Settings opens without the alert\n\(after.debugDescription)")
        XCTAssertFalse(after.alerts.firstMatch.exists)
        attach(after, "10-browse-after-settings-\(look)")
        after.terminate()
    }

    @MainActor
    func testTheMacsSwitchOffSaysHowToTurnItOn() {
        for look in Self.looks {
            // No note on a phone that never chose (T99): the browser says the Mac's switch is off.
            let app = launch(["-cmux-mobile-reset-folder-access", "-cmux-mobile-folders-off"], look: look)
            openBrowseFolders(app, look: look)
            let off = element(app, "folders.error.off")
            XCTAssertTrue(off.waitForExistence(timeout: 15), "\(look): the Mac's switch is off\n\(app.debugDescription)")
            XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Let iPhones Browse Folders")).firstMatch.exists,
                          "\(look): says which Mac setting to turn on")
            attach(app, "11-switch-off-\(look)")
            app.terminate()
        }
    }

    /// Allow All Macs (on by default, T99; turned back on here from Settings after the person turned
    /// it off): no note on any Mac without a choice of its own; with Full Disk Access on the Mac,
    /// Documents opens. Also at the largest accessibility text size.
    @MainActor
    func testAllowAllMacsSkipsTheAlertAndFullDiskAccessOpensDocuments() {
        for (look, size) in [("light", ""), ("dark", ""), ("light", "UICTContentSizeCategoryAccessibilityXL")] {
            let suffix = size.isEmpty ? look : "\(look)-ax"
            let sizeArgs = size.isEmpty ? [] : ["-UIPreferredContentSizeCategoryName", size]
            let settings = launch(["-cmux-mobile-reset-folder-access", "-cmux-mobile-tab", "settings", "-cmux-mobile-settings-page", "folderAccess"]
                                  + Self.allMacsOff + sizeArgs, look: look, list: false)
            let all = settings.switches["settings.folders.allMacs"].firstMatch
            XCTAssertTrue(all.waitForExistence(timeout: 20), "\(suffix): Allow All Macs\n\(settings.debugDescription)")
            attach(settings, "13-settings-ask-\(suffix)")
            // The switch itself, at the row's trailing end (a tap on the label does not flip it).
            all.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
            let row = element(settings, "settings.folders.mac.mac-studio")
            let allowed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS 'Allow' AND NOT (label CONTAINS 'Don')"), object: row)
            XCTAssertEqual(XCTWaiter().wait(for: [allowed], timeout: 5), .completed, "\(suffix): every Mac reads Allow: \(row.label)")
            attach(settings, "14-settings-allow-all-\(suffix)")
            settings.terminate()

            // At accessibility text sizes a long press on a bar button shows iOS's Large Content
            // Viewer and lifts as a tap (a new agent workspace), not the menu: that pass opens Browse
            // Folders… the way the demo does, through the same `browse` (the alert if the Mac's choice
            // were Ask), so "no alert" is still checked.
            let opens = size.isEmpty ? [] : ["-cmux-mobile-folders-open"]
            let app = launch(["-cmux-mobile-folders-full-disk"] + opens + sizeArgs, look: look)
            if size.isEmpty { openBrowseFolders(app, look: suffix) }
            let documents = element(app, "folders.row.Documents")
            XCTAssertTrue(documents.waitForExistence(timeout: 15), "\(suffix): no alert, and Documents opens with Full Disk Access\n\(app.debugDescription)")
            XCTAssertFalse(app.alerts.firstMatch.exists)
            XCTAssertTrue(element(app, "folders.row.Library").exists, "\(suffix): Library opens (T45)")
            attach(app, "15-home-full-disk-\(suffix)")
            documents.tap()
            XCTAssertTrue(element(app, "folders.row.Taxes").waitForExistence(timeout: 10), "\(suffix): ~/Documents\n\(app.debugDescription)")
            attach(app, "16-documents-\(suffix)")
            app.terminate()
        }
    }

    @MainActor
    func testAnOlderMacKeepsTodaysMenu() {
        let app = launch(["-cmux-mobile-reset-folder-access", "-cmux-mobile-folders-older"], look: "light")
        openMenu(app)
        XCTAssertTrue(menuItem(app, "workspaces.openFolder", "Open Folder…").waitForExistence(timeout: 5), "Open Folder… stays\n\(app.debugDescription)")
        XCTAssertFalse(menuItem(app, "workspaces.browseFolders", "Browse Folders…").exists, "a Mac from before folder browsing offers no Browse Folders…")
        attach(app, "12-older-mac-menu-light")
        app.terminate()
    }

    // MARK: - Helpers

    @MainActor
    private func launch(_ extra: [String], look: String, list: Bool = true) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        let tab = extra.contains("-cmux-mobile-tab") ? [] : ["-cmux-mobile-tab", "workspaces"]
        app.launchArguments += tab + ["-cmux-mobile-no-restore", "-cmuxMobile.settings.appearance", look] + extra
        app.launch()
        app.passFirstRunSetup()
        if list {
            XCTAssertTrue(app.buttons["MobileWorkspaceRow-ws-cmux"].waitForExistence(timeout: 30), "workspace list\n\(app.debugDescription)")
        }
        return app
    }

    @MainActor
    private func openMenu(_ app: XCUIApplication) {
        let new = element(app, "workspaces.new")
        XCTAssertTrue(new.waitForExistence(timeout: 30), "New Workspace compose button\n\(app.debugDescription)")
        // The compose button's tap opens its panel of ways to start (Slack's compose button).
        new.tap()
    }

    @MainActor
    private func openBrowseFolders(_ app: XCUIApplication, look: String, capture: String? = nil) {
        openMenu(app)
        let browse = menuItem(app, "workspaces.browseFolders", "Browse Folders…")
        XCTAssertTrue(browse.waitForExistence(timeout: 5), "\(look): Browse Folders… in the menu\n\(app.debugDescription)")
        if let capture { attach(app, capture) }
        browse.tap()
    }

    @MainActor
    @discardableResult
    private func expectAlert(_ app: XCUIApplication, look: String) -> XCUIElement {
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 10), "\(look): the first use shows the note\n\(app.debugDescription)")
        XCTAssertEqual(alert.label, "\u{201C}cmux\u{201D} Can See Folders on \u{201C}\(Self.mac)\u{201D}")
        // Inform-only (T45): one button, OK, and nothing that stops the flow.
        // iOS 27 lists an alert's one action twice in the accessibility tree: the labels count.
        XCTAssertEqual(Set(alert.buttons.allElementsBoundByIndex.map(\.label)), ["OK"], "\(look): one button")
        XCTAssertTrue(alert.buttons["OK"].exists, "\(look): OK")
        XCTAssertFalse(alert.buttons["Don't Allow"].exists, "\(look): no Don't Allow")
        return alert
    }

    @MainActor
    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id].firstMatch
    }

    /// An item of a SwiftUI `Menu`: iOS draws it as a UIKit menu, which drops the item's
    /// accessibility identifier, so it is found by its identifier or its title.
    @MainActor
    private func menuItem(_ app: XCUIApplication, _ id: String, _ title: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier == %@ OR label == %@", id, title)).firstMatch
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
