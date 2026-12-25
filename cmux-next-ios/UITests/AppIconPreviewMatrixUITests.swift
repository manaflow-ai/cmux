import XCTest

/// Settings > Appearance > App Icon, every tile as drawn: each icon selected and not, light and dark, at every text
/// size. Proof only, not in a flow (about 15 minutes): `appicon-matrix-<look>-<size>-<icon>-<state>`
/// attachments, one per tile, plus the page (`appicon-matrix-<look>-<size>-page`).
final class AppIconPreviewMatrixUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    static let sizes: [(String, String)] = [
        ("XS", "UICTContentSizeCategoryXS"), ("S", "UICTContentSizeCategoryS"), ("M", "UICTContentSizeCategoryM"),
        ("L", "UICTContentSizeCategoryL"), ("XL", "UICTContentSizeCategoryXL"), ("XXL", "UICTContentSizeCategoryXXL"),
        ("XXXL", "UICTContentSizeCategoryXXXL"), ("AX1", "UICTContentSizeCategoryAccessibilityM"),
        ("AX2", "UICTContentSizeCategoryAccessibilityL"), ("AX3", "UICTContentSizeCategoryAccessibilityXL"),
        ("AX4", "UICTContentSizeCategoryAccessibilityXXL"), ("AX5", "UICTContentSizeCategoryAccessibilityXXXL"),
    ]

    @MainActor func testMatrixLight() { matrix("light") }
    @MainActor func testMatrixDark() { matrix("dark") }

    @MainActor private func matrix(_ look: String) {
        for (size, category) in Self.sizes {
            let app = XCUIApplication()
            app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
            app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                    "-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "settings",
                                    "-cmuxMobile.settings.appearance", look, "-cmux-mobile-settings-page", "appearance",
                                    "-UIPreferredContentSizeCategoryName", category]
            app.launch()
            app.passFirstRunSetup()
            XCTAssertTrue(app.navigationBars["Appearance"].waitForExistence(timeout: 60), "\(look) \(size): Appearance page")
            pause(1)
            attach(app.screenshot(), "\(look)-\(size)-page")
            var unselected = Set<String>()
            func takeUnselected() {
                for name in AppIconPickerUITests.choices where !unselected.contains(name) {
                    let tile = reveal(app, name)
                    if tile.exists, !tile.isSelected {
                        attach(tile.screenshot(), "\(look)-\(size)-\(name)-unselected")
                        unselected.insert(name)
                    }
                }
            }
            takeUnselected()
            // AppIcon (Automatic) last: the next size starts from it again.
            for name in AppIconPickerUITests.choices {
                pick(app, name)
                let tile = reveal(app, name)
                XCTAssertTrue(tile.isSelected, "\(look) \(size): \(name) is not chosen")
                attach(tile.screenshot(), "\(look)-\(size)-\(name)-selected")
                if unselected.count < AppIconPickerUITests.choices.count { takeUnselected() }
            }
            app.terminate()
        }
    }

    /// The tile, scrolled on screen (one per row at accessibility sizes).
    @MainActor private func reveal(_ app: XCUIApplication, _ name: String) -> XCUIElement {
        let tile = app.buttons["settings.appIcon.\(name)"]
        _ = tile.waitForExistence(timeout: 5)
        let window = app.windows.firstMatch.frame
        for _ in 0..<8 {
            let frame = tile.frame
            if tile.isHittable, frame.minY >= window.minY + 100, frame.maxY <= window.maxY - 100 { break }
            if frame.midY > window.midY { app.swipeUp(velocity: .slow) } else { app.swipeDown(velocity: .slow) }
            pause(0.5)
        }
        return tile
    }

    /// Tap a tile and accept iOS's "You have changed the icon" alert.
    @MainActor private func pick(_ app: XCUIApplication, _ name: String) {
        let button = reveal(app, name)
        XCTAssertTrue(button.exists, "no tile \(name)")
        button.tap()
        let ok = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["OK"]
        if ok.waitForExistence(timeout: 5) { ok.tap() }
        pause(1)
    }

    private func attach(_ screenshot: XCUIScreenshot, _ name: String) {
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = "appicon-matrix-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
