import XCTest

/// The agent chat composer's picker: one button whose menu holds three nested submenus, the
/// harness with its models (Claude > the model, as the Mac nests them), Mode and Effort. One shot
/// per state in light and dark (see `UIStateCapture.swift`), including a large text size.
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
        // A submenu row of the open menu: never the picker button behind it ("Model" starts with "Mode").
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ AND identifier != %@", prefix, "agentChat.composer.model")).firstMatch
    }

    /// Opens the model chip's menu (a list of the chat's models) and picks `item`.
    @MainActor
    private static func pickModel(_ app: XCUIApplication, _ item: String) -> String? {
        C.steps([
            { C.tap(app.buttons["agentChat.composer.model"].firstMatch, "model chip") },
            { C.tap(row(app, item), item) },
            { C.pause(0.8); return nil },
        ])
    }

    /// Opens the effort chip's menu and picks `item`.
    @MainActor
    private static func pickEffort(_ app: XCUIApplication, _ item: String) -> String? {
        C.steps([
            { C.tap(app.buttons["agentChat.composer.effort"].firstMatch, "effort chip") },
            // Its row may be marked "(Default)".
            { C.tap(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", item)).firstMatch, item) },
            { C.pause(0.8); return nil },
        ])
    }

    @MainActor
    func testComposerPickers() {
        let g = "Composer pickers"
        capture([
            Scene(group: g, id: "rest", args: Self.chat, settle: 6) { app in Self.openComposer(app) },
            Scene(group: g, id: "menu", args: Self.chat, settle: 6) { app in
                C.steps([{ Self.openComposer(app) }, { C.tap(app.buttons["agentChat.composer.model"].firstMatch, "picker button") }])
            },
            Scene(group: g, id: "effort-menu", args: Self.chat, settle: 6) { app in
                C.steps([{ Self.openComposer(app) }, { C.tap(app.buttons["agentChat.composer.effort"].firstMatch, "effort chip") }])
            },
            Scene(group: g, id: "after-picks-sonnet-high", args: Self.chat, settle: 6) { app in
                C.steps([{ Self.openComposer(app) }, { Self.pickModel(app, "Sonnet 5.5") }, { Self.pickEffort(app, "High") }])
            },
            Scene(group: g, id: "after-picks-menu", args: Self.chat, settle: 6) { app in
                C.steps([
                    { Self.openComposer(app) },
                    { Self.pickModel(app, "Sonnet 5.5") },
                    { C.tap(app.buttons["agentChat.composer.model"].firstMatch, "model chip") },
                ])
            },
            Scene(group: g, id: "large-text-rest", args: Self.chat + Self.largeText, settle: 6) { app in Self.openComposer(app) },
            Scene(group: g, id: "large-text-menu", args: Self.chat + Self.largeText, settle: 6) { app in
                C.steps([{ Self.openComposer(app) }, { C.tap(app.buttons["agentChat.composer.model"].firstMatch, "picker button") }])
            },
            Scene(group: g, id: "large-text-effort-menu", args: Self.chat + Self.largeText, settle: 6) { app in
                C.steps([{ Self.openComposer(app) }, { C.tap(app.buttons["agentChat.composer.effort"].firstMatch, "effort chip") }])
            },
        ])
    }
}
