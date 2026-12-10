import XCTest

/// Aziz, 2026-12-09: "the app opened with the Chief tab focused, I tried switching tabs but nothing
/// was moving", right after a cold launch. A cold launch lands on Chief (the shell's first tab);
/// these tap each tab as soon as the bar is there and require each tap to switch within a second.
/// Every 100 ms of the first seconds the tab bar probe (`shell.tabbar.probe`: drawn, takes touches,
/// held by a press) is attached, so a bar drawn but taking no touches shows in the run's evidence.
final class LaunchChiefTabSwitchUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    /// The launch restores nothing: Chief, its conversation, nothing pushed.
    @MainActor
    func testTabsSwitchRightAfterAColdLaunchOnChief() {
        run(restores: false)
    }

    /// The launch restores what the last run had open, as the person's own launch does.
    @MainActor
    func testTabsSwitchRightAfterARestoringLaunchOnChief() {
        run(restores: true)
    }

    @MainActor
    private func run(restores: Bool) {
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = .dark
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-tabbar-probe",
                                "-cmuxMobile.setupComplete", "YES", "-cmuxMobile.settings.appearance", "dark",
                                "-cmuxMobile.chief.aiSharingConsent", "YES"]
        if !restores { app.launchArguments.append("-cmux-mobile-no-restore") }
        let launched = Date()
        app.launch()
        app.passFirstRunSetup()

        var samples: [String] = []
        func sample(_ note: String) {
            let probe = app.descendants(matching: .any)["shell.tabbar.probe"].firstMatch
            let value = probe.exists ? (probe.value as? String ?? "?") : "no-probe"
            samples.append(String(format: "%6.2fs %@ %@", Date().timeIntervalSince(launched), note, value))
        }

        let bar = app.tabBars.firstMatch
        let deadline = Date().addingTimeInterval(20)
        while !bar.exists, Date() < deadline { sample("wait-bar"); pause(0.1) }
        XCTAssertTrue(bar.exists, "no tab bar 20 s after launch\n\(app.debugDescription)")
        sample("bar")
        XCTAssertTrue(bar.buttons["Chief"].isSelected, "a cold launch is on Chief")

        for label in ["Workspaces", "Settings", "Chief", "Workspaces", "Chief"] {
            let button = bar.buttons[label].firstMatch
            sample("before-\(label)")
            button.tap()
            var switched = false
            let until = Date().addingTimeInterval(1)
            repeat {
                if button.isSelected { switched = true; break }
                sample("after-\(label)")
                pause(0.1)
            } while Date() < until
            sample(switched ? "switched-\(label)" : "STUCK-\(label)")
            XCTAssertTrue(switched, "\(restores ? "restoring" : "cold") launch: \(label) was not selected 1 s after its tap\n"
                          + samples.suffix(12).joined(separator: "\n"))
            pause(0.4)
        }

        let text = XCTAttachment(string: samples.joined(separator: "\n"))
        text.name = "tabbar-probe-\(restores ? "restoring" : "cold")"
        text.lifetime = .keepAlways
        add(text)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "end-\(restores ? "restoring" : "cold")"
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "settle")], timeout: seconds)
    }
}
