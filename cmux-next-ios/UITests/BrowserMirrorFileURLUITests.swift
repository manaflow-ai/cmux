import XCTest

/// A Mac `file:` page the phone could not read, then Mirror from Mac
/// (`cmux-next-ios-sim.sh test ui=BrowserMirrorFileURLUITests`). Through the real placement rule and
/// the production tab page (`BrowserPlacementDemoRoot` `unreadable`: the Mac refuses to hand the file over).
/// The person submits the address field as it reads (`file:///…`), as on the phone that showed the bug,
/// then taps the card's Mirror button: the Mac's tab stays on its file (no `https://file…` address).
final class BrowserMirrorFileURLUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    static let macFile = "file:///private/tmp/outside-workspace/report.html"

    @MainActor
    func testMirrorFromTheCardKeepsTheMacsFileAddress() {
        for look in ["light", "dark"] {
            let app = XCUIApplication()
            app.launchArguments += ["-cmux-mobile-browser-placement", "unreadable", "-cmuxMobile.settings.browserOpenDefault", "phone",
                                    "-cmux-mobile-gallery-appearance", look]
            app.launch()
            let problem = app.descendants(matching: .any)["browser.native.problem"]
            XCTAssertTrue(problem.waitForExistence(timeout: 25), "the phone's card for the file\n\(app.debugDescription)")
            pause(1.5)
            attach(app, "\(look)-1-card")

            // Go on the address field, unchanged.
            XCTAssertTrue(openAddressField(app), "\(look): the address field opens\n\(app.debugDescription)")
            let field = app.textFields.matching(NSPredicate(format: "value CONTAINS[c] %@", "outside-workspace")).firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 5), "\(look): the field holds the file's address\n\(app.debugDescription)")
            let typed = field.value as? String ?? ""
            XCTAssertTrue(typed.hasPrefix("file:///"), "\(look): the field reads the file: address, got \(typed)")
            attach(app, "\(look)-2-address-field")
            field.typeText("\n")
            pause(2)
            XCTAssertTrue(problem.waitForExistence(timeout: 15), "\(look): still the card for the file\n\(app.debugDescription)")
            XCTAssertFalse(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "https://file")).firstMatch.exists,
                           "\(look): no https://file address on the phone\n\(app.debugDescription)")
            attach(app, "\(look)-3-after-go")

            let mirror = app.buttons["browser.native.mirror"].firstMatch
            XCTAssertTrue(mirror.waitForExistence(timeout: 5), "\(look): the card's Mirror button\n\(app.debugDescription)")
            mirror.tap()
            XCTAssertTrue(waitFor(10) { !problem.exists }, "\(look): the tab is mirrored\n\(app.debugDescription)")
            pause(2)
            attach(app, "\(look)-4-mirrored")

            // The mirrored tab's address: still the Mac's file.
            XCTAssertTrue(openAddressField(app), "\(look): the mirrored tab's address field opens\n\(app.debugDescription)")
            let after = app.textFields.firstMatch
            XCTAssertTrue(after.waitForExistence(timeout: 5))
            let address = after.value as? String ?? ""
            XCTAssertEqual(address, Self.macFile, "\(look): the Mac's tab stays on its file")
            XCTAssertFalse(address.contains("https://"), "\(look): never https://file…, got \(address)")
            pause(0.8)
            attach(app, "\(look)-5-mirrored-address")
            app.terminate()
        }
    }

    /// The address field, from the bottom row's search field (paged tabs) or the top bar's address.
    @MainActor private func openAddressField(_ app: XCUIApplication) -> Bool {
        if app.textFields.firstMatch.exists { return true }
        let search = app.descendants(matching: .any)["browser.bottomSearch"].firstMatch
        if search.waitForExistence(timeout: 5) {
            search.tap()
        } else {
            let address = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.address'")).firstMatch
            guard address.waitForExistence(timeout: 3) else { return false }
            address.tap()
        }
        return app.textFields.firstMatch.waitForExistence(timeout: 5)
    }

    @MainActor private func waitFor(_ seconds: TimeInterval, _ check: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if check() { return true }
            pause(0.25)
        }
        return check()
    }

    @MainActor private func pause(_ seconds: TimeInterval) {
        let wait = XCTestExpectation(description: "settle")
        wait.isInverted = true
        _ = XCTWaiter.wait(for: [wait], timeout: seconds)
    }

    @MainActor private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
