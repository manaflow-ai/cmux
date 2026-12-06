import XCTest

/// Recording driver for #75554 (T45) proof, not a check: it walks the app for the video and
/// attaches a screenshot at each state. Its asserts mean nothing; the frames are the proof.
/// - Approvals: a chat's permission card and the Feed's permission row offer every answer the
///   agent offers (Always allow included).
/// - Pinned workspaces: a pinned row's menu has New > Above / Below and Move entries.
final class T45ProofDriverUITests: XCTestCase {
    enum Look: String, CaseIterable {
        case light, dark
        var device: XCUIDevice.Appearance { self == .dark ? .dark : .light }
    }

    override func setUp() {
        continueAfterFailure = true
    }

    /// The empty-tab picker's Mode menu, before any message (NewChatPicker no longer filters it).
    @MainActor func testEmptyTabModeMenuListsEveryMode() {
        for look in Look.allCases {
            emptyTabModes(look, tab: "t-claude")
            emptyTabModes(look, tab: "t-codex")
        }
    }

    /// The folder browser after the first-use note: `.ssh`, `.aws`, `.config` and Library each open.
    @MainActor func testCredentialFoldersOpen() {
        for look in Look.allCases { folders(look) }
    }

    @MainActor func testChatPermissionCardOffersEveryAnswer() {
        for look in Look.allCases { chatCard(look) }
    }

    @MainActor func testFeedPermissionRowOffersEveryAnswer() {
        for look in Look.allCases { feedRow(look) }
    }

    @MainActor func testPinnedWorkspaceMenus() {
        for look in Look.allCases { pinned(look) }
    }

    // MARK: Walks

    @MainActor private func emptyTabModes(_ look: Look, tab: String) {
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = look.device
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_START_SCRIPT"] = "bound"
        app.launchEnvironment["CMUX_MOBILE_START_PAUSE"] = "3"
        app.launchEnvironment["CMUX_MOBILE_START_TAB"] = tab
        app.launchEnvironment["CMUX_MOBILE_DEMO_MAC_CATALOG"] = MacCatalogFixture.json
        app.launchEnvironment["CMUX_MOBILE_DEMO_CATALOG_DELAY"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "start-on-send",
                                "-cmuxMobile.settings.appearance", look.rawValue]
        app.launch()
        let field = app.textViews["chat.composer.field"]
        if !field.waitForExistence(timeout: 10) {
            let collapsed = app.buttons["agentChat.composer.collapsed"]
            if collapsed.waitForExistence(timeout: 5) { collapsed.tap() }
        }
        let picker = app.buttons["agentChat.composer.model"].firstMatch
        _ = picker.waitForExistence(timeout: 20)
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value != 'Loading'"), object: picker)
        _ = XCTWaiter().wait(for: [loaded], timeout: 15)
        pause(1)
        picker.tap()
        let mode = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Mode' AND identifier != 'agentChat.composer.model'")).firstMatch
        if mode.waitForExistence(timeout: 5) {
            pause(0.8)
            attach(app, "empty-\(tab)-menu-\(look.rawValue)")
            mode.tap()
            pause(1.2)
            attach(app, "empty-\(tab)-modes-\(look.rawValue)")
        } else {
            attach(app, "empty-\(tab)-menu-no-mode-\(look.rawValue)")
        }
        pause(1.5)
        app.terminate()
    }

    @MainActor private func folders(_ look: Look) {
        let app = launch(look, ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-reset-folder-access"], setupComplete: false)
        app.passFirstRunSetup()
        _ = app.buttons["workspace.row.ws-cmux"].waitForExistence(timeout: 30)
        let new = any(app, "workspaces.new")
        _ = new.waitForExistence(timeout: 20)
        new.press(forDuration: 1.0)
        let browse = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == %@ OR label == %@", "workspaces.browseFolders", "Browse Folders…")).firstMatch
        if browse.waitForExistence(timeout: 5) { browse.tap() }
        let alert = app.alerts.firstMatch
        if alert.waitForExistence(timeout: 10) {
            pause(0.8)
            attach(app, "folders-note-\(look.rawValue)")
            alert.buttons["OK"].firstMatch.tap()
        }
        _ = any(app, "folders.row.Developer").waitForExistence(timeout: 15)
        pause(1)
        attach(app, "folders-home-\(look.rawValue)")
        any(app, "folders.more").tap()
        let hidden = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == %@ OR label == %@", "folders.showHidden", "Show Hidden Items")).firstMatch
        if hidden.waitForExistence(timeout: 5) { hidden.tap() }
        _ = any(app, "folders.row..ssh").waitForExistence(timeout: 10)
        pause(1)
        attach(app, "folders-home-hidden-\(look.rawValue)")
        for name in [".ssh", ".aws", ".config", "Library"] {
            let row = any(app, "folders.row.\(name)")
            guard row.waitForExistence(timeout: 8) else {
                attach(app, "folders-\(name)-missing-\(look.rawValue)")
                continue
            }
            for _ in 0..<4 where !row.isHittable {
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
                    .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)))
                pause(0.6)
            }
            row.tap()
            pause(1.5)
            attach(app, "folders-open-\(name)-\(look.rawValue)")
            let back = app.navigationBars.buttons.element(boundBy: 0)
            if back.exists { back.tap() }
            pause(1)
        }
        app.terminate()
    }

    @MainActor private func any(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id].firstMatch
    }

    @MainActor private func chatCard(_ look: Look) {
        let app = launch(look, ["-cmux-mobile-demo", "kbd-chat-empty"], setupComplete: true)
        let more = app.navigationBars.buttons["More"].firstMatch
        _ = more.waitForExistence(timeout: 30)
        let bar = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Reply to'")).firstMatch
        if bar.waitForExistence(timeout: 10) { bar.tap() }
        let field = app.textViews["chat.composer.field"]
        if field.waitForExistence(timeout: 10) {
            field.tap()
            pause(1)
            field.typeText("Plan the release")
            app.buttons["Send"].firstMatch.tap()
        }
        let always = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Always allow'")).firstMatch
        let shown = always.waitForExistence(timeout: 60)
        pause(1.5)
        attach(app, "chat-card-\(look.rawValue)\(shown ? "" : "-missing")")
        pause(2)
        app.terminate()
    }

    @MainActor private func feedRow(_ look: Look) {
        let app = launch(look, ["-cmux-mobile-tab", "feed", "-devswitch.features.feed", "on"], setupComplete: true)
        let list = app.tables["feed.list"]
        _ = list.waitForExistence(timeout: 30)
        pause(2)
        let row = list.cells["feed.row.f-permission"]
        for _ in 0..<8 where !(row.exists && row.isHittable) {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)))
            pause(0.8)
        }
        pause(1)
        attach(app, "feed-row-\(look.rawValue)")
        pause(2)
        app.terminate()
    }

    @MainActor private func pinned(_ look: Look) {
        let app = launch(look, ["-cmux-mobile-tab", "workspaces"], setupComplete: false)
        app.passFirstRunSetup()
        let first = app.buttons["workspace.row.ws-cmux"]
        _ = first.waitForExistence(timeout: 30)
        pause(1)
        attach(app, "ws-list-\(look.rawValue)")
        // Pin two workspaces, so the pinned section holds more than one tile.
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'workspace.row.'")).allElementsBoundByIndex
        let ids = rows.map(\.identifier).filter { !$0.contains("home") }
        for id in ids.prefix(2) { pin(app, id) }
        pause(1)
        attach(app, "ws-pinned-two-\(look.rawValue)")
        guard let target = ids.dropFirst().first else { app.terminate(); return }
        let row = app.buttons[target]
        row.press(forDuration: 1.0)
        pause(1)
        attach(app, "ws-pinned-menu-\(look.rawValue)")
        let new = app.buttons["New"].firstMatch
        if new.waitForExistence(timeout: 4) {
            new.tap()
            pause(1.2)
            attach(app, "ws-pinned-new-\(look.rawValue)")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.06)).tap()
            pause(1)
        }
        row.press(forDuration: 1.0)
        pause(1)
        let move = app.buttons["Move"].firstMatch
        if move.waitForExistence(timeout: 4) {
            move.tap()
            pause(1.2)
            attach(app, "ws-pinned-move-\(look.rawValue)")
            let up = app.buttons["Move Workspace Up"].firstMatch
            if up.exists && up.isEnabled {
                up.tap()
                pause(1.5)
                attach(app, "ws-pinned-moved-up-\(look.rawValue)")
            } else {
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.06)).tap()
            }
        }
        pause(1)
        // Leave the mock Mac as it was for the next look.
        for id in ids.prefix(2) { unpin(app, id) }
        app.terminate()
    }

    @MainActor private func pin(_ app: XCUIApplication, _ id: String) {
        let row = app.buttons[id]
        guard row.waitForExistence(timeout: 5) else { return }
        row.press(forDuration: 1.0)
        let item = app.buttons["Pin Workspace"].firstMatch
        if item.waitForExistence(timeout: 4) { item.tap() } else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.06)).tap() }
        pause(1.2)
    }

    @MainActor private func unpin(_ app: XCUIApplication, _ id: String) {
        let row = app.buttons[id]
        guard row.waitForExistence(timeout: 5) else { return }
        row.press(forDuration: 1.0)
        let item = app.buttons["Unpin Workspace"].firstMatch
        if item.waitForExistence(timeout: 4) { item.tap() } else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.06)).tap() }
        pause(1)
    }

    // MARK: Helpers

    @MainActor private func launch(_ look: Look, _ args: [String], setupComplete: Bool) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = look.device
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        if setupComplete { app.launchArguments += ["-cmuxMobile.setupComplete", "YES"] }
        app.launchArguments += ["-cmux-mobile-no-restore", "-cmuxMobile.settings.appearance", look.rawValue]
        app.launchArguments += args
        app.launch()
        return app
    }

    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter().wait(for: [XCTestExpectation(description: "settle")], timeout: seconds)
    }

    @MainActor private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
