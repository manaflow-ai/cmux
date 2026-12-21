import XCTest

/// The agent chat's composer drawn as the Workspaces list's inline composer (Aziz, 2026-12-15:
/// "i want the composer bars to look and work similarly e.g. the effort is its own picker, the
/// folder picker which only exists if the session isnt launched", and the attachments "with the nice
/// pdf labels"): the model chip and its own effort chip after it, the effort's menu, file chips with
/// their kind tile in the composer and in the sent bubble, and the folder chip on a chat that has
/// not started, gone on a started one. Every state is a screenshot in light and dark, as
/// InlineTaskComposerUITests saves its own.
final class ChatComposerParityUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    // MARK: A started chat: effort chip, its menu, file chips, no folder chip

    @MainActor
    func testStartedChatRowEffortMenuAndFileChipsInLightAndDark() {
        for dark in [false, true] {
            let mode = dark ? "dark" : "light"
            let app = launch(demo: "disclosure-chat", dark: dark, extra: ["-cmux-mobile-composer-demo", "attachments"])
            let model = app.buttons["agentChat.composer.model"].firstMatch
            XCTAssertTrue(model.waitForExistence(timeout: 30), "the model chip\n\(app.debugDescription)")
            let effort = app.buttons["agentChat.composer.effort"].firstMatch
            XCTAssertTrue(effort.waitForExistence(timeout: 10), "the effort chip beside the model\n\(app.debugDescription)")
            XCTAssertTrue(effort.label.hasPrefix("Effort, "), "the effort chip names its level: \(effort.label)")
            // The model chip names the model only; the effort is not part of it.
            let modelValue = model.value as? String ?? ""
            let level = String(effort.label.dropFirst("Effort, ".count))
            XCTAssertFalse(modelValue.hasSuffix(", \(level)"), "the model chip no longer carries the effort: \(modelValue)")
            // Side by side, never overlapping (the no-overlap rule).
            XCTAssertLessThanOrEqual(model.frame.maxX, effort.frame.minX + 1, "model \(model.frame) and effort \(effort.frame) overlap")
            // A started chat: no folder chip.
            XCTAssertFalse(app.buttons["agentChat.composer.folder"].exists, "no folder chip once the chat started")
            // The composer's attachments: the photo and two file chips with their kind tiles.
            let thumbs = app.descendants(matching: .any).matching(identifier: "attachment.thumb")
            XCTAssertTrue(thumbs.element(boundBy: 2).waitForExistence(timeout: 10), "three attachments\n\(app.debugDescription)")
            XCTAssertTrue(app.staticTexts["Design spec.pdf"].exists, "the PDF's name")
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'PDF · '")).firstMatch.exists, "the PDF's kind and size")
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'SWIF · '")).firstMatch.exists, "the Swift file's kind and size")
            settle()
            shoot(app, "\(mode)-1-composer-row-effort-separate")
            shoot(app, "\(mode)-3-composer-file-attachments")
            shoot(app, "\(mode)-6-started-chat-no-folder-chip")

            // The effort chip's own menu: the agent's levels, the one in force checked.
            effort.tap()
            XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'High'")).firstMatch.waitForExistence(timeout: 5),
                          "the effort menu's levels\n\(app.debugDescription)")
            settle()
            shoot(app, "\(mode)-2-effort-menu-open")
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Max'")).firstMatch.tap()
            XCTAssertTrue(waitFor(effort, label: "Effort, Max"), "the picked level: \(effort.label)")

            // Sent: the bubble's file chips keep their kind tiles, without the remove button.
            let send = app.buttons["Send"].firstMatch
            XCTAssertTrue(send.waitForExistence(timeout: 5), "send\n\(app.debugDescription)")
            send.tap()
            let sentPDF = app.staticTexts.matching(NSPredicate(format: "label == 'Design spec.pdf'")).firstMatch
            XCTAssertTrue(sentPDF.waitForExistence(timeout: 10), "the sent PDF chip\n\(app.debugDescription)")
            XCTAssertFalse(app.buttons["Remove Design spec.pdf"].exists, "a sent file has no remove button")
            settle(1.5)
            shoot(app, "\(mode)-4-sent-file-attachments")
            app.terminate()
        }
    }

    // MARK: A chat that has not started: the folder chip

    @MainActor
    func testNewChatShowsTheFolderChipInLightAndDark() {
        for dark in [false, true] {
            let mode = dark ? "dark" : "light"
            let app = launch(demo: "start-on-send", dark: dark, environment: [
                "CMUX_MOBILE_START_SCRIPT": "bound",
                "CMUX_MOBILE_DEMO_MAC_CATALOG": MacCatalogFixture.json,
                "CMUX_MOBILE_DEMO_CATALOG_DELAY": "0.5",
            ])
            let field = app.textViews["chat.composer.field"]
            if !field.waitForExistence(timeout: 20) {
                let collapsed = app.buttons["agentChat.composer.collapsed"]
                if collapsed.waitForExistence(timeout: 5) { collapsed.tap() }
            }
            let folder = app.buttons["agentChat.composer.folder"].firstMatch
            XCTAssertTrue(folder.waitForExistence(timeout: 20), "the folder chip on a new chat\n\(app.debugDescription)")
            XCTAssertTrue(folder.label.hasPrefix("Folder, "), "the chip names the folder: \(folder.label)")
            let effort = app.buttons["agentChat.composer.effort"].firstMatch
            XCTAssertTrue(effort.waitForExistence(timeout: 15), "the effort chip on a new chat\n\(app.debugDescription)")
            settle()
            shoot(app, "\(mode)-5-new-chat-folder-chip")
            // The effort menu on a new chat marks the model's own level "(Default)" (the Mac's catalog).
            effort.tap()
            XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label ENDSWITH '(Default)'")).firstMatch.waitForExistence(timeout: 5),
                          "the model's default level is marked\n\(app.debugDescription)")
            settle()
            shoot(app, "\(mode)-2b-new-chat-effort-menu-default")
            app.buttons.matching(NSPredicate(format: "label ENDSWITH '(Default)'")).firstMatch.tap()
            settle()
            // The folder chip's menu: the chat's folder first.
            folder.tap()
            settle()
            shoot(app, "\(mode)-5b-new-chat-folder-menu")
            app.terminate()
        }
    }

    // MARK: Helpers

    @MainActor
    private func launch(demo: String, dark: Bool, extra: [String] = [], environment: [String: String] = [:]) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        for (key, value) in environment { app.launchEnvironment[key] = value }
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", demo,
                                "-cmuxMobile.settings.appearance", dark ? "dark" : "light"] + extra
        app.launch()
        return app
    }

    @MainActor
    private func waitFor(_ element: XCUIElement, label: String, timeout: TimeInterval = 5) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", label), object: element)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }

    private func settle(_ seconds: TimeInterval = 0.8) {
        _ = XCTWaiter().wait(for: [XCTestExpectation(description: "settle")], timeout: seconds)
    }

    @MainActor
    private func shoot(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
