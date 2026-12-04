import XCTest

/// Redundant-UI audit (workspaces-20, chat-21): the workspace page right after Move Tab to
/// Workspace…, Move Tab to New Workspace and Mute Chat Notifications, on mock data. Each frame is
/// taken a moment after the action, while a toast would still show. Before this change each one
/// had a success toast ("Moved zsh to cmux.com.", "Moved zsh to a new workspace.", "This chat's
/// notifications arrive quietly on this iPhone."); after it, the page shows only the result. See
/// `UIStateCapture.swift`.
final class QuietActionToastsCaptureUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase
    private static let list = ["-cmux-mobile-tab", "workspaces"]
    private static let group = "quiet-action-toasts"

    @MainActor
    private static func openCmux(_ app: XCUIApplication) -> String? {
        C.steps([{ C.tap(app.buttons["workspace.row.ws-cmux"], "ws-cmux row") }, { C.pause(1.5); return nil }])
    }

    @MainActor
    private static func pageMenu(_ app: XCUIApplication) -> String? {
        C.tap(app.buttons["Page Menu"].firstMatch, "Page Menu")
    }

    /// The menu row `title`, scrolled to when the menu is taller than the screen.
    @MainActor
    private static func menuRow(_ app: XCUIApplication, _ title: String) -> String? {
        let row = app.buttons[title].firstMatch
        if !row.waitForExistence(timeout: 6) { return "no \(title) row" }
        for _ in 0..<4 where !row.isHittable { app.swipeUp() }
        return C.tap(row, title)
    }

    /// Mute or Unmute Chat Notifications, whichever the row says now (the list is kept in the
    /// keychain, so the dark run starts where the light run left it). Returns the title it tapped.
    @MainActor
    private final class Tapped { var title = "" }

    @MainActor
    private static func toggleMute(_ app: XCUIApplication, _ tapped: Tapped) -> String? {
        let mute = app.buttons["Mute Chat Notifications"].firstMatch
        let unmute = app.buttons["Unmute Chat Notifications"].firstMatch
        for _ in 0..<5 where !(mute.exists || unmute.exists) || !(mute.isHittable || unmute.isHittable) {
            if mute.exists || unmute.exists { app.swipeUp() } else { C.pause(1.0) }
        }
        let row = mute.exists ? mute : unmute
        guard row.exists else { return "no Mute/Unmute Chat Notifications row" }
        tapped.title = mute.exists ? "Mute Chat Notifications" : "Unmute Chat Notifications"
        return C.tap(row, tapped.title)
    }

    /// The Claude chat tab, from the workspace's tab strip or grid.
    @MainActor
    private static func openClaude(_ app: XCUIApplication) -> String? {
        let chip = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Claude'")).firstMatch
        if chip.waitForExistence(timeout: 6), C.onScreen(chip) {
            chip.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            C.pause(1.2)
            return nil
        }
        return C.steps([
            { C.tap(app.buttons["Tabs"].firstMatch, "Tabs button") },
            { C.pause(1.0); return C.tap(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Claude'")).firstMatch, "Claude card") },
            { C.pause(1.2); return nil },
        ])
    }

    @MainActor
    func testQuietActionToasts() {
        let g = Self.group
        capture([
            // Move Tab to Workspace… > cmux.com: the tab leaves the strip.
            Scene(group: g, id: "move-tab-to-workspace", args: Self.list) { app in
                C.steps([
                    { Self.openCmux(app) },
                    { Self.pageMenu(app) },
                    { Self.menuRow(app, "Move Tab to Workspace…") },
                    { C.tap(C.any(app, "move-to.ws-web"), "cmux.com row") },
                    { C.pause(0.6); return nil },
                ])
            },
            // Move Tab to New Workspace.
            Scene(group: g, id: "move-tab-to-new-workspace", args: Self.list) { app in
                C.steps([
                    { Self.openCmux(app) },
                    { Self.pageMenu(app) },
                    { Self.menuRow(app, "Move Tab to New Workspace") },
                    { C.pause(0.6); return nil },
                ])
            },
            // Mute (or Unmute) Chat Notifications on the Claude chat, a moment after the tap.
            Scene(group: g, id: "mute-chat", args: Self.list) { app in
                let tapped = Tapped()
                return C.steps([
                    { Self.openCmux(app) },
                    { Self.openClaude(app) },
                    { Self.pageMenu(app) },
                    { Self.toggleMute(app, tapped) },
                    { C.pause(0.6); return nil },
                ])
            },
            // The menu again after the toggle: its row's title flipped (the only sign, as on the Mac).
            Scene(group: g, id: "mute-chat-menu-after", args: Self.list) { app in
                let tapped = Tapped()
                return C.steps([
                    { Self.openCmux(app) },
                    { Self.openClaude(app) },
                    { Self.pageMenu(app) },
                    { Self.toggleMute(app, tapped) },
                    { C.pause(1.0); return Self.pageMenu(app) },
                    {
                        let flipped = tapped.title == "Mute Chat Notifications" ? "Unmute Chat Notifications" : "Mute Chat Notifications"
                        return app.buttons[flipped].firstMatch.waitForExistence(timeout: 6) ? nil : "no \(flipped) row after the toggle"
                    },
                ])
            },
        ])
    }
}
