import XCTest

/// Capture-only: the screens where the app used to paint a highlight fill nobody asked for
/// (Aziz, 2026-12-05: "artificial highlighting like this unnecessarily in many places").
/// Run on the base and on the change to compare them; nothing here asserts.
///
/// - `find-prompt`: Find in Chat's current match in a prompt bubble (was a yellow block over the row).
/// - `find-answer`: Find in Chat's current match in an answer paragraph (was a yellow block over it).
///
///     scripts/ios-live/ios-live test test ui=UnneededHighlightsCaptureUITests
final class UnneededHighlightsCaptureUITests: UIStateCaptureCase {
    private static let chat = ["-cmux-mobile-demo", "disclosure-chat"]

    /// The chat's title opens its menu (Find in Chat): the topmost button named for the demo chat,
    /// "Refactor transport layer".
    @MainActor
    private static func titleMenu(_ app: XCUIApplication) -> String? {
        let named = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Refactor transport'"))
        guard named.firstMatch.waitForExistence(timeout: 30) else { return "no chat title" }
        let top = named.allElementsBoundByIndex.filter { onScreen($0) && $0.frame.minY > 0 }.min { $0.frame.minY < $1.frame.minY }
        guard let top else { return "chat title not on screen" }
        return tap(top, "chat title")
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
    func testFindInChat() {
        let g = "highlights"
        capture([
            Scene(group: g, id: "find-prompt", args: Self.chat, settle: 6) { app in Self.find(app, "link framing") },
            Scene(group: g, id: "find-answer", args: Self.chat, settle: 6) { app in Self.find(app, "9-byte header") },
        ])
    }
}
