import XCTest

/// The Chief tab's unread badge (Aziz: "build a unread indicator for chief tab on ios similar to what
/// workspaces tab has"): a Chief reply that arrives while the person is on another tab puts the
/// Workspaces tab's red count on the Chief tab, and opening Chief clears it. Mock Chief: a message
/// sent from Chief is answered a few seconds later (`CMUX_MOBILE_CHIEF_TYPING_SECONDS` holds the
/// typing bubble long enough to be on Workspaces when the reply lands). Light and dark, each state
/// attached as a screenshot (`chiefbadge~~<look>-<step>`).
final class ChiefTabUnreadBadgeUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
    }

    @MainActor
    func testAReplyOnAnotherTabBadgesChiefUntilOpenedLight() { walk("light") }

    @MainActor
    func testAReplyOnAnotherTabBadgesChiefUntilOpenedDark() { walk("dark") }

    @MainActor
    private func walk(_ look: String) {
        let app = launch(look)
        defer { app.terminate() }
        let field = app.textViews["conversation.composer.text"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 30), "\(look): Chief's message box\n\(app.debugDescription)")
        let bar = app.tabBars.firstMatch
        let chief = bar.buttons["Chief"]
        let workspaces = bar.buttons["Workspaces"]
        XCTAssertTrue(chief.waitForExistence(timeout: 10), "\(look): the Chief tab\n\(app.debugDescription)")
        pause(1)
        print("CHIEF-BADGE \(look) start chief=[\(Self.describe(chief))] workspaces=[\(Self.describe(workspaces))]")
        attach(app, "\(look)-1-chief-read")
        XCTAssertNil(Self.badge(chief, app), "\(look): no badge on Chief with nothing unread (\(Self.describe(chief)))")

        // Ask Chief something, then go to Workspaces before it answers.
        field.tap()
        field.typeText("Run the checks for the sidebar change")
        let send = app.buttons["conversation.composer.send"].firstMatch
        XCTAssertTrue(send.waitForExistence(timeout: 5), "\(look): Send\n\(app.debugDescription)")
        send.tap()
        let agree = app.alerts.buttons["Agree and Send"].firstMatch
        if agree.waitForExistence(timeout: 1) { agree.tap() }
        dismissKeyboard(app)
        XCTAssertTrue(workspaces.waitForExistence(timeout: 5) && workspaces.isHittable, "\(look): the Workspaces tab\n\(app.debugDescription)")
        workspaces.tap()
        XCTAssertTrue(workspaces.isSelected, "\(look): on Workspaces")

        // Chief answers while the person is on Workspaces: the Chief tab shows the count.
        let badged = wait(timeout: 75) {
            Self.badge(chief, app).map { [Self.badgeCount(1), Self.drawnBadge].contains($0) } ?? false
        }
        pause(1)
        print("CHIEF-BADGE \(look) after-reply chief=[\(Self.describe(chief))]")
        attach(app, "\(look)-2-badge-on-workspaces")
        XCTAssertTrue(badged, "\(look): Chief's reply on another tab badges the Chief tab with 1 (\(Self.describe(chief)))")

        // Opening Chief shows the reply and clears the badge.
        chief.tap()
        let reply = app.cells.matching(NSPredicate(format: "identifier BEGINSWITH %@", "conversation.message.")).element(boundBy: 0)
        _ = reply.waitForExistence(timeout: 5)
        let cleared = wait(timeout: 10) { Self.badge(chief, app) == nil }
        pause(1)
        print("CHIEF-BADGE \(look) opened chief=[\(Self.describe(chief))]")
        attach(app, "\(look)-3-chief-opened")
        XCTAssertTrue(cleared, "\(look): opening Chief clears its badge (\(Self.describe(chief)))")

        // Back on Workspaces, the read reply does not count again.
        workspaces.tap()
        pause(2.5)
        attach(app, "\(look)-4-back-on-workspaces")
        XCTAssertNil(Self.badge(chief, app), "\(look): a read reply stays read (\(Self.describe(chief)))")
    }

    static func badgeCount(_ count: Int) -> String { String(count) }
    /// A badge drawn on the tab that the bar does not speak (iOS 26.5 gives a tab no value).
    static let drawnBadge = "drawn"

    /// The tab's badge: its count as the bar speaks it (iOS 27 puts `badgeValue` in the item's
    /// value, "1 item"), else ``drawnBadge`` when the badge's red is drawn on the tab's upper half
    /// (iOS 26.5 speaks no badge), else nil.
    @MainActor
    static func badge(_ tab: XCUIElement, _ app: XCUIApplication) -> String? {
        guard tab.exists else { return nil }
        let value = (tab.value as? String) ?? ""
        if let digits = value.split(whereSeparator: { !$0.isNumber }).first { return String(digits) }
        return redPixels(in: tab.frame, app) >= 40 ? drawnBadge : nil
    }

    /// How many pixels of the system red badge are in the upper half of `frame` (points) on screen.
    @MainActor
    static func redPixels(in frame: CGRect, _ app: XCUIApplication) -> Int {
        guard let image = app.screenshot().image.cgImage, app.frame.width > 0 else { return 0 }
        let scale = CGFloat(image.width) / app.frame.width
        let area = CGRect(x: frame.minX * scale, y: frame.minY * scale,
                          width: frame.width * scale, height: frame.height * scale / 2).integral
            .intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard !area.isEmpty, let crop = image.cropping(to: area) else { return 0 }
        let width = crop.width, height = crop.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return 0 }
        var count = 0
        for index in stride(from: 0, to: pixels.count, by: 4)
        where pixels[index] > 200 && pixels[index + 1] < 110 && pixels[index + 2] < 110 {
            count += 1
        }
        return count
    }

    static func describe(_ tab: XCUIElement) -> String {
        tab.exists ? "label=\(tab.label) value=\(tab.value as? String ?? "-") selected=\(tab.isSelected) frame=\(tab.frame)" : "missing"
    }

    @MainActor
    private func dismissKeyboard(_ app: XCUIApplication) {
        guard app.keyboards.firstMatch.exists else { return }
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.995))
        from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .fast, thenHoldForDuration: 0)
        _ = app.keyboards.firstMatch.waitForNonExistence(timeout: 3)
    }

    @MainActor
    private func wait(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            pause(0.25)
        }
        return condition()
    }

    @MainActor
    private func launch(_ look: String) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        // The reply comes about 40 s after the send: time to put the keyboard away and be on
        // Workspaces when it lands. Putting the keyboard away alone took 14 s on a loaded host.
        app.launchEnvironment["CMUX_MOBILE_CHIEF_TYPING_SECONDS"] = "40"
        // Chief's AI sharing was agreed to before, so a send goes out at once.
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-tab", "chief",
                                "-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", look, "-cmuxMobile.chief.aiSharingConsent", "YES"]
        app.launch()
        app.passFirstRunSetup()
        return app
    }

    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "settle")], timeout: seconds)
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "chiefbadge~~\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
