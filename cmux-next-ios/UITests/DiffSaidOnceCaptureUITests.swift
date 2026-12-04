import XCTest

/// The chat's Agent Edits screens (CmuxMobileDiff), light and dark, on the `disclosure-chat` demo:
/// the Changes list and one file (LinkDialer.swift), each not viewed and viewed. Every launch starts
/// with no viewed marks (`-cmuxMobile.diff.viewed ()` in the argument domain), so scene order does
/// not matter. See `UIStateCapture.swift`.
final class DiffSaidOnceCaptureUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase
    static let chat = ["-cmux-mobile-demo", "disclosure-chat", "-cmuxMobile.diff.viewed", "()"]
    static let file = "LinkDialer.swift"

    /// The chat's title menu ("<title>, <agent> in <workspace>") > Agent Edits.
    @MainActor
    static func openAgentEdits(_ app: XCUIApplication) -> String? {
        let title = app.navigationBars.buttons.matching(NSPredicate(format: "label CONTAINS ' in '")).firstMatch
        return C.steps([
            { C.tap(title, "chat title menu", timeout: 30) },
            { C.tap(app.buttons["Agent Edits"].firstMatch, "Agent Edits") },
            { C.wait(C.label(app, contains: file), "\(file) in Agent Edits") },
            { C.pause(1.0); return nil },
        ])
    }

    /// Agent Edits > LinkDialer.swift.
    @MainActor
    static func openFile(_ app: XCUIApplication) -> String? {
        C.steps([
            { openAgentEdits(app) },
            { C.tap(C.label(app, contains: file), file) },
            { C.wait(app.navigationBars[file].firstMatch, "\(file) screen") },
            { C.pause(1.5); return nil },
        ])
    }

    @MainActor
    func testDiffScreens() {
        let g = "Diff said once"
        capture([
            Scene(group: g, id: "changes-not-viewed", args: Self.chat, settle: 6) { app in Self.openAgentEdits(app) },
            Scene(group: g, id: "changes-one-viewed", args: Self.chat, settle: 6) { app in
                // The second row's check (LinkDialer.swift).
                C.steps([
                    { Self.openAgentEdits(app) },
                    { C.tap(app.buttons.matching(identifier: "Mark as viewed").element(boundBy: 1), "LinkDialer row check") },
                    { C.pause(1.0); return nil },
                ])
            },
            Scene(group: g, id: "file-not-viewed", args: Self.chat, settle: 6) { app in Self.openFile(app) },
            Scene(group: g, id: "file-viewed", args: Self.chat, settle: 6) { app in
                // The sticky header's check.
                C.steps([
                    { Self.openFile(app) },
                    { C.tap(app.buttons["Mark as viewed"].firstMatch, "header check") },
                    { C.pause(1.0); return nil },
                ])
            },
        ])
    }
}
