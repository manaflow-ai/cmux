import XCTest

/// Before/after frames for the page menu's Mac rows (redundant-UI audit, workspaces-26/27):
/// an agent tab's and a browser tab's menu, top and scrolled to the end (no "All Workspaces",
/// no saved-group or Prompt Queueing rows). That those rows stay in the command palette is
/// PageMenuMacRowsTests' (kit).
/// Run with `ux-parity ui=PageMenuMacRowsCaptureUITests base=SHA` for both sides on one simulator.
final class PageMenuMacRowsCaptureUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase
    private static let list = ["-cmux-mobile-tab", "workspaces"]
    private static let group = "Page menu"

    /// ws-cmux opens on its agent tab (Claude); the DEBUG flag opens its page menu 1.5 s in.
    @MainActor
    private static func agentMenu(_ app: XCUIApplication) -> String? {
        steps([
            { tap(app.buttons["workspace.row.ws-cmux"], "ws-cmux row") },
            { pause(3.0); return nil },
            { wait(label(app, contains: "Reveal in Workspaces List"), "the agent page menu") },
        ])
    }

    /// The ws-cmux browser tab (Swift docs), then its Page Menu button.
    @MainActor
    private static func browserMenu(_ app: XCUIApplication) -> String? {
        steps([
            { tap(app.buttons["workspace.row.ws-cmux"], "ws-cmux row") },
            { pause(1.5); return tap(app.buttons["Tabs"].firstMatch, "Tabs button") },
            { tap(app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'docs' AND label ENDSWITH ', tab'")).firstMatch, "docs card") },
            { pause(2.0); return tap(app.buttons["Page Menu"].firstMatch, "Page Menu") },
            { wait(label(app, contains: "Reveal in Workspaces List"), "the browser page menu") },
        ])
    }

    /// Drags the open menu to its end (x 0.6 is inside the menu whether it hangs from the left or
    /// the right button).
    @MainActor
    private static func menuToEnd(_ app: XCUIApplication) -> String? {
        for _ in 0..<3 {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.8))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.15)))
        }
        return nil
    }

    @MainActor
    func testPageMenuMacRows() {
        let g = Self.group
        let menu = Self.list + ["-tabs-kit-demo-page-menu"]
        capture([
            Scene(group: g, id: "agent-menu", args: menu) { app in Self.agentMenu(app) },
            Scene(group: g, id: "agent-menu-end", args: menu) { app in
                C.steps([{ Self.agentMenu(app) }, { Self.menuToEnd(app) }])
            },
            Scene(group: g, id: "browser-menu-end", args: Self.list) { app in
                C.steps([{ Self.browserMenu(app) }, { Self.menuToEnd(app) }])
            },
        ])
    }
}
