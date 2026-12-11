import UIKit
import XCTest

/// Sign out from Settings > Account, above Delete Account, besides the row at the end of Settings.
/// Both rows show the same confirmation ("Sign out of cmux?" with Sign out), and confirming
/// either one ends on the same signed-out screen, Welcome. Cancel keeps the account signed in.
/// Delete Account, below it, has its own red icon (trash) in the same column as Sign out's, so the
/// two labels start at the same x. Runs on the DEBUG mock account; each state is captured in light and dark.
final class AccountSignOutUITests: XCTestCase {
    private static let confirmationTitle = "Sign out of cmux?"

    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
        super.tearDown()
    }

    @MainActor
    func testAccountPageSignsOutWithTheSettingsConfirmation() throws {
        // The Account page in both looks first, before any check, so a build without the row
        // still leaves both frames.
        for look in ["light", "dark"] {
            let app = launch(look, page: "account")
            let delete = app.buttons["settings.deleteAccount"]
            XCTAssertTrue(delete.waitForExistence(timeout: 40), "\(look): Settings > Account shows Delete Account\n\(app.debugDescription)")
            for _ in 0..<6 where !delete.isHittable { app.windows.firstMatch.swipeUp(velocity: .slow) }
            capture("account", look)
            app.terminate()
        }
        for look in ["light", "dark"] {
            let app = launch(look, page: "account")
            defer { app.terminate() }
            XCTAssertTrue(app.navigationBars["Account"].waitForExistence(timeout: 40), "\(look): Settings > Account\n\(app.debugDescription)")
            let delete = app.buttons["settings.deleteAccount"]
            XCTAssertTrue(delete.waitForExistence(timeout: 30), "\(look): Account shows Delete Account")
            for _ in 0..<6 where !delete.isHittable { app.windows.firstMatch.swipeUp(velocity: .slow) }
            let signOut = app.buttons["settings.logout"]
            XCTAssertTrue(signOut.waitForExistence(timeout: 10), "\(look): Account shows Sign out\n\(app.debugDescription)")
            XCTAssertTrue(signOut.isHittable, "\(look): Sign out on Account can be tapped")
            XCTAssertLessThan(signOut.frame.maxY, delete.frame.minY, "\(look): Sign out sits above Delete Account")
            XCTAssertTrue(signOut.label.contains("Sign out"), "\(look): the row reads Sign out, not \(signOut.label)")

            // Cancel keeps the account.
            signOut.tap()
            assertConfirmation(app, look, "account")
            capture("account-confirmation", look)
            // iOS 26 and later draw the dialog as a popover over its row, without a Cancel button:
            // a tap outside it cancels, as a person does.
            let cancel = confirmationButton(app, "Cancel")
            if cancel.exists && cancel.isHittable { cancel.tap() } else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12)).tap() }
            XCTAssertTrue(app.staticTexts[Self.confirmationTitle].waitForNonExistence(timeout: 5), "\(look): Cancel closes the confirmation")
            XCTAssertTrue(app.navigationBars["Account"].exists, "\(look): Cancel leaves Account signed in")

            // Sign out lands on Welcome, as Settings' does.
            signOut.tap()
            assertConfirmation(app, look, "account")
            confirmationButton(app, "Sign out").tap()
            assertSignedOut(app, look, "account")
            capture("account-signed-out", look)
        }
    }

    /// Delete Account shows a red icon in Sign out's icon column, and its label starts where Sign out's does.
    /// Read from the rows' own pixels: the icon is hidden from accessibility, as Sign out's is, and a row is
    /// one button. Each row's red ink falls in runs across x: the icon, then the label.
    @MainActor
    func testDeleteAccountHasAnIconAlignedWithSignOut() throws {
        for look in ["light", "dark"] {
            let app = launch(look, page: "account")
            defer { app.terminate() }
            let delete = app.buttons["settings.deleteAccount"]
            XCTAssertTrue(delete.waitForExistence(timeout: 40), "\(look): Settings > Account shows Delete Account\n\(app.debugDescription)")
            for _ in 0..<6 where !delete.isHittable { app.windows.firstMatch.swipeUp(velocity: .slow) }
            let signOut = app.buttons["settings.logout"]
            XCTAssertTrue(signOut.waitForExistence(timeout: 10), "\(look): Account shows Sign out")
            capture("account-icons", look)
            let deleteRuns = Self.redRuns(delete)
            let signOutRuns = Self.redRuns(signOut)
            let summary = "Delete Account \(deleteRuns), Sign out \(signOutRuns) (pt from each row's leading edge)"
            XCTAssertGreaterThanOrEqual(signOutRuns.count, 2, "\(look): Sign out shows an icon and a label: \(summary)")
            XCTAssertGreaterThanOrEqual(deleteRuns.count, 2, "\(look): Delete Account shows an icon before its label: \(summary)")
            guard deleteRuns.count >= 2, signOutRuns.count >= 2 else { continue }
            // Two different symbols, each centred in the icon column: their centres match, their widths need not.
            let center = { (run: ClosedRange<Double>) in (run.lowerBound + run.upperBound) / 2 }
            XCTAssertEqual(center(deleteRuns[0]), center(signOutRuns[0]), accuracy: 1.5,
                           "\(look): Delete Account's icon is centred in Sign out's icon column: \(summary)")
            XCTAssertLessThan(deleteRuns[0].upperBound, deleteRuns[1].lowerBound - 8,
                              "\(look): Delete Account's icon stays in the icon column, clear of its label: \(summary)")
            XCTAssertEqual(deleteRuns[1].lowerBound, signOutRuns[1].lowerBound, accuracy: 1.5,
                           "\(look): Delete Account's label starts where Sign out's does: \(summary)")
        }
    }

    /// The x ranges (points from the element's leading edge) of the element's columns that hold red ink
    /// (the danger tint, light or dark), merged across gaps narrower than 8 pt: the icon first, then the label.
    @MainActor
    private static func redRuns(_ element: XCUIElement) -> [ClosedRange<Double>] {
        guard let cg = element.screenshot().image.cgImage else { return [] }
        let width = cg.width, height = cg.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn, element.frame.width > 0 else { return [] }
        let scale = Double(width) / Double(element.frame.width)
        var red = [Bool](repeating: false, count: width)
        for x in 0..<width {
            for y in 0..<height {
                let i = (y * width + x) * 4
                if pixels[i] > 190, pixels[i + 1] < 120, pixels[i + 2] < 120 { red[x] = true; break }
            }
        }
        var runs: [ClosedRange<Double>] = []
        var start: Int?
        var last = -1_000
        for x in 0..<width where red[x] {
            if start == nil || Double(x - last) / scale >= 8 {
                if let s = start { runs.append(Double(s) / scale...Double(last) / scale) }
                start = x
            }
            last = x
        }
        if let s = start { runs.append(Double(s) / scale...Double(last) / scale) }
        return runs
    }

    /// The row at the end of Settings still asks the same way and signs out to the same screen.
    @MainActor
    func testSettingsSignOutStillSignsOut() throws {
        for look in ["light", "dark"] {
            let app = launch(look, page: nil)
            defer { app.terminate() }
            XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 40), "\(look): Settings\n\(app.debugDescription)")
            let signOut = app.buttons["settings.logout"]
            for _ in 0..<12 where !(signOut.exists && signOut.isHittable) { app.swipeUp() }
            XCTAssertTrue(signOut.isHittable, "\(look): Sign out at the end of Settings\n\(app.debugDescription)")
            capture("settings", look)
            signOut.tap()
            assertConfirmation(app, look, "settings")
            capture("settings-confirmation", look)
            confirmationButton(app, "Sign out").tap()
            assertSignedOut(app, look, "settings")
            capture("settings-signed-out", look)
        }
    }

    // MARK: - Helpers

    @MainActor
    private func launch(_ look: String, page: String?) -> XCUIApplication {
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                "-cmuxMobile.setupComplete", "YES",
                                "-cmux-mobile-tab", "settings",
                                // The app's own Appearance setting wins over the device's.
                                "-cmuxMobile.settings.appearance", look]
        if let page { app.launchArguments += ["-cmux-mobile-settings-page", page] }
        app.launchArguments += ZeroArm.arguments
        app.launch()
        let choose = app.scrollViews["setup.teams.choose"]
        if choose.waitForExistence(timeout: 3), app.buttons["Manaflow"].exists { app.buttons["Manaflow"].tap() }
        return app
    }

    /// The one confirmation both rows show: its title and its Sign out.
    @MainActor
    private func assertConfirmation(_ app: XCUIApplication, _ look: String, _ from: String) {
        XCTAssertTrue(app.staticTexts[Self.confirmationTitle].waitForExistence(timeout: 10),
                      "\(from)-\(look): Sign out asks \"\(Self.confirmationTitle)\"\n\(app.debugDescription)")
        XCTAssertTrue(confirmationButton(app, "Sign out").waitForExistence(timeout: 5), "\(from)-\(look): the confirmation's Sign out")
    }

    /// A button of the confirmation, never the row that opened it.
    @MainActor
    private func confirmationButton(_ app: XCUIApplication, _ label: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label == %@ AND identifier != 'settings.logout'", label)).firstMatch
    }

    /// The signed-out screen: Welcome, with no tab bar.
    @MainActor
    private func assertSignedOut(_ app: XCUIApplication, _ look: String, _ from: String) {
        XCTAssertTrue(app.buttons["Continue with email"].waitForExistence(timeout: 15), "\(from)-\(look): signed out to Welcome\n\(app.debugDescription)")
        XCTAssertFalse(app.tabBars.firstMatch.exists, "\(from)-\(look): the signed-in tabs are gone")
        XCTAssertFalse(app.buttons["settings.logout"].exists, "\(from)-\(look): no Sign out row once signed out")
    }

    @MainActor
    private func capture(_ name: String, _ look: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "account-sign-out-\(look)-\(name)"
        shot.lifetime = .keepAlways
        add(shot)
    }
}
