import XCTest

/// T45 fix-forward (Aziz: "Everything should be allowed by default"): a New Task the Mac refuses
/// for its folder's trust (`-cmux-mobile-mock-trust-pending`: the mock Mac's acpmux has no folder
/// trusted yet) asks the Mac's "Trust this folder?" on the phone, right after Start closes the
/// composer. Trust Folder records it and the task's workspace is made; Not Now gives the task back.
/// Frames: `uistate~~Folder Trust~~<id>~~<look>`.
final class FolderTrustUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase
    private static let group = "Folder Trust"
    private static let prompt = "Fix the flaky upload test"

    @MainActor
    private func launch(_ look: Look) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = look.device
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "workspaces",
                                "-cmux-mobile-fresh-task-setup", "-cmux-mobile-mock-trust-pending",
                                "-cmuxMobile.settings.appearance", look.rawValue]
        app.launch()
        _ = app.wait(for: .runningForeground, timeout: 20)
        C.pause(2)
        pickTeamIfAsked(app)
        return app
    }

    /// New Task: the prompt, opened in a chat (a terminal launch starts no agent session), Start.
    @MainActor
    private static func startTask(_ app: XCUIApplication) -> String? {
        let field = any(app, "taskComposer.prompt")
        return steps([
            { tap(any(app, "workspaces.newTask"), "New Task button") },
            { field.waitForExistence(timeout: 10) ? nil : "composer did not open" },
            {
                let next = app.buttons["Continue"].firstMatch
                if next.waitForExistence(timeout: 1.5), next.isHittable { next.tap() }
                return nil
            },
            { field.tap(); field.typeText(prompt); return nil },
            { tap(any(app, "taskComposer.options"), "Task Options") },
            { any(app, "taskComposer.options.done").waitForExistence(timeout: 6) ? nil : "Task Options did not open" },
            { tap(app.segmentedControls.buttons["Chat"].firstMatch, "Chat") },
            { pause(0.6); return tap(any(app, "taskComposer.options.done"), "Done") },
            { pause(0.8); return tap(app.buttons["taskComposer.start"].firstMatch, "Start") },
        ])
    }

    /// The question's alert and one of its buttons (by identifier, else by its words).
    @MainActor
    private static func alertButton(_ app: XCUIApplication, id: String, title: String) -> XCUIElement {
        app.alerts.firstMatch.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@", id, title)).firstMatch
    }

    /// Start asks "Trust this folder?" over the closed composer; Trust Folder starts the task.
    @MainActor
    func testTrustFolderStartsTheTask() {
        for look in Look.allCases {
            let app = launch(look)
            XCTAssertNil(Self.startTask(app), "\(look)")
            let alert = app.alerts.firstMatch
            XCTAssertTrue(alert.waitForExistence(timeout: 10), "\(look): the trust question shows")
            XCTAssertTrue(alert.staticTexts["Trust this folder?"].exists, "\(look): its title")
            XCTAssertTrue(C.any(app, "taskComposer.prompt").waitForNonExistence(timeout: 5), "\(look): the composer closed")
            attachShot(group: Self.group, id: "question", look: look, miss: nil)
            let trust = Self.alertButton(app, id: "folderTrust.trust", title: "Trust Folder")
            XCTAssertTrue(trust.exists, "\(look): Trust Folder")
            XCTAssertTrue(Self.alertButton(app, id: "folderTrust.notNow", title: "Not Now").exists, "\(look): Not Now")
            trust.tap()
            XCTAssertTrue(alert.waitForNonExistence(timeout: 5), "\(look): the question goes")
            XCTAssertTrue(C.label(app, contains: Self.prompt).waitForExistence(timeout: 10), "\(look): the task's workspace is made")
            // Refused, the toast would say the task is back in New Task; started, it never does.
            XCTAssertFalse(C.label(app, contains: "Couldn't start the task").waitForExistence(timeout: 4), "\(look): no refusal")
            XCTAssertTrue(C.label(app, contains: Self.prompt).exists, "\(look): the task's workspace stays")
            XCTAssertFalse(app.alerts.firstMatch.exists, "\(look): nothing else asks")
            C.pause(1)
            attachShot(group: Self.group, id: "started", look: look, miss: nil)
            app.terminate()
        }
    }

    /// Not Now: no workspace, and the task is back in New Task.
    @MainActor
    func testNotNowGivesTheTaskBack() {
        let app = launch(.light)
        XCTAssertNil(Self.startTask(app))
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 10), "the trust question shows")
        Self.alertButton(app, id: "folderTrust.notNow", title: "Not Now").tap()
        // The toast is a title-only one, up for 3 s from the answer: looked for (and its frame
        // taken) first, before anything else spends that time.
        let toast = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "back in New Task")).firstMatch
        XCTAssertTrue(toast.waitForExistence(timeout: 4), "the toast says where the task went")
        attachShot(group: Self.group, id: "not-now", look: .light, miss: nil)
        XCTAssertFalse(alert.exists, "the question went")
        XCTAssertFalse(C.label(app, contains: Self.prompt).exists, "no workspace was made for the task")
        XCTAssertNil(C.tap(C.any(app, "workspaces.newTask"), "New Task button"))
        let field = C.any(app, "taskComposer.prompt")
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        XCTAssertEqual(field.value as? String, Self.prompt, "the task is back in the composer")
    }
}
