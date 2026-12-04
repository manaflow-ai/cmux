import XCTest

/// Redundant-UI audit (workspaces-20, chat-21): the cmux workspace's page right after Move Tab to
/// Workspace…, Move Tab to New Workspace and Mute Chat Notifications on its Claude chat, on mock
/// data. Each frame is taken a moment after the action, while a toast (4 s at least) would still
/// show. Before this change each one had a success toast ("Moved {tab} to cmux.com.", "Moved {tab}
/// to a new workspace.", "This chat's notifications arrive quietly on this iPhone."); after it,
/// the page shows only the result. See `UIStateCapture.swift`.
final class QuietActionToastsCaptureUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase
    private static let list = ["-cmux-mobile-tab", "workspaces"]
    private static let group = "quiet-action-toasts"

    /// The cmux workspace's page, opened on its first tab (the Claude chat "Refactor transport layer").
    @MainActor
    private static func openCmux(_ app: XCUIApplication) -> String? {
        C.steps([
            { C.tap(app.buttons["workspace.row.ws-cmux"], "ws-cmux row") },
            { C.pause(1.5); return nil },
        ])
    }

    /// Polls `condition` for up to `seconds` (a menu or sheet gives the test no signal to wait on).
    @MainActor
    private static func waitFor(_ seconds: Double, _ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if condition() { return true }
            C.pause(0.25)
        }
        return condition()
    }

    /// A row of the open page menu whose label starts with `title`, when it is on screen. The app's
    /// hidden Command Palette key has the same label and no size, so only a wide row counts.
    @MainActor
    private static func menuRow(_ app: XCUIApplication, _ title: String) -> XCUIElement? {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).allElementsBoundByIndex
            .first { $0.exists && $0.frame.width > 100 && $0.isHittable }
    }

    /// The current tab's page menu: the glyph in the address pill (bottom toolbar), or a tap on
    /// the current tab's chip in the middle of the top tab strip (horizontal tabs, the default).
    /// A second tap when the first opened nothing: a toast over the strip takes the first.
    @MainActor
    private static func pageMenu(_ app: XCUIApplication) -> String? {
        for _ in 0..<2 {
            let glyph = app.buttons["Page Menu"].firstMatch
            if glyph.exists, glyph.isHittable {
                glyph.tap()
            } else {
                let strip = C.any(app, "tabs.strip")
                guard strip.waitForExistence(timeout: 10), C.onScreen(strip) else { return "no Page Menu or tab strip" }
                app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY)).tap()
            }
            if waitFor(4, { menuRow(app, "Command Palette") != nil }) { return nil }
        }
        return "no page menu after two taps on the tab"
    }

    /// The command palette for the tab on screen: Cmd-Shift-P (the Mac's key, which the app takes
    /// from a hardware keyboard), else the page menu's Command Palette… row. Its search field has
    /// focus once it is up; `query` is typed there.
    @MainActor
    private static func palette(_ app: XCUIApplication, query: String) -> String? {
        let bar = app.navigationBars["Command Palette"].firstMatch
        app.typeKey("p", modifierFlags: [.command, .shift])
        if !bar.waitForExistence(timeout: 4) {
            if let miss = pageMenu(app) { return "no palette by Cmd-Shift-P; \(miss)" }
            guard let row = menuRow(app, "Command Palette") else { return "no Command Palette… row" }
            row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            guard bar.waitForExistence(timeout: 8) else { return "no command palette" }
        }
        C.pause(0.8)
        let field = app.searchFields.firstMatch
        if field.exists, C.onScreen(field) { field.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }
        C.pause(0.4)
        app.typeText(query)
        C.pause(0.8)
        return nil
    }

    /// The palette's action row (a page or card menu item) whose title starts with `title`. Only
    /// action rows: "Ask in New Agent Chat" lists the typed text as its subtitle.
    @MainActor
    private static func paletteRow(_ app: XCUIApplication, _ title: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'palette.row.menu.' AND label BEGINSWITH %@", title)).firstMatch
    }

    /// Runs the page menu's `title` row from the command palette (the menu is longer than the
    /// screen, and a tap to close it can land on one of its rows).
    @MainActor
    private static func run(_ app: XCUIApplication, _ title: String) -> String? {
        C.steps([
            { Self.palette(app, query: title) },
            { C.tap(Self.paletteRow(app, title), "\(title) palette row", timeout: 6) },
        ])
    }

    /// The title of the row a scene ran.
    @MainActor
    private final class Tapped { var title = "" }

    /// The chat's Mute / Unmute Chat Notifications row in the palette (its menu id).
    @MainActor
    private static func muteRow(_ app: XCUIApplication) -> XCUIElement {
        C.any(app, "palette.row.menu.agentChat.toggleNotificationMute")
    }

    /// Unmutes the chat when an earlier run left it muted (the list is kept in the keychain), so
    /// the light and dark runs both start unmuted and tap Mute Chat Notifications.
    @MainActor
    private static func startUnmuted(_ app: XCUIApplication) -> String? {
        if let miss = palette(app, query: "Chat Notifications") { return miss }
        let row = muteRow(app)
        guard row.waitForExistence(timeout: 6) else { return "no Chat Notifications palette row" }
        if row.label.hasPrefix("Unmute") {
            row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            C.pause(5)  // its toast (base) is gone before the scene's own tap
        } else {
            if let miss = C.tap(C.any(app, "palette.close"), "palette Close") { return miss }
            C.pause(1.0)
        }
        return nil
    }

    /// Mute Chat Notifications (after `startUnmuted`) from the palette; `tapped` gets its title.
    @MainActor
    private static func toggleMute(_ app: XCUIApplication, _ tapped: Tapped) -> String? {
        if let miss = palette(app, query: "Chat Notifications") { return miss }
        let row = muteRow(app)
        guard row.waitForExistence(timeout: 6) else { return "no Chat Notifications palette row" }
        tapped.title = row.label.hasPrefix("Unmute") ? "Unmute Chat Notifications" : "Mute Chat Notifications"
        return C.tap(row, "\(tapped.title) palette row")
    }

    /// The row's flipped title after a toggle, listed in the palette.
    @MainActor
    private static func showFlipped(_ app: XCUIApplication, _ tapped: Tapped) -> String? {
        let flipped = tapped.title == "Mute Chat Notifications" ? "Unmute Chat Notifications" : "Mute Chat Notifications"
        if let miss = palette(app, query: "Chat Notifications") { return miss }
        let row = muteRow(app)
        guard row.waitForExistence(timeout: 6) else { return "no Chat Notifications palette row" }
        return row.label.hasPrefix(flipped) ? nil : "the row says \(row.label), not \(flipped)"
    }

    @MainActor
    func testQuietActionToasts() {
        let g = Self.group
        capture([
            // Move Tab to Workspace… > cmux.com: the chat leaves this workspace's strip.
            Scene(group: g, id: "move-tab-to-workspace", args: Self.list) { app in
                C.steps([
                    { Self.openCmux(app) },
                    { Self.run(app, "Move Tab to Workspace") },
                    { C.tap(C.any(app, "move-to.ws-web"), "cmux.com row", timeout: 8) },
                    { C.pause(1.0); return nil },
                ])
            },
            // Move Tab to New Workspace.
            Scene(group: g, id: "move-tab-to-new-workspace", args: Self.list) { app in
                C.steps([
                    { Self.openCmux(app) },
                    { Self.run(app, "Move Tab to New Workspace") },
                    { C.pause(1.0); return nil },
                ])
            },
            // Mute (or Unmute) Chat Notifications on the Claude chat, a moment after the tap.
            Scene(group: g, id: "mute-chat", args: Self.list) { app in
                let tapped = Tapped()
                return C.steps([
                    { Self.openCmux(app) },
                    { Self.startUnmuted(app) },
                    { Self.toggleMute(app, tapped) },
                    { C.pause(1.0); return nil },
                ])
            },
            // The palette after the toggle: the row's title flipped (the only sign, as on the Mac).
            Scene(group: g, id: "mute-chat-menu-after", args: Self.list) { app in
                let tapped = Tapped()
                return C.steps([
                    { Self.openCmux(app) },
                    { Self.startUnmuted(app) },
                    { Self.toggleMute(app, tapped) },
                    { C.pause(1.5); return Self.showFlipped(app, tapped) },
                ])
            },
        ])
    }
}
