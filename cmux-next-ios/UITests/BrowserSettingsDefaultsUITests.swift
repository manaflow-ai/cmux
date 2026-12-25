import UIKit
import XCTest

/// Settings → Browser on a fresh install (`BrowserSignInDemoRoot`'s `settings` scene, a defaults
/// domain of its own with no saved choice): Open New Pages has Automatic checked (Aziz, 2026-12-17),
/// and Remove All Sign-ins from Macs and a Mac's Remove Sign-ins draw in the system's destructive red
/// (Aziz, 2026-12-17), as their confirmations' buttons do. XCUITest exposes no button role, so the red
/// is read from the buttons' own pixels. Settings' Sign out row is red as well, but setup's Sign out
/// link is not: it draws in the label color (Aziz, 2026-12-18: red only in Settings). Light and dark;
/// every state is an attachment.
final class BrowserSettingsDefaultsUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    @MainActor
    func testAFreshInstallOpensNewPagesAutomatically() {
        for look in ["light", "dark"] {
            let app = launch(look)
            let automatic = app.buttons["settings.browser.openDefault.automatic"]
            XCTAssertTrue(automatic.waitForExistence(timeout: 30), "\(look): Open New Pages\n\(app.debugDescription)")
            pause(0.8)
            attach(app, "fresh-install-automatic-\(look)")
            XCTAssertTrue(automatic.isSelected, "\(look): a fresh install has Automatic checked")
            XCTAssertFalse(app.buttons["settings.browser.openDefault.phone"].isSelected, "\(look): not Always on iPhone")
            XCTAssertFalse(app.buttons["settings.browser.openDefault.stream"].isSelected, "\(look): not Always Stream")
            XCTAssertTrue(app.staticTexts["How Automatic Decides"].exists, "\(look): Automatic's rules show under it")
            app.terminate()
        }
    }

    @MainActor
    func testRemoveButtonsAreDestructiveRed() {
        for look in ["light", "dark"] {
            let app = launch(look)
            let removeAll = app.buttons["settings.browser.signIns.removeAll"]
            for _ in 0..<6 where !(removeAll.exists && removeAll.isHittable) { app.swipeUp() }
            XCTAssertTrue(removeAll.waitForExistence(timeout: 20), "\(look): a Mac keeps sign-ins here\n\(app.debugDescription)")
            pause(0.8)
            attach(app, "remove-all-red-\(look)")
            let allRed = Self.redPixels(removeAll)
            XCTAssertGreaterThan(allRed, 40, "\(look): Remove All Sign-ins from Macs draws in red (\(allRed) red pixels)")

            let row = app.buttons["settings.browser.signIns.mac.demo-signin-mac"]
            for _ in 0..<6 where !(row.exists && row.isHittable) { app.swipeDown() }
            XCTAssertTrue(row.waitForExistence(timeout: 10), "\(look): the Mac's row")
            row.tap()
            let remove = app.buttons["settings.browser.signIns.remove"]
            XCTAssertTrue(remove.waitForExistence(timeout: 10), "\(look): the Mac's Remove Sign-ins\n\(app.debugDescription)")
            XCTAssertTrue(remove.isEnabled, "\(look): the Mac's pages keep sign-ins here")
            pause(0.8)
            attach(app, "mac-remove-red-\(look)")
            let red = Self.redPixels(remove)
            XCTAssertGreaterThan(red, 40, "\(look): Remove Sign-ins draws in red (\(red) red pixels)")
            app.terminate()
        }
    }

    @MainActor
    func testSetupSignOutDrawsInTheLabelColor() {
        for look in ["light", "dark"] {
            XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
            let app = XCUIApplication()
            app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
            app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                    "-cmuxMobile.setupComplete", "NO", "-cmux-mobile-setup-step", "pairMac",
                                    "-cmuxMobile.settings.appearance", look]
            app.launch()
            let signOut = app.descendants(matching: .any)["setup.sign-out"].firstMatch
            XCTAssertTrue(signOut.waitForExistence(timeout: 30), "\(look): setup's Sign out\n\(app.debugDescription)")
            for _ in 0..<6 where !signOut.isHittable { app.swipeUp() }
            pause(0.8)
            attach(app, "setup-sign-out-label-\(look)")
            let red = Self.redPixels(signOut)
            XCTAssertLessThan(red, 3, "\(look): setup's Sign out is not red (\(red) red pixels)")
            let label = Self.labelPixels(signOut, dark: look == "dark")
            XCTAssertGreaterThan(label, 10, "\(look): setup's Sign out draws in the label color (\(label) label pixels)")
            app.terminate()
        }
    }

    @MainActor
    func testSettingsSignOutIsDestructiveRed() {
        for look in ["light", "dark"] {
            XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
            let app = XCUIApplication()
            app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
            app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                    "-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "settings",
                                    "-cmuxMobile.settings.appearance", look]
            app.launch()
            let choose = app.scrollViews["setup.teams.choose"]
            if choose.waitForExistence(timeout: 3), app.buttons["Manaflow"].exists { app.buttons["Manaflow"].tap() }
            // Sign out is Settings' last row, below the fold: the list loads it once scrolled to.
            XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 40), "\(look): Settings\n\(app.debugDescription)")
            let signOut = app.buttons["settings.logout"]
            for _ in 0..<12 where !(signOut.exists && signOut.isHittable) { app.windows.firstMatch.swipeUp() }
            XCTAssertTrue(signOut.waitForExistence(timeout: 10), "\(look): Settings' Sign out\n\(app.debugDescription)")
            pause(0.8)
            attach(app, "settings-sign-out-red-\(look)")
            let red = Self.redPixels(signOut)
            XCTAssertGreaterThan(red, 40, "\(look): Settings' Sign out draws in red (\(red) red pixels)")
            app.terminate()
        }
    }

    // MARK: Helpers

    @MainActor private func launch(_ look: String) -> XCUIApplication {
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        // No `-cmuxMobile.settings.browserOpenDefault`: the scene's store has never saved a choice.
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                                "-cmux-mobile-browser-signin", "settings", "-cmux-mobile-signin-macs", "1",
                                "-cmux-mobile-signin-stored", "-cmuxMobile.settings.appearance", look]
        app.launch()
        return app
    }

    /// How many of the element's pixels are red: the destructive role's system red (light 255,56,60;
    /// dark 255,66,69) or the theme's red text (light 215,0,21). The app's tint and label colors have none.
    @MainActor private static func redPixels(_ element: XCUIElement) -> Int {
        countPixels(element) { r, g, b in r > 190 && g < 120 && b < 120 }
    }

    /// How many of the element's pixels are the theme's label color: black in light, white in dark.
    /// The footer's secondary text (`label2`, 60% alpha) blends to mid grey and does not count.
    @MainActor private static func labelPixels(_ element: XCUIElement, dark: Bool) -> Int {
        countPixels(element) { r, g, b in dark ? (r > 225 && g > 225 && b > 225) : (r < 40 && g < 40 && b < 40) }
    }

    @MainActor private static func countPixels(_ element: XCUIElement, _ matches: (UInt8, UInt8, UInt8) -> Bool) -> Int {
        guard let cg = element.screenshot().image.cgImage else { return 0 }
        let width = cg.width, height = cg.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return 0 }
        var count = 0
        for i in stride(from: 0, to: pixels.count, by: 4) where matches(pixels[i], pixels[i + 1], pixels[i + 2]) {
            count += 1
        }
        return count
    }

    @MainActor private func pause(_ seconds: TimeInterval) {
        let wait = XCTestExpectation(description: "settle")
        wait.isInverted = true
        _ = XCTWaiter.wait(for: [wait], timeout: seconds)
    }

    @MainActor private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "browser-settings-\(name)"
        shot.lifetime = .keepAlways
        add(shot)
    }
}
