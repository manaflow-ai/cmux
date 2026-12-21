import XCTest

/// The agent chat composer's pickers: the model button, whose menu holds the harness with its
/// models (Claude > the model, as the Mac nests them) and Mode, and the effort chip beside it (its
/// own menu of levels, as the Workspaces list's inline composer). One shot per state in light and
/// dark (see `UIStateCapture.swift`), including a large text size.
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

    /// Opens the picker, then the submenu whose row starts with `submenu`.
    @MainActor
    private static func openSubmenu(_ app: XCUIApplication, _ submenu: String) -> String? {
        C.steps([
            { C.tap(app.buttons["agentChat.composer.model"].firstMatch, "picker button") },
            { C.tap(row(app, submenu), "\(submenu) submenu") },
        ])
    }

    /// Opens the effort chip's menu.
    @MainActor
    private static func openEffort(_ app: XCUIApplication) -> String? {
        C.tap(app.buttons["agentChat.composer.effort"].firstMatch, "effort chip")
    }

    /// Picks the level `name` (its row may be marked "(Default)").
    @MainActor
    private static func pickEffort(_ app: XCUIApplication, _ name: String) -> String? {
        C.steps([
            { openEffort(app) },
            { C.tap(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch, name) },
            { C.pause(0.8); return nil },
        ])
    }

    @MainActor
    private static func pick(_ app: XCUIApplication, _ submenu: String, _ item: String) -> String? {
        C.steps([
            { openSubmenu(app, submenu) },
            { C.tap(app.buttons[item].firstMatch, item) },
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
            Scene(group: g, id: "claude-submenu", args: Self.chat, settle: 6) { app in
                C.steps([{ Self.openComposer(app) }, { Self.openSubmenu(app, "Claude") }])
            },
            Scene(group: g, id: "mode-submenu", args: Self.chat, settle: 6) { app in
                C.steps([{ Self.openComposer(app) }, { Self.openSubmenu(app, "Mode") }])
            },
            Scene(group: g, id: "effort-menu", args: Self.chat, settle: 6) { app in
                C.steps([{ Self.openComposer(app) }, { Self.openEffort(app) }])
            },
            Scene(group: g, id: "after-picks-sonnet-plan-high", args: Self.chat, settle: 6) { app in
                C.steps([
                    { Self.openComposer(app) },
                    { Self.pick(app, "Claude", "Sonnet 5.5") },
                    { Self.pick(app, "Mode", "Plan") },
                    { Self.pickEffort(app, "High") },
                ])
            },
            Scene(group: g, id: "after-picks-menu", args: Self.chat, settle: 6) { app in
                C.steps([
                    { Self.openComposer(app) },
                    { Self.pick(app, "Claude", "Sonnet 5.5") },
                    { Self.pick(app, "Mode", "Plan") },
                    { Self.pickEffort(app, "High") },
                    { C.tap(app.buttons["agentChat.composer.model"].firstMatch, "picker button") },
                ])
            },
            Scene(group: g, id: "large-text-rest", args: Self.chat + Self.largeText, settle: 6) { app in Self.openComposer(app) },
            Scene(group: g, id: "large-text-menu", args: Self.chat + Self.largeText, settle: 6) { app in
                C.steps([{ Self.openComposer(app) }, { C.tap(app.buttons["agentChat.composer.model"].firstMatch, "picker button") }])
            },
            Scene(group: g, id: "large-text-effort-menu", args: Self.chat + Self.largeText, settle: 6) { app in
                C.steps([{ Self.openComposer(app) }, { Self.openEffort(app) }])
            },
        ])
    }
}
