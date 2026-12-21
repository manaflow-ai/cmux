import XCTest

/// The Workspaces list's inline task composer (`InlineTaskComposer`): the capsule at the bottom of the
/// list opens in place with the keyboard, takes a prompt of several lines, closes keeping the draft,
/// and starts an agent chat without leaving the list; a start the phone can't make or the Mac
/// refuses keeps the draft and says why. Every state is saved as a screenshot in light and dark, on
/// whichever device the run picks (`ios-live test ... device=NAME`), for the PR's matrix.
final class InlineTaskComposerUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
    }

    @MainActor
    func testComposeOpenTypeCloseAndStartInLightAndDark() {
        for appearance in [XCUIDevice.Appearance.light, .dark] {
            XCUIDevice.shared.appearance = appearance
            let mode = appearance == .dark ? "dark" : "light"
            let app = launch()
            XCTAssertTrue(waitForField(app).waitForExistence(timeout: 30), "the inline composer\n\(app.debugDescription)")
            settle()
            shoot(app, "\(mode)-1-rest")

            // A tap on the capsule opens it with the keyboard; the compose button steps aside.
            tapCapsule(app)
            let send = app.buttons.matching(identifier: "workspaces.inlineComposer.send").firstMatch
            XCTAssertTrue(send.waitForExistence(timeout: 5), "the open composer's send\n\(app.debugDescription)")
            XCTAssertFalse(send.isEnabled, "send waits for a prompt")
            XCTAssertTrue(app.buttons.matching(identifier: "workspaces.inlineComposer.agent").firstMatch.exists, "the agent menu")
            settle()
            shoot(app, "\(mode)-2-open-empty")

            let editor = waitForField(app)
            editor.typeText("fix the flaky reconnect test in cmux-tui")
            XCTAssertTrue(send.isEnabled, "send is on with a prompt")
            settle()
            shoot(app, "\(mode)-3-typing")

            editor.typeText("\nthen add a regression flow for it\nand open a PR against feat-cmux-next\nwith before and after numbers")
            settle()
            shoot(app, "\(mode)-4-multiline")
            let tall = cardFrame(app)
            XCTAssertGreaterThan(tall.height, 140, "the card grew with the draft's lines: \(tall)")

            // Closed by a tap on the dimmed list (no close button): the keyboard goes, the draft stays.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
            XCTAssertTrue(waitGone(send), "the composer closed")
            settle()
            shoot(app, "\(mode)-5-closed-with-draft")
            let rest = cardFrame(app)
            XCTAssertLessThan(rest.height, 80, "the capsule holds one line at rest: \(rest)")

            // Open again and start: the list stays, the new chat's row comes in.
            tapCapsule(app)
            XCTAssertTrue(send.waitForExistence(timeout: 5))
            settle()
            send.tap()
            XCTAssertTrue(waitGone(send), "the composer closed after the start")
            let row = app.staticTexts["fix the flaky reconnect test in cmux-tui"].firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 10), "the new chat's row is in the list\n\(app.debugDescription)")
            shoot(app, "\(mode)-6-started")
            XCTAssertTrue(app.navigationBars["Workspaces"].exists || app.staticTexts["Workspaces"].exists,
                          "the person stays on the list")
            app.terminate()
        }
    }

    /// The composer and the compose button sit over the whole list. At rest neither takes the
    /// accessibility hit test for the rows under them (VoiceOver touches a row, `isHittable`); open,
    /// the compose button that stepped aside is out of accessibility. A `.accessibilityHidden(false)`
    /// on the full-screen compose host took every hit test over the list (ConnectMacStepsUITests).
    @MainActor
    func testRowsUnderTheComposerStayReachableAndTheSteppedAsideButtonIsHidden() {
        let app = launch()
        XCTAssertTrue(waitForField(app).waitForExistence(timeout: 30), "the inline composer\n\(app.debugDescription)")
        let row = app.buttons["workspace.row.ws-cmux"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "a workspace row\n\(app.debugDescription)")
        settle()
        XCTAssertTrue(row.isHittable, "the row under the composer's overlay answers accessibility\n\(app.debugDescription)")
        let newWorkspace = app.buttons["workspaces.new"]
        XCTAssertTrue(newWorkspace.isHittable, "the compose button at rest")

        tapCapsule(app)
        let send = app.buttons.matching(identifier: "workspaces.inlineComposer.send").firstMatch
        XCTAssertTrue(send.waitForExistence(timeout: 5), "the open composer's send\n\(app.debugDescription)")
        settle()
        XCTAssertFalse(newWorkspace.exists, "the compose button stepped aside is out of accessibility\n\(app.debugDescription)")

        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
        XCTAssertTrue(waitGone(send), "the composer closed")
        XCTAssertTrue(newWorkspace.waitForExistence(timeout: 5), "the compose button is back in accessibility")
        settle()
        XCTAssertTrue(row.isHittable, "the row answers accessibility again after the composer closed")
        app.terminate()
    }

    /// The Mac refuses the start: the draft comes back in the composer with the Mac's words.
    @MainActor
    func testARefusedStartKeepsTheDraftAndSaysWhy() {
        for appearance in [XCUIDevice.Appearance.light, .dark] {
            XCUIDevice.shared.appearance = appearance
            let mode = appearance == .dark ? "dark" : "light"
            let app = launch(["-cmux-mobile-refuse-next-create"])
            XCTAssertTrue(waitForField(app).waitForExistence(timeout: 30))
            tapCapsule(app)
            let send = app.buttons.matching(identifier: "workspaces.inlineComposer.send").firstMatch
            XCTAssertTrue(send.waitForExistence(timeout: 5))
            waitForField(app).typeText("summarize today's CI failures")
            send.tap()
            // At rest the capsule's mark goes from the started check to the refusal's warning,
            // one mark at a time (Aziz, 2026-12-14: the two drew over each other mid-swap); the
            // video records the swap.
            XCTAssertTrue(waitGone(send), "the composer closed after the start")
            Thread.sleep(forTimeInterval: 4)
            shoot(app, "\(mode)-7a-refused-at-rest")
            // The refusal comes back after the optimistic start: open the composer to read it.
            let deadline = Date().addingTimeInterval(10)
            let failure = app.descendants(matching: .any).matching(identifier: "workspaces.inlineComposer.failure").firstMatch
            while !failure.exists && Date() < deadline {
                if !send.exists { tapCapsule(app) }
                Thread.sleep(forTimeInterval: 0.5)
            }
            XCTAssertTrue(failure.exists, "the refusal shows under the draft\n\(app.debugDescription)")
            settle()
            shoot(app, "\(mode)-7-error")

            // Sent again, it starts: the warning gives way to the check, then the agent's mark.
            send.tap()
            XCTAssertTrue(waitGone(send), "the composer closed after the second start")
            Thread.sleep(forTimeInterval: 1)
            shoot(app, "\(mode)-7b-started-after-refusal")
            Thread.sleep(forTimeInterval: 3)
            app.terminate()
        }
    }

    /// Send while the Mac's agents are still loading: send turns into a spinner until they come.
    @MainActor
    func testSendingWaitsForTheMacsAgents() {
        for appearance in [XCUIDevice.Appearance.light, .dark] {
            XCUIDevice.shared.appearance = appearance
            let mode = appearance == .dark ? "dark" : "light"
            let app = launch(["-cmux-mobile-task-catalog", "slow"])
            XCTAssertTrue(waitForField(app).waitForExistence(timeout: 30))
            tapCapsule(app)
            let send = app.buttons.matching(identifier: "workspaces.inlineComposer.send").firstMatch
            XCTAssertTrue(send.waitForExistence(timeout: 5))
            waitForField(app).typeText("bump the iOS deployment target")
            send.tap()
            XCTAssertTrue(app.buttons["Starting task"].waitForExistence(timeout: 5), "send shows it is starting\n\(app.debugDescription)")
            settle()
            shoot(app, "\(mode)-8-sending")
            app.terminate()
        }
    }

    /// No Mac offers an agent: the capsule says what to do and opens nothing.
    @MainActor
    func testNoAgentsSaysWhatToDo() {
        for appearance in [XCUIDevice.Appearance.light, .dark] {
            XCUIDevice.shared.appearance = appearance
            let mode = appearance == .dark ? "dark" : "light"
            let app = launch(["-cmux-mobile-no-agents"])
            XCTAssertTrue(waitForField(app).waitForExistence(timeout: 30))
            settle()
            shoot(app, "\(mode)-9-no-agents")
            tapCapsule(app)
            XCTAssertFalse(app.buttons.matching(identifier: "workspaces.inlineComposer.send").firstMatch.waitForExistence(timeout: 2),
                           "nothing opens without an agent")
            app.terminate()
        }
    }

    /// Attachments: the open card's attach menu offers photos and files, the draft's attachments
    /// show in a strip above its text, one removes with its corner button, and at rest the capsule
    /// keeps a count of them (Aziz, 2026-12-14). The system pickers run outside the app, so the
    /// draft's photos and files come from the DEBUG `CMUX_MOBILE_TASK_DRAFT_IMAGES|FILES` hooks.
    @MainActor
    func testAttachmentsShowInTheCardAndAsACountAtRest() {
        for appearance in [XCUIDevice.Appearance.light, .dark] {
            XCUIDevice.shared.appearance = appearance
            let mode = appearance == .dark ? "dark" : "light"
            let app = launch(environment: ["CMUX_MOBILE_TASK_DRAFT_IMAGES": "2", "CMUX_MOBILE_TASK_DRAFT_FILES": "2"])
            XCTAssertTrue(waitForField(app).waitForExistence(timeout: 30))
            let count = app.descendants(matching: .any).matching(identifier: "workspaces.inlineComposer.attachmentCount").firstMatch
            XCTAssertTrue(count.waitForExistence(timeout: 5), "the capsule counts the draft's attachments at rest\n\(app.debugDescription)")
            settle()
            shoot(app, "\(mode)-10-rest-with-attachments")

            tapCapsule(app)
            let attach = app.buttons.matching(identifier: "workspaces.inlineComposer.attach").firstMatch
            XCTAssertTrue(attach.waitForExistence(timeout: 5), "the open card's attach button\n\(app.debugDescription)")
            // Each attachment has its remove button: two photos, a file and a video.
            let photos = app.buttons.matching(NSPredicate(format: "label == 'Remove photo'"))
            XCTAssertTrue(waitUntil { photos.count == 2 }, "both photos in the strip: \(photos.count)\n\(app.debugDescription)")
            XCTAssertTrue(app.buttons["Remove design-spec.pdf"].exists, "the file in the strip\n\(app.debugDescription)")
            XCTAssertTrue(app.buttons["Remove screen-recording.mov"].exists, "the video in the strip")
            waitForField(app).typeText("match this design")
            settle()
            shoot(app, "\(mode)-11-open-with-attachments")

            app.buttons["Remove photo"].firstMatch.tap()
            XCTAssertTrue(waitUntil { photos.count == 1 }, "the photo is removed")

            attach.tap()
            XCTAssertTrue(app.buttons["Photos & Videos"].waitForExistence(timeout: 5), "the attach menu offers photos and videos\n\(app.debugDescription)")
            // By id: off on a simulator (no camera), its label also carries "No camera on this device".
            XCTAssertTrue(app.buttons.matching(identifier: "workspaces.inlineComposer.attach.camera").firstMatch.exists,
                          "the camera\n\(app.debugDescription)")
            XCTAssertTrue(app.buttons.matching(identifier: "workspaces.inlineComposer.attach.files").firstMatch.exists, "and files")
            settle()
            shoot(app, "\(mode)-12-attach-menu")
            // Dismissing the menu leaves the composer open.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15)).tap()
            XCTAssertTrue(app.buttons.matching(identifier: "workspaces.inlineComposer.send").firstMatch.waitForExistence(timeout: 5))
            app.terminate()
        }
    }

    /// Every file kind's tile (PDF, video, text, code, sheet, archive) beside a photo, its remove
    /// buttons inside each attachment, captured at the strip's start and scrolled to its end.
    @MainActor
    func testAttachmentStripShowsEachFileKind() {
        for appearance in [XCUIDevice.Appearance.light, .dark] {
            XCUIDevice.shared.appearance = appearance
            let mode = appearance == .dark ? "dark" : "light"
            let app = launch(environment: ["CMUX_MOBILE_TASK_DRAFT_IMAGES": "1", "CMUX_MOBILE_TASK_DRAFT_FILES": "6"])
            XCTAssertTrue(waitForField(app).waitForExistence(timeout: 30))
            tapCapsule(app)
            let strip = app.descendants(matching: .any).matching(identifier: "workspaces.inlineComposer.attachments").firstMatch
            XCTAssertTrue(strip.waitForExistence(timeout: 5), "the strip\n\(app.debugDescription)")
            XCTAssertTrue(app.buttons["Remove assets.zip"].exists, "the sixth file in the strip\n\(app.debugDescription)")
            settle()
            shoot(app, "\(mode)-13-file-kinds-start")
            strip.swipeLeft()
            strip.swipeLeft()
            settle()
            shoot(app, "\(mode)-14-file-kinds-end")
            app.terminate()
        }
    }

    /// The model chip names the model the task runs (not the agent), with the agent's own mark;
    /// its menu lists each agent's models, and picking another agent's model switches both.
    @MainActor
    func testModelChipNamesTheModelAndSwitchesAgents() {
        for appearance in [XCUIDevice.Appearance.light, .dark] {
            XCUIDevice.shared.appearance = appearance
            let mode = appearance == .dark ? "dark" : "light"
            let app = launch()
            XCTAssertTrue(waitForField(app).waitForExistence(timeout: 30))
            tapCapsule(app)
            let chip = app.buttons.matching(identifier: "workspaces.inlineComposer.agent").firstMatch
            XCTAssertTrue(chip.waitForExistence(timeout: 5), "the model chip\n\(app.debugDescription)")
            XCTAssertTrue(waitFor(chip, label: "Model, Opus 5.5"), "the Mac's default model, by name: \(chip.label)")
            settle()
            shoot(app, "\(mode)-15-model-chip")

            chip.tap()
            // A row's label may carry its subtitle (the model it starts on): match the agent's name.
            let codex = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Codex'")).firstMatch
            XCTAssertTrue(codex.waitForExistence(timeout: 5), "each agent in the menu\n\(app.debugDescription)")
            XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Claude Code'")).firstMatch.exists,
                          "Claude Code in the menu")
            settle()
            shoot(app, "\(mode)-16-model-menu")
            codex.tap()
            let astra = app.buttons["GPT-6 Astra"].firstMatch
            XCTAssertTrue(astra.waitForExistence(timeout: 5), "Codex's models\n\(app.debugDescription)")
            settle()
            shoot(app, "\(mode)-17-model-submenu")
            astra.tap()
            XCTAssertTrue(waitFor(chip, label: "Model, GPT-6 Astra"), "the picked model: \(chip.label)")
            settle()
            shoot(app, "\(mode)-18-model-picked")
            app.terminate()
        }
    }

    /// The effort sits right of the model, its level alone ("High"); a tap lists the model's levels
    /// and the pick shows at once. Codex's model has its own levels.
    @MainActor
    func testEffortSitsBesideTheModelAndChangesTheLevel() {
        for appearance in [XCUIDevice.Appearance.light, .dark] {
            XCUIDevice.shared.appearance = appearance
            let mode = appearance == .dark ? "dark" : "light"
            let app = launch()
            XCTAssertTrue(waitForField(app).waitForExistence(timeout: 30))
            tapCapsule(app)
            let model = app.buttons.matching(identifier: "workspaces.inlineComposer.agent").firstMatch
            let effort = app.buttons.matching(identifier: "workspaces.inlineComposer.effort").firstMatch
            XCTAssertTrue(effort.waitForExistence(timeout: 10), "the effort chip\n\(app.debugDescription)")
            XCTAssertTrue(waitFor(effort, label: "Effort, High"), "Opus 5.5's default level: \(effort.label)")
            XCTAssertGreaterThan(effort.frame.minX, model.frame.maxX - 1, "right of the model, not over it")
            settle()
            shoot(app, "\(mode)-22-effort-chip")
            effort.tap()
            let max = app.buttons["Max"].firstMatch
            XCTAssertTrue(max.waitForExistence(timeout: 5), "the model's levels\n\(app.debugDescription)")
            settle()
            shoot(app, "\(mode)-23-effort-menu")
            max.tap()
            XCTAssertTrue(waitFor(effort, label: "Effort, Max"), "the picked level: \(effort.label)")
            XCTAssertTrue(waitFor(model, label: "Model, Opus 5.5"), "the model stays: \(model.label)")
            settle()
            shoot(app, "\(mode)-24-effort-picked")
            app.terminate()
        }
    }

    /// Settings > Composer offers what the Workspaces composer starts: Agent chat by default.
    @MainActor
    func testSettingsComposerOffersTheNewTaskLaunch() {
        for appearance in [XCUIDevice.Appearance.light, .dark] {
            XCUIDevice.shared.appearance = appearance
            let mode = appearance == .dark ? "dark" : "light"
            XCUIDevice.shared.orientation = .portrait
            let app = XCUIApplication()
            app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
            app.launchArguments += ["-cmux-mobile-tab", "settings", "-cmux-mobile-settings-page", "composer",
                                    "-cmux-mobile-no-restore", "-cmuxMobile.settings.newTaskLaunch", "chat"]
            app.launch()
            app.passFirstRunSetup()
            let row = app.descendants(matching: .any).matching(identifier: "settings.composer.newTaskLaunch").firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 20), "New tasks start\n\(app.debugDescription)")
            XCTAssertTrue(app.staticTexts["Agent chat"].firstMatch.exists || row.label.contains("Agent chat") || (row.value as? String) == "Agent chat",
                          "Agent chat by default: \(row.label) \(String(describing: row.value))")
            settle()
            shoot(app, "\(mode)-25-settings-new-task-launch")
            app.terminate()
        }
    }

    /// The folder chip lists the Mac's recent folders and Browse Folders…, which opens the Mac's
    /// folders with one button, Use This Folder: the folder on screen becomes the task's, and the
    /// composer is still open with the draft when the browser closes.
    @MainActor
    func testFolderChipBrowsesTheMacsFolders() {
        for appearance in [XCUIDevice.Appearance.light, .dark] {
            XCUIDevice.shared.appearance = appearance
            let mode = appearance == .dark ? "dark" : "light"
            let app = launch(["-cmux-mobile-reset-folder-access", "-cmux-mobile-folders-choice", "allow"])
            XCTAssertTrue(waitForField(app).waitForExistence(timeout: 30))
            tapCapsule(app)
            waitForField(app).typeText("Fix the flaky test")
            let chip = app.buttons.matching(identifier: "workspaces.inlineComposer.folder").firstMatch
            XCTAssertTrue(chip.waitForExistence(timeout: 5), "the folder chip\n\(app.debugDescription)")
            chip.tap()
            let browse = app.buttons.matching(identifier: "workspaces.inlineComposer.browseFolders").firstMatch
            XCTAssertTrue(browse.waitForExistence(timeout: 5), "Browse Folders… in the folder menu\n\(app.debugDescription)")
            settle()
            shoot(app, "\(mode)-19-folder-menu")
            browse.tap()

            let developer = app.descendants(matching: .any).matching(identifier: "folders.row.Developer").firstMatch
            XCTAssertTrue(developer.waitForExistence(timeout: 15), "the Mac's home folder\n\(app.debugDescription)")
            let use = app.buttons.matching(identifier: "folders.choose").firstMatch
            XCTAssertTrue(use.exists, "Use This Folder, not New Terminal")
            XCTAssertFalse(app.buttons.matching(identifier: "folders.open").firstMatch.exists, "no New Terminal while choosing")
            developer.tap()
            let cmux = app.descendants(matching: .any).matching(identifier: "folders.row.cmux").firstMatch
            XCTAssertTrue(cmux.waitForExistence(timeout: 10), "~/Developer\n\(app.debugDescription)")
            cmux.tap()
            XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "folders.row.Packages").firstMatch.waitForExistence(timeout: 10),
                          "~/Developer/cmux\n\(app.debugDescription)")
            settle()
            shoot(app, "\(mode)-20-folder-browser")
            app.buttons.matching(identifier: "folders.choose").firstMatch.tap()

            XCTAssertTrue(waitGone(app.descendants(matching: .any).matching(identifier: "folders.sheet").firstMatch, timeout: 10),
                          "the browser closed")
            XCTAssertTrue(waitFor(chip, label: "Folder, cmux"), "the chosen folder: \(chip.label)")
            XCTAssertEqual(waitForField(app).value as? String, "Fix the flaky test", "the draft is still there")
            settle()
            shoot(app, "\(mode)-21-folder-chosen")
            app.terminate()
        }
    }

    // MARK: Helpers

    @MainActor
    private func waitFor(_ element: XCUIElement, label: String) -> Bool {
        let matched = NSPredicate(format: "label == %@", label)
        return XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: matched, object: element)], timeout: 10) == .completed
    }

    @MainActor
    private func launch(_ extra: [String] = [], environment: [String: String] = [:]) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment.merge(environment) { _, new in new }
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore"] + extra
        app.launch()
        app.passFirstRunSetup()
        return app
    }

    @MainActor
    private func waitForField(_ app: XCUIApplication) -> XCUIElement {
        let id = "workspaces.inlineComposer.field"
        let view = app.textViews.matching(identifier: id).firstMatch
        return view.exists ? view : app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    @MainActor
    private func tapCapsule(_ app: XCUIApplication) {
        let card = app.descendants(matching: .any).matching(identifier: "workspaces.inlineComposer").firstMatch
        if card.exists { card.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() } else { waitForField(app).tap() }
    }

    @MainActor
    private func cardFrame(_ app: XCUIApplication) -> CGRect {
        app.descendants(matching: .any).matching(identifier: "workspaces.inlineComposer").firstMatch.frame
    }

    @MainActor
    private func waitGone(_ element: XCUIElement, timeout: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while element.exists && Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
        return !element.exists
    }

    /// The morph and the keyboard settle in under half a second.
    private func waitUntil(timeout: TimeInterval = 5, _ check: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !check() && Date() < deadline { Thread.sleep(forTimeInterval: 0.2) }
        return check()
    }

    private func settle() { Thread.sleep(forTimeInterval: 0.8) }

    @MainActor
    private func shoot(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "inline-composer-\(name)"
        shot.lifetime = .keepAlways
        add(shot)
    }
}
