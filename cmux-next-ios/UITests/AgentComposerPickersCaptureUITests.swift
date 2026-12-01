import XCTest

/// The agent chat composer's picker: one compact two-line chip (model, then effort) whose sheet holds
/// three rows that open their choices, the harness with its models (Claude > the model, as the Mac
/// nests them), Mode and Effort. One shot per state in light and dark (see `UIStateCapture.swift`),
/// including a large text size.
final class AgentComposerPickersCaptureUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase
    private static let chat = ["-cmux-mobile-demo", "disclosure-chat"]
    private static let largeText = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]

    /// The composer opens out of its collapsed "Reply to …" capsule; the picker shows in the open one.
    @MainActor
    private static func openComposer(_ app: XCUIApplication) -> String? {
        C.steps([
            { C.wait(app.navigationBars.buttons["More"].firstMatch, "chat", timeout: 30) },
            { let bar = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Reply to'")).firstMatch
              if bar.waitForExistence(timeout: 10) { _ = C.tap(bar, "composer bar") }
              return C.wait(app.buttons["agentChat.composer.model"].firstMatch, "picker button", timeout: 10) },
        ])
    }

    @MainActor
    private static func row(_ app: XCUIApplication, _ prefix: String) -> XCUIElement {
        // A row of the open sheet: never the picker button behind it ("Model" starts with "Mode").
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ AND identifier != %@", prefix, "agentChat.composer.model")).firstMatch
    }

    /// Opens the picker, then the submenu whose row starts with `submenu`.
    @MainActor
    private static func openSubmenu(_ app: XCUIApplication, _ submenu: String) -> String? {
        C.steps([
            { C.tap(app.buttons["agentChat.composer.model"].firstMatch, "picker button") },
            { C.tap(row(app, submenu), "\(submenu) submenu") },
        ])
    }

    @MainActor
    private static func pick(_ app: XCUIApplication, _ submenu: String, _ item: String) -> String? {
        C.steps([
            { openSubmenu(app, submenu) },
            { C.tap(app.buttons[item].firstMatch, item) },
            { _ = row(app, submenu).waitForNonExistence(timeout: 3); return nil },
        ])
    }

    /// The draft has its own full-width line and the picker sits on the row under it, never on the
    /// field's line (user report 2026-11-30: "the model picker is in the same line" as the input).
    /// Run on a small and a large phone (device=iPhone-SE-3rd-generation, device=iPhone,17,Pro,Max).
    @MainActor
    func testPickerSitsUnderTheFullWidthField() {
        let app = XCUIApplication()
        // The capture scenes' launch: mock sign-in, setup done, the demo chat.
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_LAUNCH_MARKS"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES"] + Self.chat
        app.launch()
        _ = UIStateCaptureCase.waitForMark("demo_done", in: app, timeout: 30)
        XCTAssertNil(Self.openComposer(app))
        let field = app.textViews["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10), "composer field")
        if !app.keyboards.firstMatch.waitForExistence(timeout: 3) { field.tap() }
        field.typeText("A draft long enough to wrap past the picker's width on any phone, so a shared row would squeeze it")
        let picker = app.buttons["agentChat.composer.model"].firstMatch
        let card = app.descendants(matching: .any)["chat.composer.card"].firstMatch
        XCTAssertTrue(picker.exists && card.exists, "picker and card")
        XCTAssertGreaterThanOrEqual(picker.frame.minY, field.frame.maxY - 1, "picker below the field: \(picker.frame) \(field.frame)")
        XCTAssertGreaterThanOrEqual(field.frame.width, card.frame.width - 40, "field spans the card: \(field.frame) \(card.frame)")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "composer-two-rows-\(Int(app.windows.firstMatch.frame.width))pt"
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor
    func testComposerPickers() {
        let g = "Composer pickers"
        capture([
            Scene(group: g, id: "rest", args: Self.chat) { app in Self.openComposer(app) },
            Scene(group: g, id: "menu", args: Self.chat) { app in
                C.steps([{ Self.openComposer(app) }, { C.tap(app.buttons["agentChat.composer.model"].firstMatch, "picker button") }])
            },
            Scene(group: g, id: "claude-submenu", args: Self.chat) { app in
                C.steps([{ Self.openComposer(app) }, { Self.openSubmenu(app, "Claude") }])
            },
            Scene(group: g, id: "mode-submenu", args: Self.chat) { app in
                C.steps([{ Self.openComposer(app) }, { Self.openSubmenu(app, "Mode") }])
            },
            Scene(group: g, id: "effort-submenu", args: Self.chat) { app in
                C.steps([{ Self.openComposer(app) }, { Self.openSubmenu(app, "Effort") }])
            },
            Scene(group: g, id: "after-picks-sonnet-plan-high", args: Self.chat) { app in
                C.steps([
                    { Self.openComposer(app) },
                    { Self.pick(app, "Claude", "Sonnet 5.5") },
                    { Self.pick(app, "Mode", "Plan") },
                    { Self.pick(app, "Effort", "High") },
                ])
            },
            Scene(group: g, id: "after-picks-menu", args: Self.chat) { app in
                C.steps([
                    { Self.openComposer(app) },
                    { Self.pick(app, "Claude", "Sonnet 5.5") },
                    { Self.pick(app, "Mode", "Plan") },
                    { Self.pick(app, "Effort", "High") },
                    { C.tap(app.buttons["agentChat.composer.model"].firstMatch, "picker button") },
                ])
            },
            Scene(group: g, id: "large-text-rest", args: Self.chat + Self.largeText) { app in Self.openComposer(app) },
            Scene(group: g, id: "large-text-menu", args: Self.chat + Self.largeText) { app in
                C.steps([{ Self.openComposer(app) }, { C.tap(app.buttons["agentChat.composer.model"].firstMatch, "picker button") }])
            },
            Scene(group: g, id: "large-text-effort-submenu", args: Self.chat + Self.largeText) { app in
                C.steps([{ Self.openComposer(app) }, { Self.openSubmenu(app, "Effort") }])
            },
        ])
    }
}
