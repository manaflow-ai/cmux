import XCTest

/// Capture-only: the screens where the app used to paint a highlight fill nobody asked for
/// (Aziz, 2026-12-05: "artificial highlighting like this unnecessarily in many places").
/// Run on the base and on the change to compare them; nothing here asserts.
///
/// - `find-prompt`: Find in Chat's current match in a prompt bubble (was a yellow block over the row).
/// - `find-answer`: Find in Chat's current match in an answer paragraph (was a yellow block over it).
/// - `artifact-line`: a file opened at a cited line, `src/mux.rs:20` (was a yellow band on line 20).
/// - `reveal`: Reveal in Workspaces List from a workspace's page menu (was a press fill fading on
///   the row); shots at several moments after the tap, while the old fill held and faded.
///
///     scripts/ios-live/ios-live test test ui=UnneededHighlightsCaptureUITests
final class UnneededHighlightsCaptureUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase
    private static let chat = ["-cmux-mobile-demo", "disclosure-chat"]
    private static let list = ["-cmux-mobile-tab", "workspaces"]

    @MainActor
    private static func moreItem(_ app: XCUIApplication, _ item: String) -> String? {
        steps([
            { tap(app.navigationBars.buttons["More"].firstMatch, "chat More", timeout: 30) },
            { tap(label(app, contains: item), item) },
        ])
    }

    /// The chat's title (its menu: Find in Chat, and on a workspace page Reveal in Workspaces List):
    /// the topmost button named for the demo chat, "Refactor transport layer".
    @MainActor
    private static func titleMenu(_ app: XCUIApplication) -> String? {
        let named = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Refactor transport'"))
        guard named.firstMatch.waitForExistence(timeout: 30) else { return "no chat title" }
        let top = named.allElementsBoundByIndex.filter { onScreen($0) && $0.frame.minY > 0 }.min { $0.frame.minY < $1.frame.minY }
        guard let top else { return "chat title not on screen" }
        return tap(top, "chat title")
    }

    /// The active tab's menu on a workspace page: a tap on the chip in the middle of the top strip
    /// opens the drawer that grows out of it (`ChipTabMenuUITests`).
    @MainActor
    private static func tabMenu(_ app: XCUIApplication) -> String? {
        let strip = any(app, "tabs.strip")
        guard strip.waitForExistence(timeout: 15), onScreen(strip) else { return "no tab strip" }
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY)).tap()
        pause(1.0)
        return nil
    }

    /// A row of an open menu by its title, scrolled to when below the fold. Only a row with a real
    /// width counts: the app's hidden key commands carry the same titles at no size.
    @MainActor
    private static func tapMenuRow(_ app: XCUIApplication, _ title: String) -> String? {
        for _ in 0..<5 {
            let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).allElementsBoundByIndex
                .first { $0.exists && $0.frame.width > 100 }
            if let row, row.isHittable {
                row.tap()
                return nil
            }
            // The drawer scrolls under the finger: a drag from its lower part up.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)))
            pause(0.8)
        }
        print("MENU-ROWS " + app.cells.buttons.allElementsBoundByIndex.map(\.label).joined(separator: " | "))
        return "no \(title) row"
    }

    @MainActor
    private static func find(_ app: XCUIApplication, _ query: String) -> String? {
        steps([
            { titleMenu(app) },
            { tap(label(app, contains: "Find in Chat"), "Find in Chat") },
            { wait(any(app, "agentChat.find.field"), "find field", timeout: 10) },
            { app.typeText(query); pause(2.0); return nil },
        ])
    }

    @MainActor
    private static func send(_ app: XCUIApplication, _ text: String) -> String? {
        steps([
            { wait(app.navigationBars.buttons["More"].firstMatch, "chat", timeout: 30) },
            { let bar = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Reply to'")).firstMatch
              if bar.waitForExistence(timeout: 10) { _ = tap(bar, "composer bar") }
              return showKeyboard(app, field: app.textViews["chat.composer.field"], "chat composer") },
            { app.typeText(text); return nil },
            { tap(app.buttons["Send"].firstMatch, "Send") },
        ])
    }

    @MainActor
    func testFindInChat() {
        let g = "highlights"
        capture([
            Scene(group: g, id: "find-prompt", args: Self.chat, settle: 6) { app in Self.find(app, "link framing") },
            Scene(group: g, id: "find-answer", args: Self.chat, settle: 6) { app in Self.find(app, "9-byte header") },
        ])
    }

    @MainActor
    func testArtifactLine() {
        let g = "highlights"
        capture([
            Scene(group: g, id: "artifact-line", args: Self.chat, settle: 6) { app in
                C.steps([
                    { Self.send(app, "Look at src/mux.rs:20 for me") },
                    { C.pause(3); app.swipeDown(); C.pause(1); return nil },
                    { Self.moreItem(app, "Files and Artifacts") },
                    { C.pause(1.5); return C.tap(C.label(app, contains: "mux.rs"), "mux.rs artifact") },
                    { C.pause(2.5); return nil },
                ])
            },
        ])
    }

    @MainActor
    func testRevealInList() {
        let g = "highlights"
        capture([
            Scene(group: g, id: "reveal", args: Self.list) { [unowned self] app in
                let look = XCUIDevice.shared.appearance == .dark ? "dark" : "light"
                let miss = C.steps([
                    { C.tap(app.buttons["workspace.row.ws-cmux"], "ws-cmux row") },
                    { C.pause(2.0); return Self.tabMenu(app) },
                    { Self.tapMenuRow(app, "Reveal in Workspaces List") },
                ])
                guard miss == nil else { return miss }
                let start = Date()
                for at in [0.5, 0.8, 1.1, 1.4, 1.8] {
                    let left = at - Date().timeIntervalSince(start)
                    if left > 0 { C.pause(left) }
                    let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
                    shot.lifetime = .keepAlways
                    shot.name = "uistate~~\(g)~~reveal-t\(Int(at * 10))~~\(look)"
                    self.add(shot)
                }
                return nil
            },
        ])
    }
}
