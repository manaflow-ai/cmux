import XCTest

/// T45 fix-forward (Aziz: "Everything should be allowed by default"): a New Task the Mac refuses
/// for its folder's trust (`-cmux-mobile-mock-trust-pending`: the mock Mac's acpmux has no folder
/// trusted yet) asks the Mac's "Trust this folder?" on the phone, right after Start closes the
/// composer. Trust Folder records it and the task's workspace is made; Not Now gives the task back.
/// While the question waits the task is kept in Drafts, and it leaves them when it starts. In a
/// home folder (`-cmux-mobile-mock-trust-home`) it asks "Start in this home folder?" first, as the
/// Mac's pane does. Frames: `uistate~~Folder Trust~~<id>~~<look>`.
final class FolderTrustUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase
    private static let group = "Folder Trust"
    private static let prompt = "Fix the flaky upload test"

    /// `drafts`: New Task's drafts on disk in a folder of that name, kept across a relaunch
    /// (sample data keeps them in memory otherwise). `fresh`: New Task's setup starts clean.
    @MainActor
    private func launch(_ look: Look, drafts: String? = nil, fresh: Bool = true, home: Bool = false) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = look.device
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        if let drafts { app.launchEnvironment["CMUX_MOBILE_MOCK_TASK_DRAFTS"] = drafts }
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "workspaces",
                                "-cmux-mobile-mock-trust-pending", "-cmuxMobile.settings.appearance", look.rawValue]
        if fresh { app.launchArguments.append("-cmux-mobile-fresh-task-setup") }
        if home { app.launchArguments.append("-cmux-mobile-mock-trust-home") }
        app.launch()
        _ = app.wait(for: .runningForeground, timeout: 20)
        C.pause(2)
        pickTeamIfAsked(app)
        return app
    }

    /// New Task's composer, open.
    @MainActor
    private static func openComposer(_ app: XCUIApplication) -> String? {
        steps([
            { tap(any(app, "workspaces.newTask"), "New Task button") },
            { any(app, "taskComposer.prompt").waitForExistence(timeout: 10) ? nil : "composer did not open" },
            {
                let next = app.buttons["Continue"].firstMatch
                if next.waitForExistence(timeout: 1.5), next.isHittable { next.tap() }
                return nil
            },
        ])
    }

    /// New Task: the prompt, opened in a chat (a terminal launch starts no agent session), Start.
    @MainActor
    private static func startTask(_ app: XCUIApplication) -> String? {
        let field = any(app, "taskComposer.prompt")
        return steps([
            { openComposer(app) },
            { field.tap(); field.typeText(prompt); return nil },
            { chatAndStart(app) },
        ])
    }

    /// Task Options: Chat (a terminal launch starts no agent session), then Start.
    @MainActor
    private static func chatAndStart(_ app: XCUIApplication) -> String? {
        steps([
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

    /// Review of #75803 at fe8c383a: a New Task in the Mac's home folder asks "Start in this home
    /// folder?" first (Use Home Folder, Don't Start), then "Trust this folder?" in a fresh alert;
    /// Trust Folder starts the task. Before, the phone refused it with no question.
    @MainActor
    func testAHomeFolderAsksToStartThereFirst() {
        for look in Look.allCases {
            let app = launch(look, home: true)
            XCTAssertNil(Self.startTask(app), "\(look)")
            let homeTitle = app.alerts.staticTexts["Start in this home folder?"]
            XCTAssertTrue(homeTitle.waitForExistence(timeout: 10), "\(look): the home question shows")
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
            XCTAssertTrue(C.label(app, contains: Self.prompt).waitForExistence(timeout: 10), "\(look): the task's workspace is made")
            XCTAssertFalse(C.label(app, contains: "Couldn't start the task").waitForExistence(timeout: 4), "\(look): no refusal")
            XCTAssertFalse(app.alerts.firstMatch.exists, "\(look): nothing else asks")
            C.pause(1)
            attachShot(group: Self.group, id: "home-started", look: look, miss: nil)
            app.terminate()
        }
    }

    /// Don't Start on the home question: no trust question, no workspace, the task is back.
    @MainActor
    func testDontStartGivesTheTaskBack() {
        let app = launch(.light, home: true)
        XCTAssertNil(Self.startTask(app))
        XCTAssertTrue(app.alerts.staticTexts["Start in this home folder?"].waitForExistence(timeout: 10), "the home question shows")
        Self.alertButton(app, id: "folderTrust.dontStart", title: "Don’t Start").tap()
        let toast = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "back in New Task")).firstMatch
        XCTAssertTrue(toast.waitForExistence(timeout: 4), "the toast says where the task went")
        attachShot(group: Self.group, id: "home-dont-start", look: .light, miss: nil)
        XCTAssertFalse(app.alerts.firstMatch.exists, "no trust question after Don't Start")
        XCTAssertFalse(C.label(app, contains: Self.prompt).exists, "no workspace was made for the task")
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

    /// Closed while the question waits, unanswered: the task is in Drafts after a relaunch (it
    /// waited there, so closing the app lost nothing). Started from Drafts it asks again; Trust
    /// Folder starts it and its chat opens, and after another relaunch it is no longer in Drafts.
    /// That last frame holds without the fix too (a started task's draft goes once it starts);
    /// that it is off the disk before the second start goes is the unit tests'
    /// (`FolderTrustAskTests.aOneAgentTaskIsOffTheDiskWhenItsSecondCreateComes`). Each run's
    /// drafts folder (`mock-folder-trust-*`) stays in the test simulator's app data.
    @MainActor
    func testTheTaskWaitsInDraftsAndLeavesThemWhenItStarts() {
        for look in Look.allCases {
            let drafts = "folder-trust-\(look.rawValue)-\(UUID().uuidString.prefix(8))"
            var app = launch(look, drafts: drafts)
            XCTAssertNil(Self.startTask(app), "\(look)")
            XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 10), "\(look): the trust question shows")
            C.pause(1)
            app.terminate()
            app = launch(look, drafts: drafts, fresh: false)
            XCTAssertNil(Self.openComposer(app), "\(look)")
            XCTAssertNil(C.tap(C.any(app, "taskComposer.drafts"), "Drafts"), "\(look)")
            let row = app.buttons.matching(identifier: "taskComposer.draftRow").firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 10), "\(look): the task waited in Drafts")
            XCTAssertEqual(app.buttons.matching(identifier: "taskComposer.draftRow").count, 1, "\(look): once")
            XCTAssertTrue(C.label(app, contains: Self.prompt).exists, "\(look): its prompt")
            C.pause(0.6)
            attachShot(group: Self.group, id: "drafts-while-it-waits", look: look, miss: nil)
            XCTAssertNil(C.tap(row, "the draft"), "\(look)")
            let field = C.any(app, "taskComposer.prompt")
            XCTAssertTrue(field.waitForExistence(timeout: 10), "\(look): the composer")
            C.pause(1)
            XCTAssertEqual(field.value as? String, Self.prompt, "\(look): the task is back in the composer")
            XCTAssertNil(Self.chatAndStart(app), "\(look)")
            let alert = app.alerts.firstMatch
            XCTAssertTrue(alert.waitForExistence(timeout: 10), "\(look): asked again")
            attachShot(group: Self.group, id: "asked-again", look: look, miss: nil)
            Self.alertButton(app, id: "folderTrust.trust", title: "Trust Folder").tap()
            XCTAssertTrue(alert.waitForNonExistence(timeout: 5), "\(look): the question goes")
            XCTAssertTrue(C.label(app, contains: Self.prompt).waitForExistence(timeout: 10), "\(look): the start went again")
            XCTAssertFalse(C.label(app, contains: "Couldn't start the task").waitForExistence(timeout: 4), "\(look): no refusal")
            C.pause(1)
            attachShot(group: Self.group, id: "started-again", look: look, miss: nil)
            app.terminate()
            app = launch(look, drafts: drafts, fresh: false)
            XCTAssertNil(Self.openComposer(app), "\(look)")
            XCTAssertNil(C.tap(C.any(app, "taskComposer.drafts"), "Drafts"), "\(look)")
            XCTAssertTrue(C.any(app, "taskComposer.drafts.empty").waitForExistence(timeout: 10), "\(look): the started task left Drafts")
            C.pause(0.6)
            attachShot(group: Self.group, id: "drafts-after-start", look: look, miss: nil)
            app.terminate()
        }
    }
}
