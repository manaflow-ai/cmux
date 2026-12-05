import XCTest

/// A new chat the Mac refuses (I17, Aziz 2026-12-03: "I found the app hanging here"). The new chat
/// opens at once with its composer up (+NewTabNow) and the Mac is asked for it. Before, a refusal
/// put a card over the page that the composer and keyboard covered, and a prompt sent meanwhile
/// waited in the queue for good: it looked hung. Aziz then asked for no card, alert or toast for a
/// refused new tab (I37). Now nothing is drawn over the chat: what was sent comes back to the
/// composer with the Mac's reason on the chat's line over it (as a failed start on the Mac's New
/// Tab page keeps its draft), and Send asks the Mac again.
final class NewChatRefusedUITests: XCTestCase {
    static let refusal = "The Mac is busy."
    static let prompt = "fix the failing test"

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
        // The Mac answers after 8 s, time to send before it does; it refuses the first ask only.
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
        let asked = Date()

        // Typed and sent while the Mac is still answering.
        let field = app.textViews["chat.composer.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 3), "the new chat's composer")
        if !focused(field) { field.tap() }
        field.typeText(Self.prompt)
        let send = app.buttons["Send"].firstMatch
        if send.waitForExistence(timeout: 2) { send.tap() }
        pause(0.6)
        shot(app, "\(tag)-0-sent-while-asking")
        let sentBefore = Date().timeIntervalSince(asked)

        // The refusal: the prompt comes back to the composer, with the Mac's reason over it.
        let line = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", Self.refusal)).firstMatch
        let refused = line.waitForExistence(timeout: 15)
        pause(0.6)
        shot(app, "\(tag)-1-refused")
        let back = (field.value as? String) ?? ""
        let failureCard = app.descendants(matching: .any)["newTabNow.failure"]
        // Everything that says the Mac's reason is the line itself: no toast or card says it too.
        let lineFrame = line.frame.insetBy(dx: -2, dy: -2)
        let elsewhere = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", Self.refusal))
            .allElementsBoundByIndex.filter { !lineFrame.contains($0.frame) }.count
        let couldnt = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "Couldn't open")).count
        record("CMUX_REFUSED_CHAT \(tag) sentBeforeAnswer=\(sentBefore < 8) refusedLine=\(refused) draftBack=\(back.contains("failing")) "
            + "card=\(failureCard.exists) alerts=\(app.alerts.count) reasonElsewhere=\(elsewhere) couldntOpen=\(couldnt) "
            + "line=\(line.frame) field=\(field.frame)")
        XCTAssertTrue(sentBefore < 8, "the prompt was sent before the Mac answered")
        XCTAssertFalse(failureCard.exists, "no card over the chat")
        XCTAssertEqual(app.alerts.count, 0, "no alert")
        XCTAssertEqual(couldnt, 0, "no \"Couldn't open\" toast")
        XCTAssertTrue(refused, "the Mac's reason on the chat's line\n\(app.debugDescription)")
        XCTAssertEqual(elsewhere, 0, "the reason only on the chat's line, not also in a toast")
        XCTAssertTrue(back.contains("failing"), "the prompt is back in the composer, not stuck in the queue: \(back)")
        if refused, field.exists { XCTAssertLessThanOrEqual(line.frame.maxY, field.frame.minY + 1, "the line sits over the composer") }

        // Send again: the Mac is asked again and its chat takes over (the mock refuses once).
        if !focused(field), field.exists { field.tap() }
        if send.waitForExistence(timeout: 2) { send.tap() }
        var bound = false
        let resent = Date()
        while !bound, Date().timeIntervalSince(resent) < 20 {
            bound = activeID(app).map { !$0.hasPrefix("pending-") } ?? false
            if !bound { pause(0.25) }
        }
        pause(0.8)
        shot(app, "\(tag)-2-sent-again")
        record("CMUX_REFUSED_CHAT \(tag) bound=\(bound) boundMs=\(Int(Date().timeIntervalSince(resent) * 1000)) card=\(failureCard.exists)")
        XCTAssertTrue(bound, "Send asked the Mac again and its chat took over")
        XCTAssertFalse(failureCard.exists, "still no card")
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
