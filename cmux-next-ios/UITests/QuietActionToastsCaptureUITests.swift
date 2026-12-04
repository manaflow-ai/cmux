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

    /// A row of the open page menu or palette whose label starts with `title`.
    @MainActor
    private static func row(_ app: XCUIApplication, _ title: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
    }

    /// The current tab's page menu: the glyph in the address pill (bottom toolbar), or a tap on
    /// the current tab's chip in the middle of the top tab strip (horizontal tabs, the default).
    /// Open once its Command Palette… row is listed.
    @MainActor
    private static func pageMenu(_ app: XCUIApplication) -> String? {
        let glyph = app.buttons["Page Menu"].firstMatch
        if glyph.exists, glyph.isHittable {
            glyph.tap()
        } else {
            let strip = C.any(app, "tabs.strip")
            guard strip.waitForExistence(timeout: 10), C.onScreen(strip) else { return "no Page Menu or tab strip" }
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY)).tap()
        }
        return row(app, "Command Palette").waitForExistence(timeout: 6) ? nil : "no page menu"
    }

    /// Runs the page menu's `title` row: from the menu when the row is on screen, else through the
    /// menu's Command Palette…, searched for `query` (a long menu loads only the rows it shows).
    @MainActor
    private static func run(_ app: XCUIApplication, _ title: String, query: String) -> String? {
        if let miss = pageMenu(app) { return miss }
        C.pause(0.6)
        let inMenu = row(app, title)
        if inMenu.exists, C.onScreen(inMenu), inMenu.isHittable {
            print("QUIET-TOASTS \(title): from the page menu")
            return C.tap(inMenu, title)
        }
        print("QUIET-TOASTS \(title): through the command palette")
        return C.steps([
            { C.tap(row(app, "Command Palette"), "Command Palette… row") },
            { C.wait(C.any(app, "palette"), "command palette", timeout: 8) },
            { C.pause(0.8); app.typeText(query); C.pause(0.8); return nil },
            {
                let found = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'palette.row.' AND label BEGINSWITH %@", title)).firstMatch
                return C.tap(found, "\(title) palette row", timeout: 6)
            },
        ])
    }

    /// The title of the row a scene ran.
    @MainActor
    private final class Tapped { var title = "" }

    /// The Mute or Unmute Chat Notifications row, whichever the menu shows (the list is kept on
    /// the phone, so a run can start muted); `tapped` gets the title it ran.
    @MainActor
    private static func toggleMute(_ app: XCUIApplication, _ tapped: Tapped) -> String? {
        if let miss = pageMenu(app) { return miss }
        C.pause(0.6)
        let unmute = row(app, "Unmute Chat Notifications")
        tapped.title = unmute.exists ? "Unmute Chat Notifications" : "Mute Chat Notifications"
        let inMenu = row(app, tapped.title)
        if inMenu.exists, C.onScreen(inMenu), inMenu.isHittable {
            print("QUIET-TOASTS \(tapped.title): from the page menu")
            return C.tap(inMenu, tapped.title)
        }
        print("QUIET-TOASTS \(tapped.title): through the command palette")
        return C.steps([
            { C.tap(row(app, "Command Palette"), "Command Palette… row") },
            { C.wait(C.any(app, "palette"), "command palette", timeout: 8) },
            { C.pause(0.8); app.typeText("Chat Notifications"); C.pause(0.8); return nil },
            {
                let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'palette.row.' AND label CONTAINS 'Chat Notifications'"))
                let found = rows.firstMatch
                guard found.waitForExistence(timeout: 6) else { return "no Chat Notifications palette row" }
                tapped.title = found.label.hasPrefix("Unmute") ? "Unmute Chat Notifications" : "Mute Chat Notifications"
                return C.tap(found, "\(tapped.title) palette row")
            },
        ])
    }

    @MainActor
    func testQuietActionToasts() {
        let g = Self.group
        capture([
            // Move Tab to Workspace… > cmux.com: the chat leaves this workspace's strip.
            Scene(group: g, id: "move-tab-to-workspace", args: Self.list) { app in
                C.steps([
                    { Self.openCmux(app) },
                    { Self.run(app, "Move Tab to Workspace", query: "Move Tab to Workspace") },
                    { C.tap(C.any(app, "move-to.ws-web"), "cmux.com row") },
                    { C.pause(0.6); return nil },
                ])
            },
            // Move Tab to New Workspace.
            Scene(group: g, id: "move-tab-to-new-workspace", args: Self.list) { app in
                C.steps([
                    { Self.openCmux(app) },
                    { Self.run(app, "Move Tab to New Workspace", query: "Move Tab to New Workspace") },
                    { C.pause(0.6); return nil },
                ])
            },
            // Mute (or Unmute) Chat Notifications on the Claude chat, a moment after the tap.
            Scene(group: g, id: "mute-chat", args: Self.list) { app in
                let tapped = Tapped()
                return C.steps([
                    { Self.openCmux(app) },
                    { Self.toggleMute(app, tapped) },
                    { C.pause(0.6); return nil },
                ])
            },
            // The page menu again after the toggle: its row's title flipped (the only sign, as on the Mac).
            Scene(group: g, id: "mute-chat-menu-after", args: Self.list) { app in
                let tapped = Tapped()
                return C.steps([
                    { Self.openCmux(app) },
                    { Self.toggleMute(app, tapped) },
                    { C.pause(1.5); return Self.pageMenu(app) },
                    {
                        let flipped = tapped.title == "Mute Chat Notifications" ? "Unmute Chat Notifications" : "Mute Chat Notifications"
                        let inMenu = Self.row(app, flipped)
                        if inMenu.waitForExistence(timeout: 3), C.onScreen(inMenu), inMenu.isHittable { return nil }
                        // The row is below the menu's fold: the palette lists it under the same title.
                        return C.steps([
                            { C.tap(Self.row(app, "Command Palette"), "Command Palette… row") },
                            { C.wait(C.any(app, "palette"), "command palette", timeout: 8) },
                            { C.pause(0.8); app.typeText("Chat Notifications"); C.pause(0.8); return nil },
                            {
                                let found = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'palette.row.' AND label BEGINSWITH %@", flipped)).firstMatch
                                return found.waitForExistence(timeout: 6) ? nil : "no \(flipped) row after the toggle"
                            },
                        ])
                    },
                ])
            },
        ])
    }
}
