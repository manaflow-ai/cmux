import XCTest

/// Verifies read-only composer machine chip parity (Mac `#71655`, `#72473`, `#72483`):
/// started chat chip states (no green dot when ready; steady yellow/grey/red dot otherwise),
/// minimal Cloud machine card with specs, Load/Memory/Disk meters when awake, Wake machine when
/// asleep, no stale pre-sleep meters, raw ID suppression, and no host-to-cloud moves per SECURITY.md.
final class ComposerMachineChipUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor
    func testCloudAwakeCardAndMeters() {
        let app = launch(demo: "machine-chip-cloud-awake")
        defer { app.terminate() }

        let chip = openExpandedComposerAndFindChip(in: app)
        XCTAssertEqual(chip.label, "Machine: atlas-box")
        XCTAssertEqual((chip.value as? String) ?? "", "")

        attachShot("01-chip-cloud-awake", in: .light)
        attachShot("01-chip-cloud-awake", in: .dark)
        XCUIDevice.shared.appearance = .light

        chip.tap()
        let name = app.staticTexts["agentChat.composer.machineCard.name"].firstMatch
        XCTAssertTrue(name.waitForExistence(timeout: 10), "Cloud card opens\n\(app.debugDescription)")
        XCTAssertEqual(name.label, "atlas-box")
        XCTAssertTrue(app.staticTexts["agentChat.composer.machineCard.specs"].exists)
        let status = app.descendants(matching: .any)["agentChat.composer.machineCard.status"].firstMatch
        XCTAssertTrue(status.exists)
        XCTAssertTrue(status.label.contains("Awake") || app.staticTexts["Awake"].exists)

        XCTAssertTrue(app.descendants(matching: .any)["agentChat.composer.machineCard.meter.load"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["agentChat.composer.machineCard.meter.memory"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["agentChat.composer.machineCard.meter.disk"].exists)
        XCTAssertFalse(app.buttons["agentChat.composer.machineCard.wake"].exists)
        assertNoHostToCloudMoves(in: app)

        attachShot("02-card-cloud-awake", in: .light)
        attachShot("02-card-cloud-awake", in: .dark)
    }

    @MainActor
    func testCloudAsleepWakeStaysOpenThenWakes() {
        let app = launch(demo: "machine-chip-cloud-asleep")
        defer { app.terminate() }

        let chip = openExpandedComposerAndFindChip(in: app)
        XCTAssertTrue(chip.label.contains("Asleep"), "Asleep chip label: \(chip.label)")
        chip.tap()

        let wake = app.buttons["agentChat.composer.machineCard.wake"].firstMatch
        XCTAssertTrue(wake.waitForExistence(timeout: 10), "Wake machine appears when asleep\n\(app.debugDescription)")
        XCTAssertTrue(app.staticTexts["Asleep"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["agentChat.composer.machineCard.meter.load"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["agentChat.composer.machineCard.meter.memory"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["agentChat.composer.machineCard.meter.disk"].exists)
        assertNoHostToCloudMoves(in: app)
        attachShot("03-card-cloud-asleep", in: .light)

        wake.tap()
        let wakingText = app.staticTexts["Waking"].firstMatch
        XCTAssertTrue(wakingText.waitForExistence(timeout: 5), "Card stays open and enters Waking\n\(app.debugDescription)")
        XCTAssertTrue(app.staticTexts["agentChat.composer.machineCard.name"].exists)
        attachShot("04-card-cloud-waking", in: .light)

        let awakeText = app.staticTexts["Awake"].firstMatch
        XCTAssertTrue(awakeText.waitForExistence(timeout: 10), "Machine transitions to Awake\n\(app.debugDescription)")
        XCTAssertTrue(app.descendants(matching: .any)["agentChat.composer.machineCard.meter.memory"].waitForExistence(timeout: 5))
        attachShot("05-card-cloud-woken", in: .light)
    }

    @MainActor
    func testUnreadRawIDSuppressionFailedAndLocalReadOnly() {
        do {
            let app = launch(demo: "machine-chip-cloud-unread")
            defer { app.terminate() }
            let chip = openExpandedComposerAndFindChip(in: app)
            XCTAssertTrue(chip.label.contains("Cloud · 2 vCPU"), "Unexpected raw ID label: \(chip.label)")
            XCTAssertFalse(chip.label.contains("0195f1"))
            chip.tap()
            let unread = app.staticTexts["agentChat.composer.machineCard.unread"].firstMatch
            XCTAssertTrue(unread.waitForExistence(timeout: 10), app.debugDescription)
            attachShot("06-card-cloud-unread", in: .light)
        }

        do {
            let app = launch(demo: "machine-chip-cloud-failed")
            defer { app.terminate() }
            let chip = openExpandedComposerAndFindChip(in: app)
            XCTAssertTrue(chip.label.contains("Failed"), chip.label)
            chip.tap()
            XCTAssertTrue(app.staticTexts["Start quota reached"].waitForExistence(timeout: 10), app.debugDescription)
            attachShot("07-card-cloud-failed", in: .light)
        }

        do {
            let app = launch(demo: "machine-chip-local")
            defer { app.terminate() }
            let chip = openExpandedComposerAndFindChip(in: app)
            XCTAssertEqual(chip.label, "Machine: Studio")
            chip.tap()
            XCTAssertTrue(app.staticTexts["Runs on this Mac"].waitForExistence(timeout: 10), app.debugDescription)
            XCTAssertFalse(app.buttons["agentChat.composer.machineCard.wake"].exists)
            assertNoHostToCloudMoves(in: app)
            attachShot("08-card-local-readonly", in: .light)
        }
    }

    @MainActor
    func testLargeDynamicTypeChipAndCardFit() {
        let app = launch(
            demo: "machine-chip-cloud-asleep",
            extraArgs: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
        )
        defer { app.terminate() }
        let chip = openExpandedComposerAndFindChip(in: app)
        XCTAssertTrue(chip.isHittable)
        attachShot("09-chip-a11y-large", in: .light)
        chip.tap()
        XCTAssertTrue(app.buttons["agentChat.composer.machineCard.wake"].waitForExistence(timeout: 10))
        attachShot("10-card-a11y-large", in: .light)
    }

    // MARK: Helpers

    private func launch(demo: String, extraArgs: [String] = []) -> XCUIApplication {
        XCUIDevice.shared.appearance = .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", demo] + extraArgs
        app.launch()
        return app
    }

    private func openExpandedComposerAndFindChip(in app: XCUIApplication) -> XCUIElement {
        let collapsed = app.buttons["agentChat.composer.collapsed"].firstMatch
        XCTAssertTrue(collapsed.waitForExistence(timeout: 30), "Composer bar did not appear\n\(app.debugDescription)")
        collapsed.tap()

        // Keep the composer expanded (non-whitespace draft keeps collapsedTarget false) while
        // lowering the software keyboard so short simulator heights never occlude the bottom chip.
        let field = app.textViews["chat.composer.field"].firstMatch
        if field.waitForExistence(timeout: 5) {
            field.typeText("check")
            if app.keyboards.firstMatch.exists {
                // Tap empty left-margin transcript space to lower keyboard without hitting any link or card.
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.51)).tap()
                _ = app.keyboards.firstMatch.waitForNonExistence(timeout: 5)
            }
        }

        let chip = app.buttons["agentChat.composer.machine"].firstMatch
        XCTAssertTrue(chip.waitForExistence(timeout: 15), "Composer machine chip did not appear\n\(app.debugDescription)")
        return chip
    }

    private func assertNoHostToCloudMoves(in app: XCUIApplication) {
        XCTAssertFalse(app.buttons["Move to Cloud"].exists)
        XCTAssertFalse(app.buttons["Move to a device"].exists)
        XCTAssertFalse(app.buttons["Continue on"].exists)
    }

    private func attachShot(_ name: String, in appearance: XCUIDevice.Appearance) {
        XCUIDevice.shared.appearance = appearance
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "\(name)-\(appearance == .dark ? "dark" : "light")"
        shot.lifetime = .keepAlways
        add(shot)
    }
}
