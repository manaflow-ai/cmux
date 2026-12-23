import XCTest

/// "Send photo?" over Chief's and the agent chat's composers (Aziz, 2026-12-23, after WhatsApp): right after
/// a screenshot or a new photo a chip with its thumbnail shows; a tap attaches it, X dismisses it, it leaves
/// two minutes after the photo was taken, and nothing ever asks for Photos access for it.
///
/// `CMUX_MOBILE_DEMO_RECENT_PHOTO` stands in for a screenshot or a camera photo, which a simulator cannot take;
/// the access tests run on the simulator's own photo library.
final class RecentPhotoSuggestionUITests: XCTestCase {
    typealias C = UIStateCaptureCase
    typealias Look = UIStateCaptureCase.Look

    enum Place: String { case chief, agent }

    override func setUp() { continueAfterFailure = false }

    @MainActor func testChiefScreenshotAttachesLight() { attaches(.chief, "screenshot", .light) }
    @MainActor func testChiefPhotoAttachesDark() { attaches(.chief, "photo", .dark) }
    @MainActor func testAgentScreenshotAttachesDark() { attaches(.agent, "screenshot", .dark) }
    @MainActor func testAgentPhotoAttachesLight() { attaches(.agent, "photo", .light) }
    @MainActor func testChiefDismissedDark() { dismisses(.chief, .dark) }
    @MainActor func testAgentDismissedLight() { dismisses(.agent, .light) }

    @MainActor func testExpiredPhotoIsNotOffered() {
        for place in [Place.chief, .agent] {
            let app = launch(place, .light, photo: "old")
            XCTAssertTrue(composer(app, place).waitForExistence(timeout: 30))
            XCTAssertFalse(chip(app).waitForExistence(timeout: 4), "\(place): a photo older than two minutes was offered")
            keep("\(place.rawValue)-expired-light")
            app.terminate()
        }
    }

    @MainActor func testOfferLeavesWhenItExpires() {
        let app = launch(.chief, .light, photo: "expiring")
        XCTAssertTrue(chip(app).waitForExistence(timeout: 14))
        XCTAssertTrue(chip(app).waitForNonExistence(timeout: 25), "the chip outlived its photo's two minutes")
    }

    // MARK: The simulator's own library

    @MainActor func testWithoutAccessNothingShowsAndNothingAsks() {
        for place in [Place.chief, .agent] {
            let app = launch(place, .light, photo: nil)
            XCTAssertTrue(composer(app, place).waitForExistence(timeout: 30))
            XCTAssertFalse(springboard.alerts.firstMatch.waitForExistence(timeout: 5), "\(place): asked for Photos access")
            XCTAssertFalse(chip(app).exists)
            keep("\(place.rawValue)-no-permission-light")
            app.terminate()
        }
    }

    @MainActor func testANewPhotoShowsWithFullAccess() { newPhoto(full: true, .light) }
    @MainActor func testANewPhotoShowsWithLimitedAccess() { newPhoto(full: false, .dark) }

    // MARK: Flows

    @MainActor
    private func attaches(_ place: Place, _ kind: String, _ look: Look) {
        let name = "\(place.rawValue)-\(kind)-\(look.rawValue)"
        let app = launch(place, look, photo: kind)
        defer { app.terminate() }
        let chip = chip(app)
        XCTAssertTrue(chip.waitForExistence(timeout: 30), "\(name): no chip")
        C.pause(1)
        keep("\(name)-1-offered")
        XCTAssertLessThanOrEqual(chip.frame.maxY, composer(app, place).frame.minY + 6, "\(name): the chip covers the composer")
        XCTAssertGreaterThanOrEqual(app.buttons["composer.recentPhoto.dismiss"].frame.width, 44)
        app.buttons["composer.recentPhoto.attach"].tap()
        XCTAssertTrue(chip.waitForNonExistence(timeout: 5), "\(name): the chip stayed after the tap")
        XCTAssertTrue(attachment(app, place).waitForExistence(timeout: 10), "\(name): nothing attached")
        C.pause(1)
        keep("\(name)-2-attached")
    }

    @MainActor
    private func dismisses(_ place: Place, _ look: Look) {
        let name = "\(place.rawValue)-dismissed-\(look.rawValue)"
        let app = launch(place, look, photo: "screenshot")
        defer { app.terminate() }
        XCTAssertTrue(chip(app).waitForExistence(timeout: 30), "\(name): no chip")
        app.buttons["composer.recentPhoto.dismiss"].tap()
        XCTAssertTrue(chip(app).waitForNonExistence(timeout: 5), "\(name): the chip stayed after X")
        XCTAssertFalse(attachment(app, place).exists, "\(name): X attached the photo")
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertFalse(chip(app).waitForExistence(timeout: 3), "\(name): a dismissed photo came back")
        keep(name)
    }

    /// Access given while Chief is open, then a photo saved: the library's own change brings the chip.
    @MainActor
    private func newPhoto(full: Bool, _ look: Look) {
        let name = "chief-library-\(full ? "full" : "limited")-\(look.rawValue)"
        let app = launch(.chief, look, photo: nil, demo: "chief-recent-photo")
        defer { app.terminate() }
        allowPhotos(app, full: full)
        XCTAssertTrue(chip(app).waitForExistence(timeout: 30), "\(name): no chip for a photo just saved")
        C.pause(1)
        keep("\(name)-1-offered")
        app.buttons["composer.recentPhoto.attach"].tap()
        XCTAssertTrue(attachment(app, .chief).waitForExistence(timeout: 10), "\(name): nothing attached")
        C.pause(1)
        keep("\(name)-2-attached")
    }

    // MARK: Pieces

    @MainActor private var springboard: XCUIApplication { XCUIApplication(bundleIdentifier: "com.apple.springboard") }

    @MainActor
    private func launch(_ place: Place, _ look: Look, photo: String?, demo: String? = nil) -> XCUIApplication {
        XCUIDevice.shared.appearance = look.device
        let app = XCUIApplication()
        if photo == nil { app.resetAuthorizationStatus(for: .photos) }
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        if let photo { app.launchEnvironment["CMUX_MOBILE_DEMO_RECENT_PHOTO"] = photo }
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmuxMobile.settings.appearance", look.rawValue,
                                "-cmux-mobile-demo", demo ?? (place == .chief ? "chief" : "kbd-chat")]
        app.launch()
        return app
    }

    @MainActor private func chip(_ app: XCUIApplication) -> XCUIElement { app.buttons["composer.recentPhoto.attach"] }

    @MainActor
    private func composer(_ app: XCUIApplication, _ place: Place) -> XCUIElement {
        guard place == .agent else { return app.textViews["conversation.composer.text"] }
        let collapsed = app.buttons["agentChat.composer.collapsed"].firstMatch
        return collapsed.exists ? collapsed : app.textViews["chat.composer.field"]
    }

    @MainActor
    private func attachment(_ app: XCUIApplication, _ place: Place) -> XCUIElement {
        C.any(app, place == .chief ? "conversation.composer.attachment" : "attachment.thumb")
    }

    @MainActor
    private func allowPhotos(_ app: XCUIApplication, full: Bool) {
        let choice = NSPredicate(format: full
            ? "identifier == 'kTCCServicePhotos-allow-button' OR label BEGINSWITH 'Allow Full Access'"
            : "identifier == 'kTCCServicePhotos-limited-button' OR label BEGINSWITH 'Limit Access' OR label == 'Select Photos'")
        let button = springboard.alerts.buttons.matching(choice).firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 30), "the demo's Photos access alert")
        button.tap()
        var picked = false
        for _ in 0..<6 {
            C.pause(1)
            let again = springboard.alerts.buttons.matching(choice).firstMatch
            if again.exists { again.tap(); continue }
            guard !full else { return }
            for owner in [app, springboard] {
                let item = owner.descendants(matching: .any).matching(NSPredicate(
                    format: "identifier == 'PXGGridLayout-Info' AND label BEGINSWITH 'Photo'")).firstMatch
                if !picked, item.exists {
                    item.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                    picked = true
                    C.pause(0.5)
                }
                let done = owner.buttons.matching(NSPredicate(
                    format: "label IN {'Done', 'Continue'} OR label BEGINSWITH 'Allow Access'")).firstMatch
                if done.exists, done.isHittable {
                    done.tap()
                    return
                }
            }
        }
    }

    @MainActor
    private func keep(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "recent-photo~~\(name)"
        shot.lifetime = .keepAlways
        add(shot)
    }
}
