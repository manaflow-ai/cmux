import XCTest

/// The diff screens (CmuxMobileDiff), light and dark. See `UIStateCapture.swift`.
/// - The chat's Agent Edits list and its file (`disclosure-chat` demo: the agent wrote
///   transport-report.html), each not viewed and viewed.
/// - A file from a two-file turn (the list rig's diff screen, `CMUX_MOBILE_LIST_SCREEN=diff`: Large.swift,
///   Previous file enabled), not viewed and viewed.
/// Every launch starts with no viewed marks (`-cmuxMobile.diff.viewed ()` in the argument domain).
final class DiffSaidOnceCaptureUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase
    static let noMarks = ["-cmuxMobile.diff.viewed", "()"]
    static let chat = ["-cmux-mobile-demo", "disclosure-chat"] + noMarks
    static let file = "transport-report.html"
    static let rig = ["CMUX_MOBILE_LIST_SCREEN": "diff", "CMUX_MOBILE_LIST_COUNT": "3", "CMUX_MOBILE_LIST_PASSES": "0"]
    static let rigFile = "Large.swift"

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

    /// Agent Edits > transport-report.html.
    @MainActor
    static func openFile(_ app: XCUIApplication) -> String? {
        C.steps([
            { openAgentEdits(app) },
            { C.tap(C.label(app, contains: file), file) },
            { C.wait(app.navigationBars[file].firstMatch, "\(file) screen") },
            { C.pause(1.5); return nil },
        ])
    }

    /// The rig opens the last turn's second file on its own.
    @MainActor
    static func waitForRigFile(_ app: XCUIApplication) -> String? {
        C.steps([{ C.wait(app.navigationBars[rigFile].firstMatch, "\(rigFile) screen", timeout: 30) }, { C.pause(1.5); return nil }])
    }

    /// The sticky header's check (the bottom bar's button, where there is one, is "Mark Viewed").
    @MainActor
    static func markViewed(_ app: XCUIApplication) -> String? {
        C.steps([{ C.tap(app.buttons["Mark as viewed"].firstMatch, "header check") }, { C.pause(1.2); return nil }])
    }

    @MainActor
    func testDiffScreens() {
        let g = "Diff said once"
        capture([
            Scene(group: g, id: "changes-not-viewed", args: Self.chat, settle: 6) { app in Self.openAgentEdits(app) },
            Scene(group: g, id: "changes-viewed", args: Self.chat, settle: 6) { app in
                C.steps([{ Self.openAgentEdits(app) }, { Self.markViewed(app) }])
            },
            Scene(group: g, id: "file-not-viewed", args: Self.chat, settle: 6) { app in Self.openFile(app) },
            Scene(group: g, id: "file-viewed", args: Self.chat, settle: 6) { app in
                C.steps([{ Self.openFile(app) }, { Self.markViewed(app) }])
            },
            Scene(group: g, id: "turn-file-not-viewed", args: Self.noMarks, env: Self.rig, settle: 5) { app in Self.waitForRigFile(app) },
            Scene(group: g, id: "turn-file-viewed", args: Self.noMarks, env: Self.rig, settle: 5) { app in
                C.steps([{ Self.waitForRigFile(app) }, { Self.markViewed(app) }])
            },
        ])
    }

    /// The same, asserted: the file count said once (the list's first row, not the nav bar),
    /// one Viewed control on the file screen, and no instruction once it is viewed.
    @MainActor
    func testSaidOnce() {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES"] + Self.chat
        app.launch()
        C.pause(6)
        pickTeamIfAsked(app)
        XCTAssertNil(Self.openAgentEdits(app))
        XCTAssertTrue(app.staticTexts["1 file changed"].firstMatch.exists, "the list's first row says the count")
        let navCount = app.navigationBars.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] ' file'"))
        XCTAssertEqual(navCount.count, 0, "the nav subtitle does not say the count again")

        XCTAssertNil(C.tap(C.label(app, contains: Self.file), Self.file))
        XCTAssertTrue(app.navigationBars[Self.file].firstMatch.waitForExistence(timeout: 20))
        let viewedControls = NSPredicate(format: "label IN %@", ["Mark as viewed", "Viewed", "Mark Viewed"])
        XCTAssertEqual(app.buttons.matching(viewedControls).count, 1, "one Viewed control on the file screen (the header's)")
        app.buttons["Mark as viewed"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Viewed"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons.matching(viewedControls).count, 1)
        XCTAssertFalse(C.label(app, contains: "Tap Viewed").exists, "a viewed file collapses with no instruction")
        app.terminate()
    }
}
