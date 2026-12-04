import XCTest

/// A new chat the Mac refuses (I17, Aziz 2026-12-03: "I found the app hanging here"). The new chat
/// opens with the keyboard up (+NewTabNow); when the Mac refuses it, the card with the reason,
/// Try Again and Close sat centred on the page, so the composer and keyboard covered its buttons and
/// a send waited for good: it looked hung. Now the keyboard goes down on a refusal and the card sits
/// at the top, clear of the composer, at every text size; Try Again still makes the Mac's chat.
final class NewChatRefusedUITests: XCTestCase {
    static let refusal = "This workspace has no folder on the Mac. Open a terminal tab first."

    override func setUp() { continueAfterFailure = true }

    @MainActor func testRefusedChatDark() throws { try run(appearance: "dark", size: nil) }
    @MainActor func testRefusedChatLight() throws { try run(appearance: "light", size: nil) }
    @MainActor func testRefusedChatLargestTextDark() throws {
        try run(appearance: "dark", size: "UICTContentSizeCategoryAccessibilityXXXL")
    }
    @MainActor func testRefusedChatLargestTextLight() throws {
        try run(appearance: "light", size: "UICTContentSizeCategoryAccessibilityXXXL")
    }

    @MainActor
    private func run(appearance a: String, size: String?) throws {
        let tag = size == nil ? a : "\(a)-axxxl"
        // The Mac answers after 8 s: time to have the keyboard up first, as Aziz had it (the
        // simulator's XCUI steps alone took over 4 s on the fleet).
        var extra = ["-cmux-mobile-mock-create-delay", "8", "-cmux-mobile-mock-tab-fail", Self.refusal]
        if let size { extra += ["-UIPreferredContentSizeCategoryName", size] }
        let app = open(appearance: a, extra: extra)
        let strip = app.descendants(matching: .any)["tabs.strip"]
        XCTAssertTrue(strip.waitForExistence(timeout: 15), "strip\n\(app.debugDescription)")
        pause(1.5)
        let center = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY))
        let menu = app.descendants(matching: .any)["tabs.newTabMenu"]
        XCTAssertTrue(rollToMenu(app, center: center, menu: menu), "menu")
        app.buttons["tabs.newTabMenu.agent"].tap()
        // The new chat takes the keyboard at once, before the Mac answers (a tap when the
        // simulator was slow to give it).
        let field = app.textViews["chat.composer.field"]
        _ = field.waitForExistence(timeout: 3)
        var keyboardFirst = app.keyboards.firstMatch.waitForExistence(timeout: 1.5)
        if !keyboardFirst, field.exists {
            field.tap()
            keyboardFirst = app.keyboards.firstMatch.waitForExistence(timeout: 2)
        }
        // The composer has focus (a simulator with a hardware keyboard shows no software one).
        let focusFirst = focused(field)
        shot(app, "\(tag)-0-new-chat-keyboard-up")
        let failure = app.descendants(matching: .any)["newTabNow.failure"]
        XCTAssertTrue(focusFirst && !failure.exists, "the composer has focus before the Mac answers")
        let failed = failure.waitForExistence(timeout: 15)
        XCTAssertTrue(failed, "the refusal card shows\n\(app.debugDescription)")
        // The refusal puts the keyboard down (the composer lets go of focus), with no swipe.
        var keyboardDown = false
        let waited = Date()
        while !keyboardDown, Date().timeIntervalSince(waited) < 3 {
            keyboardDown = app.keyboards.count == 0 && !focused(field)
            if !keyboardDown { pause(0.1) }
        }
        pause(0.6)
        shot(app, "\(tag)-1-refused")
        let retry = app.buttons["newTabNow.retry"]
        let close = app.buttons["newTabNow.close"]
        let reason = app.staticTexts["newTabNow.reason"]
        let composerTop = field.exists ? field.frame.minY : app.frame.maxY
        record("CMUX_REFUSED_CHAT \(tag) keyboardFirst=\(keyboardFirst) focusFirst=\(focusFirst) keyboardDown=\(keyboardDown) "
            + "reason=\(reason.frame) retry=\(retry.frame) close=\(close.frame) composerTop=\(composerTop) "
            + "retryHittable=\(retry.isHittable) closeHittable=\(close.isHittable)")
        XCTAssertTrue(keyboardDown, "the refusal put the keyboard down")
        XCTAssertTrue(retry.isHittable, "Try Again can be tapped")
        XCTAssertTrue(close.isHittable, "Close can be tapped")
        XCTAssertLessThanOrEqual(retry.frame.maxY, composerTop, "Try Again is above the composer")
        XCTAssertLessThanOrEqual(close.frame.maxY, composerTop, "Close is above the composer")
        XCTAssertGreaterThanOrEqual(reason.frame.minY, strip.frame.maxY, "the reason is below the tab bar")

        // Try Again (the mock refuses once): the Mac's chat takes over.
        retry.tap()
        var bound = false
        let asked = Date()
        while !bound, Date().timeIntervalSince(asked) < 15 {
            bound = activeID(app).map { !$0.hasPrefix("pending-") } ?? false
            if !bound { pause(0.2) }
        }
        pause(0.8)
        shot(app, "\(tag)-2-retried")
        record("CMUX_REFUSED_CHAT \(tag) bound=\(bound) cardGone=\(!failure.exists)")
        XCTAssertTrue(bound, "Try Again made the Mac's chat")
        XCTAssertFalse(failure.exists, "the card went with it")
    }

    // MARK: Helpers (as PagedTabLandingUITests)

    @MainActor
    private func open(appearance: String, extra: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore", "-cmux-strip-probe",
                                "-cmuxMobile.settings.appearance", appearance,
                                "-cmuxMobile.settings.horizontalTabs", "<true/>"] + extra
        app.launch()
        app.passFirstRunSetup()
        let row = app.buttons["workspace.row.ws-strip"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "workspace row\n\(app.debugDescription)")
        row.tap()
        _ = app.descendants(matching: .any)["workspace.ws-strip"].waitForExistence(timeout: 15)
        return app
    }

    private func rollToMenu(_ app: XCUIApplication, center: XCUICoordinate, menu: XCUIElement) -> Bool {
        var tries = 0
        while !menu.exists, tries < 10 {
            center.press(forDuration: 0.02, thenDragTo: center.withOffset(CGVector(dx: -120, dy: 0)),
                         withVelocity: 2000, thenHoldForDuration: 0)
            _ = menu.waitForExistence(timeout: 1.2)
            tries += 1
        }
        return menu.exists
    }

    /// Whether the element holds keyboard focus (XCUIElement's `hasKeyboardFocus`).
    private func focused(_ element: XCUIElement) -> Bool {
        element.exists && ((element.value(forKey: "hasKeyboardFocus") as? Bool) ?? false)
    }

    private func activeID(_ app: XCUIApplication) -> String? {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.'")).allElementsBoundByIndex
            .first { $0.isSelected }?.identifier.replacingOccurrences(of: "tabs.strip.chip.", with: "")
    }


    private var lines: [String] = []

    private func record(_ line: String) {
        print(line)
        lines.append(line)
    }

    override func tearDown() {
        if !lines.isEmpty {
            let a = XCTAttachment(string: lines.joined(separator: "\n"))
            a.name = "refused-chat-measurements"
            a.lifetime = .keepAlways
            add(a)
        }
        super.tearDown()
    }

    private func pause(_ seconds: TimeInterval) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = "refused-chat-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }
}
