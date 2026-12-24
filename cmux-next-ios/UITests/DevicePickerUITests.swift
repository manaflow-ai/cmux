import XCTest

/// The Workspaces composer's device picker (Aziz, 2026-12-22: "Bring back the device picker"): a chip
/// after the folder's that is there with one Mac, with several and with the others offline. An offline
/// Mac is listed as offline and can't be picked; the task goes to the picked Mac or, while that one is
/// away, to none. Every state is saved in light and dark, on whichever device the run picks.
final class DevicePickerUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
    }

    @MainActor
    func testOneMacStillShowsThePicker() {
        inBothAppearances { mode in
            let app = launch(["-cmux-mobile-mock-one-mac"])
            shoot("\(mode)-1-one-mac-keyboard-down")
            let picker = open(app)
            XCTAssertEqual(picker.label, "Mac, Aziz's Mac Studio")
            shoot("\(mode)-2-one-mac")
            picker.tap()
            XCTAssertTrue(row(app, "mac-studio").waitForExistence(timeout: 5), "the one Mac in the menu\n\(app.debugDescription)")
            settle()
            shoot("\(mode)-3-one-mac-menu")
            app.terminate()
        }
    }

    @MainActor
    func testAnOfflineMacIsListedAsOfflineAndCannotBePicked() {
        inBothAppearances { mode in
            let app = launch()
            let picker = open(app)
            shoot("\(mode)-4-other-mac-offline")
            picker.tap()
            let offline = row(app, "mbp")
            XCTAssertTrue(offline.waitForExistence(timeout: 5), "the offline Mac in the menu\n\(app.debugDescription)")
            XCTAssertTrue(offline.label.contains("Offline"), "it says it is offline: \(offline.label)")
            XCTAssertFalse(offline.isEnabled, "an offline Mac can't be picked")
            XCTAssertTrue(row(app, "mac-studio").isEnabled)
            settle()
            shoot("\(mode)-5-offline-mac-menu")
            app.terminate()
        }
    }

    @MainActor
    func testPickingAMacSendsTheTaskThere() {
        inBothAppearances { mode in
            let app = launch(["-cmux-mobile-mock-second-mac"])
            let picker = open(app)
            picker.tap()
            XCTAssertTrue(row(app, "mbp").waitForExistence(timeout: 5), "both Macs in the menu\n\(app.debugDescription)")
            settle()
            shoot("\(mode)-6-several-macs-menu")
            row(app, "mbp").tap()
            XCTAssertTrue(waitFor(picker, label: "Mac, MacBook Pro"), "the picked Mac: \(picker.label)")
            field(app).typeText("fix the flaky reconnect test")
            settle()
            shoot("\(mode)-7-picked")

            // Closed, the capsule keeps the draft; open again, the pick is still there.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
            XCTAssertTrue(picker.waitForNonExistence(timeout: 5), "the composer closed")
            settle()
            shoot("\(mode)-8-picked-keyboard-down")
            _ = open(app)
            XCTAssertEqual(picker.label, "Mac, MacBook Pro")

            send(app).tap()
            XCTAssertTrue(app.navigationBars["Workspaces"].waitForNonExistence(timeout: 15), "the new workspace opened\n\(app.debugDescription)")
            settle()
            shoot("\(mode)-9-started")
            app.terminate()
        }
    }

    @MainActor
    func testThePickedMacGoingAwayKeepsTheTaskFromAnotherMac() {
        inBothAppearances { mode in
            let app = launch(["-cmux-mobile-mock-second-mac", "-cmux-mobile-mock-picked-mac-drops", "4"])
            let picker = open(app)
            field(app).typeText("fix the flaky reconnect test")
            picker.tap()
            XCTAssertTrue(row(app, "mbp").waitForExistence(timeout: 5))
            row(app, "mbp").tap()
            XCTAssertTrue(waitFor(picker, label: "Mac, MacBook Pro, Offline · Asleep"), "the chip says it went offline: \(picker.label)")
            settle()
            shoot("\(mode)-10-picked-went-offline")
            send(app).tap()
            let failure = app.descendants(matching: .any).matching(identifier: "workspaces.inlineComposer.failure").firstMatch
            XCTAssertTrue(failure.waitForExistence(timeout: 5), "the start is refused\n\(app.debugDescription)")
            XCTAssertTrue(app.navigationBars["Workspaces"].exists, "no workspace opened on another Mac")
            settle()
            shoot("\(mode)-11-offline-refused")
            app.terminate()
        }
    }

    // MARK: Helpers

    @MainActor
    private func inBothAppearances(_ body: @MainActor (String) -> Void) {
        for appearance in [XCUIDevice.Appearance.light, .dark] {
            XCUIDevice.shared.appearance = appearance
            body(appearance == .dark ? "dark" : "light")
        }
    }

    @MainActor
    private func launch(_ extra: [String] = []) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore", "-cmux-mobile-fresh-task-setup"] + extra
        app.launch()
        app.passFirstRunSetup()
        XCTAssertTrue(field(app).waitForExistence(timeout: 30), "the inline composer\n\(app.debugDescription)")
        settle()
        return app
    }

    /// Opens the composer and gives its device picker, which must be there in every state.
    @MainActor
    private func open(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "workspaces.inlineComposer").firstMatch
            .coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let picker = app.buttons.matching(identifier: "workspaces.inlineComposer.mac").firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 5), "the device picker\n\(app.debugDescription)")
        let folder = app.buttons.matching(identifier: "workspaces.inlineComposer.folder").firstMatch
        XCTAssertTrue(folder.exists, "the folder beside it")
        settle()
        XCTAssertLessThanOrEqual(folder.frame.maxX, picker.frame.minX, "the device picker comes after the folder")
        return picker
    }

    @MainActor
    private func row(_ app: XCUIApplication, _ mac: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "workspaces.inlineComposer.mac.\(mac)").firstMatch
    }

    @MainActor
    private func send(_ app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(identifier: "workspaces.inlineComposer.send").firstMatch
    }

    @MainActor
    private func field(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "workspaces.inlineComposer.field").firstMatch
    }

    @MainActor
    private func waitFor(_ element: XCUIElement, label: String) -> Bool {
        let matched = NSPredicate(format: "label == %@", label)
        return XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: matched, object: element)], timeout: 12) == .completed
    }

    /// The morph, the keyboard and a menu settle in under half a second.
    private func settle() { Thread.sleep(forTimeInterval: 0.8) }

    @MainActor
    private func shoot(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "device-picker-\(name)"
        shot.lifetime = .keepAlways
        add(shot)
    }
}
