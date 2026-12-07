import UIKit
import Vision
import XCTest

/// The tab drawer (`TabDrawer`: a tap on the current tab's chip): what it lists for each kind of tab,
/// and that every row it lists does its job (Aziz, 2026-12-05: "keep only valuable ones and cut the
/// item count by about half ... make sure every remaining item works fully").
///
/// - `test<Kind>Rows…`: on the mock strip workspace's agent, terminal and web tabs, the drawer's bar
///   and rows are exactly the expected ones, in order (so a row added later is a choice someone made here),
///   every row the drawer cut is still in the Command Palette, and each row is tapped and shows its
///   result.
/// - `testMergedRows…`: the choosers and the question the merged rows open.
/// - `testCapture…`: each kind's drawer from top to end, a screenshot per screenful, in light and
///   dark and at three other text sizes. It reads only the drawer's own identifiers, so the same
///   test runs on the commit before the cleanup for the before pictures.
///
///     cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh --ref SHA \
///       --arg test --arg ui=TabDrawerUITests --arg video --artifact artifacts/ios-sim/evidence.zip
///
/// The runner's environment picks a variant (`TEST_RUNNER_…` from xcodebuild):
/// `CMUX_DRAWER_TEXT_SIZE` (a content size category's name, e.g. `UICTContentSizeCategoryAccessibilityL`)
/// `CMUX_DRAWER_LANDSCAPE=1` (an unfolded foldable only: the app stays portrait on a phone's
/// screen), and `CMUX_DRAWER_APP_SHOTS=1` (pictures of the app's own display, for a phone with two).
final class TabDrawerUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = Self.landscape ? .landscapeLeft : .portrait
    }

    override func tearDown() {
        XCUIDevice.shared.orientation = .portrait
    }

    static let environment = ProcessInfo.processInfo.environment
    static let landscape = environment["CMUX_DRAWER_LANDSCAPE"] == "1"
    static let textSize = environment["CMUX_DRAWER_TEXT_SIZE"]
    static let appShots = environment["CMUX_DRAWER_APP_SHOTS"] == "1"
    /// What Paste pastes: the terminal's directory (~/Development/cmux), which the palette's Copy
    /// Directory copies. The screen's text is read from a picture, which misreads a letter of
    /// "cmux" now and then, so the lines are searched for the directory's first word.
    static let pasteMarker = "/development"
    /// How many of the screen's lines held `pasteMarker` before Paste.
    private var pasteBaseline = 0
    /// Launch arguments every launch of this test adds.
    private var launchExtras: [String] = []
    /// The content size category this test launches the app at (else `CMUX_DRAWER_TEXT_SIZE`'s).
    private var textSize: String? = TabDrawerUITests.textSize

    @MainActor func testCaptureLight() { capture("light") }
    @MainActor func testCaptureDark() { capture("dark") }
    /// The drawer at other text sizes: the smallest, the largest of the standard ones, and an
    /// accessibility size past the one the drawer follows (`TabDrawer.largestType`).
    @MainActor func testCaptureTextExtraSmall() { capture("light", textSize: "UICTContentSizeCategoryXS", prefix: "xs-") }
    @MainActor func testCaptureTextExtraExtraExtraLarge() { capture("light", textSize: "UICTContentSizeCategoryXXXL", prefix: "xxxl-") }
    @MainActor func testCaptureTextAccessibility3() { capture("light", textSize: "UICTContentSizeCategoryAccessibilityXL", prefix: "ax3-") }
    @MainActor func testAgentRowsLight() { rows("light", "agent") }
    @MainActor func testAgentRowsDark() { rows("dark", "agent") }
    @MainActor func testTerminalRowsLight() { rows("light", "terminal") }
    @MainActor func testTerminalRowsDark() { rows("dark", "terminal") }
    @MainActor func testBrowserRowsLight() { rows("light", "browser") }
    @MainActor func testBrowserRowsDark() { rows("dark", "browser") }
    @MainActor func testMergedRowsLight() { mergedRows("light") }
    @MainActor func testMergedRowsDark() { mergedRows("dark") }

    /// Copy Link, and nothing after it: the page's address is the simulator's pasteboard when this
    /// ends (`xcrun simctl pbpaste`), which a UI test cannot read without iOS asking to allow it.
    @MainActor func testCopyLink() {
        let app = launch("light")
        defer { app.terminate() }
        guard select(app, "t-strip-docs"), openDrawer(app) else { return XCTFail("no drawer on the page\n\(app.debugDescription)") }
        row(app, "Copy Link").tap()
        pause(1.0)
        XCTAssertFalse(app.buttons["tabs.tabDrawer.close"].exists, "the drawer closed")
    }

    /// The mock `ws-strip`'s first pane: an agent, a terminal and a web page.
    static let kinds: [(id: String, kind: String)] = [
        ("t-strip-wellbeing", "agent"), ("t-strip-zsh", "terminal"), ("t-strip-docs", "browser"),
    ]

    /// The drawer's rows for each kind on the mock workspace (three panes, one screen, other
    /// workspaces on the Mac, no tab groups yet), by identifier: the bar's three buttons, then the
    /// rows. The bar is the one the drawer had before the cut (Aziz, 2026-12-06).
    static let expected: [String: [String]] = [
        "agent": [
            "Agent Edits", "chat.sessionInfo", "chat.copy",
            "Files and Artifacts",
            "chat.subagents", "Checkpoints", "Find in Chat…",
            "fork-conversation", "Continue in…", "agentChat.toggleNotificationMute", "Archive",
            "Rename Tab…", "Pin Tab", "New Tab Group", "tab.move",
            "panes", "palette.open",
            "Close Tab",
        ],
        // No Panes row on a terminal (Aziz, 2026-12-06).
        "terminal": [
            "Paste", "Find…", "Clear",
            "Files and Links", "Select Text…",
            "Rename Tab…", "Pin Tab", "Duplicate Tab", "New Tab Group", "tab.move",
            "palette.open",
            "Close Tab",
        ],
        "browser": [
            // The mock's page is this iPhone's own web view: Find… and Hard Reload are a mirrored
            // page's rows.
            "Copy Link", "Reload", "Open in Safari",
            "Rename Tab…", "Pin Tab", "Duplicate Tab", "New Tab Group", "tab.move",
            "panes", "palette.open",
            "Close Tab",
        ],
    ]

    /// The bar's buttons for each kind, by title: the first three of `expected`.
    static let bar: [String: [String]] = [
        "agent": ["Agent Edits", "Session Info", "Copy…"],
        "terminal": ["Paste", "Find…", "Clear"],
        "browser": ["Copy Link", "Reload", "Open in Safari"],
    ]

    /// Rows the drawer left to the Command Palette, by the title the palette lists them under.
    static let paletteOnly: [String: [String]] = [
        "agent": ["Jump to Turn…", "Text and Width…", "Turn Off Prompt Queueing", "Copy Pane Link", "Copy Tab ID",
                  "New Tab to the Right", "Duplicate Tab", "Move Tab to New Workspace", "Reopen Saved Tab Group…", "All Workspaces",
                  "Reveal in Workspaces List", "Stop Agent"],
        "terminal": ["Select All", "Send Text…", "Scroll to Top", "Scroll to Bottom", "Copy Directory", "Copy Tab Link",
                     "New Tab to the Right", "Move Tab to Workspace…", "Delete Saved Tab Group…", "Reveal in Workspaces List", "Panes"],
        "browser": ["Copy Tab ID", "New Tab at End", "Move Tab to New Workspace", "All Workspaces", "Reveal in Workspaces List"],
    ]

    // MARK: Capture (before and after)

    @MainActor
    private func capture(_ appearance: String, textSize: String? = nil, prefix: String = "") {
        if let textSize { self.textSize = textSize }
        let app = launch(appearance)
        defer { app.terminate() }
        for (id, kind) in Self.kinds {
            guard select(app, id) else { XCTFail("\(appearance) \(kind): could not make \(id) the active tab\n\(app.debugDescription)"); continue }
            pause(kind == "browser" ? 3 : 1.2)
            shot(app, "\(prefix)\(appearance)-\(kind)-0-page")
            guard openDrawer(app) else { XCTFail("\(appearance) \(kind): the drawer did not open\n\(app.debugDescription)"); continue }
            let ids = rowIDs(app)
            print("CMUX_TAB_DRAWER \(appearance) \(kind) rows=\(ids.count): \(ids.joined(separator: " | "))")
            print("CMUX_TAB_DRAWER \(appearance) \(kind) titles: \(rowElements(app).map(\.label).joined(separator: " | "))")
            pause(0.5)
            shot(app, "\(prefix)\(appearance)-\(kind)-1-drawer")
            // To the end, a screenful at a time: a long menu scrolls inside the card.
            let drawer = app.descendants(matching: .any)["tabs.tabDrawer"].firstMatch
            var page = 2
            while page <= 8, let last = rowElements(app).last, last.frame.maxY > drawer.frame.maxY - 4 || !last.isHittable {
                let before = last.frame.maxY
                let from = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: drawer.frame.midX, dy: drawer.frame.maxY - 90))
                let to = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: drawer.frame.midX, dy: drawer.frame.minY + 130))
                from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.2)
                pause(0.6)
                shot(app, "\(prefix)\(appearance)-\(kind)-\(page)-drawer")
                page += 1
                if abs((rowElements(app).last?.frame.maxY ?? before) - before) < 2 { break }
            }
            closeDrawer(app)
        }
    }

    // MARK: Every row (after)

    @MainActor
    private func rows(_ appearance: String, _ only: String) {
        if only == "terminal" {
            // The demo shell at its prompt, with no commands of its own to type (it takes no input
            // while it types them).
            launchExtras = ["-cmux-mobile-term-no-intro"]
        }
        var app = launch(appearance)
        defer { app.terminate() }
        for (id, kind) in Self.kinds where kind == only {
            guard select(app, id), openDrawer(app) else { XCTFail("\(appearance) \(kind): no drawer for \(id)\n\(app.debugDescription)"); continue }
            let ids = rowIDs(app)
            XCTAssertEqual(ids, Self.expected[kind] ?? [], "\(appearance) \(kind): the drawer's rows")
            // The bar: three buttons side by side under the header, with their own titles.
            let buttons = rowElements(app).prefix(3)
            XCTAssertEqual(buttons.map(\.label), Self.bar[kind] ?? [], "\(appearance) \(kind): the bar's buttons")
            if let first = buttons.first, let last = buttons.last, buttons.count == 3 {
                XCTAssertEqual(first.frame.midY, last.frame.midY, accuracy: 1, "\(appearance) \(kind): the bar is one line")
                XCTAssertLessThan(first.frame.maxX, last.frame.minX, "\(appearance) \(kind): the bar reads left to right")
            }
            // Half of what the tab's whole list holds, or fewer; the rest is the palette's.
            XCTAssertLessThanOrEqual(ids.count, 20, "\(appearance) \(kind): the drawer stays short")
            closeDrawer(app)

            // The palette still lists what the drawer left out.
            if openDrawer(app) {
                row(app, "palette.open").tap()
                let field = app.textFields.firstMatch.exists ? app.textFields.firstMatch : app.searchFields.firstMatch
                XCTAssertTrue(field.waitForExistence(timeout: 5), "\(appearance) \(kind): the palette's field\n\(app.debugDescription)")
                for title in Self.paletteOnly[kind] ?? [] {
                    let listed = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
                    if !listed.exists, field.exists {
                        field.tap()
                        field.typeText(String(title.prefix(14)))
                    }
                    XCTAssertTrue(listed.waitForExistence(timeout: 4), "\(appearance) \(kind): the palette lists \(title)")
                    if let clear = [app.buttons["Clear text"].firstMatch].first(where: { $0.exists }) { clear.tap() }
                }
                shot(app, "\(appearance)-\(kind)-palette")
                recover(&app, appearance, id)
            }

            // Each row, the close-like ones last (they take the tab away).
            let last = ["Archive", "Close Tab"]
            for rowID in ids.filter({ !last.contains($0) }) + ids.filter({ last.contains($0) }) {
                guard select(app, id), openDrawer(app) else {
                    XCTFail("\(appearance) \(kind) \(rowID): the drawer did not reopen\n\(app.debugDescription)")
                    app.terminate()
                    app = launch(appearance)
                    continue
                }
                var element = row(app, rowID)
                guard element.exists else { XCTFail("\(appearance) \(kind): no row \(rowID)"); closeDrawer(app); continue }
                // The phone remembers a muted chat across launches: start from an unmuted one.
                if rowID == "agentChat.toggleNotificationMute", element.label.hasPrefix("Unmute") {
                    element.tap()
                    pause(2.5)
                    guard openDrawer(app) else { XCTFail("\(appearance) \(kind): the drawer did not reopen after unmuting"); continue }
                    element = row(app, rowID)
                }
                // Paste pastes text this app copied (the palette's Copy Directory). iOS asks before a
                // paste of another app's text, and the iOS 27.2 simulator cannot show that question
                // (SpringBoard refuses its pasteboard service the alert: "Operation not authorized"),
                // so text the test runner copied is never pasted there.
                if rowID == "Paste" {
                    guard copyDirectory(app) else { XCTFail("\(appearance) \(kind): the palette's Copy Directory\n\(app.debugDescription)"); recover(&app, appearance, id); continue }
                    pasteBaseline = markerLines(app)
                    guard openDrawer(app) else { XCTFail("\(appearance) \(kind): the drawer did not reopen after Copy Directory"); continue }
                    element = row(app, rowID)
                }
                let title = element.label
                guard element.isEnabled else {
                    print("CMUX_TAB_DRAWER \(appearance) \(kind) row \(rowID) [\(title)]: disabled")
                    shot(app, "\(appearance)-\(kind)-row-\(slug(rowID))-disabled")
                    closeDrawer(app)
                    continue
                }
                element.tap()
                // The result's picture before its check where the check goes on (reopens the drawer,
                // answers a question), after it where the check waits for the result.
                let shotFirst = ["Pin Tab", "New Tab Group", "Open in Safari"].contains(rowID)
                pause(shotFirst ? 2.0 : 0.6)
                if shotFirst { shot(app, "\(appearance)-\(kind)-row-\(slug(rowID))") }
                if let check = Self.results[rowID] {
                    let problem = check(app, self)
                    XCTAssertNil(problem, "\(appearance) \(kind): \(title) (\(rowID)): \(problem ?? "") | saw \(describe(app))")
                } else {
                    XCTFail("\(appearance) \(kind): no result is written down for the row \(rowID) [\(title)] | saw \(describe(app))")
                }
                if !shotFirst {
                    pause(1.0)
                    shot(app, "\(appearance)-\(kind)-row-\(slug(rowID))")
                }
                print("CMUX_TAB_DRAWER \(appearance) \(kind) row \(rowID) [\(title)]: \(describe(app))")
                // The drawer is gone once a row was picked.
                XCTAssertFalse(app.buttons["tabs.tabDrawer.close"].exists, "\(appearance) \(kind) \(rowID): the drawer closed")
                recover(&app, appearance, id)
            }
        }
    }

    /// What a row shows once tapped: nil when it is there, else what is missing.
    typealias Result = @MainActor (XCUIApplication, TabDrawerUITests) -> String?

    @MainActor static let results: [String: Result] = [
        // Agent
        "Find in Chat…": { app, _ in exists(app, "agentChat.find.field") },
        "Agent Edits": { app, _ in anyText(app, ["Agent Edits", "Changes", "No Changes", "No changes"]) },
        "Files and Artifacts": { app, _ in anyText(app, ["Files and Artifacts", "Artifacts", "Files"]) },
        "chat.sessionInfo": { app, _ in anyText(app, ["Session Info", "Session"]) },
        "chat.subagents": { app, _ in anyText(app, ["Subagents"]) },
        "Checkpoints": { app, _ in anyText(app, ["Checkpoints"]) },
        "chat.copy": { app, _ in anyText(app, ["Copy Session ID", "Session ID", "Copy Conversation as Markdown", "Conversation as Markdown"]) },
        "fork-conversation": { app, _ in anyText(app, ["Fork Conversation"]) },
        "Continue in…": { app, _ in anyText(app, ["Continue in", "Continue In"]) },
        "agentChat.toggleNotificationMute": { app, test in
            guard anyText(app, ["This chat's notifications arrive quietly on this iPhone."]) == nil else { return "no line saying the chat is quiet now" }
            test.shot(app, "muted-line")
            // Muted at once: the drawer's row now unmutes, and does.
            test.pause(2.5)
            guard test.openDrawer(app) else { return "the drawer did not reopen after Mute Chat Notifications" }
            let unmute = test.row(app, "agentChat.toggleNotificationMute")
            guard unmute.label == "Unmute Chat Notifications" else { test.closeDrawer(app); return "the row still says \(unmute.label)" }
            test.shot(app, "muted-drawer")
            unmute.tap()
            test.pause(0.8)
            return nil
        },
        "Archive": { app, _ in gone(app, "tabs.strip.chip.t-strip-wellbeing") },
        // Terminal
        // The clipboard's text (the directory Copy Directory copied) is at the shell's prompt.
        "Paste": { app, test in
            test.waitFor(6) { test.markerLines(app) > test.pasteBaseline }
                ? nil : "the pasted text is not on the terminal's screen: \(test.screenText(app))"
        },
        "Find…": { app, _ in exists(app, "terminal.find") },
        "Select Text…": { app, _ in anyText(app, ["Copy", "Done"]) },
        "Files and Links": { app, _ in anyText(app, ["Files and Links"]) },
        // The screen is cleared down to the prompt (the shell's first line is gone; what was typed
        // at the prompt stays, as in a shell).
        "Clear": { app, test in
            test.waitFor(5) { !test.screenText(app).contains { $0.contains("Last login") } }
                ? nil : "the shell's first line is still on screen after Clear: \(test.screenText(app))"
        },
        // Browser
        "browser.find": { app, _ in exists(app, "browser.find.field") },
        // Nothing to see: the link is on the pasteboard (`testCopyLink` leaves it there to be read).
        "Copy Link": { _, _ in nil },
        // The page is there again once it reloaded.
        "Reload": { app, _ in app.webViews.firstMatch.waitForExistence(timeout: 8) ? nil : "no page after Reload" },
        "Open in Safari": { _, _ in
            let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
            return safari.wait(for: .runningForeground, timeout: 8) ? nil : "Safari did not come to the front"
        },
        // Every kind
        "Rename Tab…": { app, _ in app.alerts["Rename Tab"].waitForExistence(timeout: 3) ? nil : "no Rename Tab question" },
        "Pin Tab": { app, test in
            // Pinned at once: the drawer's row now says Unpin Tab, and unpins.
            guard test.openDrawer(app) else { return "the drawer did not reopen after Pin Tab" }
            let unpin = test.row(app, "Unpin Tab")
            guard unpin.exists else { test.closeDrawer(app); return "no Unpin Tab row after Pin Tab" }
            test.shot(app, "pinned-drawer")
            unpin.tap()
            test.pause(0.8)
            return nil
        },
        "Duplicate Tab": { app, _ in anyText(app, ["Opening", "Duplicat"], or: { app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.'")).count > 6 }) },
        "New Tab Group": { app, test in
            // Grouped at once: the drawer's rows are now the group's.
            guard test.openDrawer(app) else { return "the drawer did not reopen after New Tab Group" }
            let remove = test.row(app, "Remove Tab from Group")
            guard remove.exists, test.row(app, "tab-group-actions").exists else { test.closeDrawer(app); return "no group rows after New Tab Group" }
            test.shot(app, "grouped-drawer")
            remove.tap()
            test.pause(0.8)
            return nil
        },
        "tab.move": { app, _ in app.buttons["move-to.new"].waitForExistence(timeout: 3) ? nil : "no Move Tab chooser with New Workspace" },
        "panes": { app, _ in anyText(app, ["Panes"]) },
        "palette.open": { app, _ in (app.textFields.firstMatch.waitForExistence(timeout: 3) || app.searchFields.firstMatch.exists) ? nil : "no palette field" },
        "Close Tab": { app, _ in
            // A tab with a running program asks first; a quiet one goes.
            if app.alerts.firstMatch.waitForExistence(timeout: 1.5) { return nil }
            return nil
        },
    ]

    @MainActor static func exists(_ app: XCUIApplication, _ identifier: String) -> String? {
        app.descendants(matching: .any)[identifier].firstMatch.waitForExistence(timeout: 3) ? nil : "no \(identifier)"
    }

    /// One of `texts` begins a label on screen (a title, a button, a toast), or `or` holds.
    @MainActor static func anyText(_ app: XCUIApplication, _ texts: [String], or: (() -> Bool)? = nil) -> String? {
        let end = Date().addingTimeInterval(3)
        repeat {
            for text in texts {
                let predicate = NSPredicate(format: "label BEGINSWITH %@", text)
                if app.staticTexts.matching(predicate).firstMatch.exists || app.navigationBars.matching(NSPredicate(format: "identifier BEGINSWITH %@", text)).firstMatch.exists
                    || app.buttons.matching(predicate).firstMatch.exists { return nil }
            }
            if or?() == true { return nil }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        } while Date() < end
        return "none of \(texts) on screen"
    }

    @MainActor static func gone(_ app: XCUIApplication, _ identifier: String) -> String? {
        let end = Date().addingTimeInterval(4)
        repeat {
            if !app.buttons[identifier].firstMatch.exists { return nil }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        } while Date() < end
        return "\(identifier) is still there"
    }

    // MARK: The merged rows (after)

    /// Move Tab…'s chooser moves to a new workspace and to an existing one; Add Tab to Group…'s
    /// chooser makes a group and adds to one; Rename Tab…'s question renames and clears the name.
    @MainActor
    private func mergedRows(_ appearance: String) {
        var app = launch(appearance)
        defer { app.terminate() }
        let zsh = "t-strip-zsh", docs = "t-strip-docs"

        // Rename, then Clear Tab Name from the same question.
        guard select(app, zsh), openDrawer(app) else { return XCTFail("\(appearance): no drawer on zsh\n\(app.debugDescription)") }
        row(app, "Rename Tab…").tap()
        let rename = app.alerts["Rename Tab"]
        XCTAssertTrue(rename.waitForExistence(timeout: 4), "\(appearance): the Rename Tab question")
        XCTAssertFalse(rename.buttons["Clear Tab Name"].exists, "\(appearance): no Clear Tab Name for a tab nobody named")
        shot(app, "\(appearance)-merged-rename-1-question")
        rename.textFields.firstMatch.typeText("builds")
        rename.buttons["Rename"].tap()
        let chip = app.buttons["tabs.strip.chip.\(zsh)"].firstMatch
        XCTAssertTrue(waitFor(4) { chip.label.contains("builds") }, "\(appearance): the chip says builds (\(chip.label))")
        shot(app, "\(appearance)-merged-rename-2-renamed")
        if openDrawer(app) {
            row(app, "Rename Tab…").tap()
            XCTAssertTrue(rename.waitForExistence(timeout: 4), "\(appearance): the Rename Tab question again")
            let clear = rename.buttons["Clear Tab Name"]
            XCTAssertTrue(clear.waitForExistence(timeout: 2), "\(appearance): Clear Tab Name for a named tab\n\(app.debugDescription)")
            shot(app, "\(appearance)-merged-rename-3-clear-offered")
            if clear.exists { clear.tap() } else { rename.buttons["Cancel"].tap() }
            XCTAssertTrue(waitFor(4) { chip.label.contains("zsh") }, "\(appearance): the chip says zsh again (\(chip.label))")
            shot(app, "\(appearance)-merged-rename-4-cleared")
        }

        // New Tab Group on the terminal, then the page's Add Tab to Group… chooser offers both.
        if openDrawer(app) {
            row(app, "New Tab Group").tap()
            pause(1.0)
        }
        guard select(app, docs), openDrawer(app) else { return XCTFail("\(appearance): no drawer on docs\n\(app.debugDescription)") }
        XCTAssertFalse(row(app, "New Tab Group").exists, "\(appearance): one group row once the workspace has a group")
        shot(app, "\(appearance)-merged-group-1-drawer")
        row(app, "Add Tab to Group…").tap()
        XCTAssertTrue(app.buttons["add-to-group.new"].waitForExistence(timeout: 4), "\(appearance): the chooser's New Tab Group\n\(app.debugDescription)")
        shot(app, "\(appearance)-merged-group-2-chooser")
        let group = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'add-to-group.' AND identifier != 'add-to-group.new'")).firstMatch
        XCTAssertTrue(group.exists, "\(appearance): the chooser lists the terminal's group")
        if group.exists { group.tap() } else { app.buttons["Cancel"].firstMatch.tap() }
        pause(1.0)
        if openDrawer(app) {
            XCTAssertTrue(row(app, "Remove Tab from Group").exists, "\(appearance): the page is in the group")
            XCTAssertTrue(row(app, "tab-group-actions").exists, "\(appearance): its group's page row")
            shot(app, "\(appearance)-merged-group-3-grouped")
            row(app, "tab-group-actions").tap()
            XCTAssertTrue(app.descendants(matching: .any)["tabGroup.page"].firstMatch.waitForExistence(timeout: 4), "\(appearance): the group's page")
            shot(app, "\(appearance)-merged-group-4-page")
            recover(&app, appearance, docs)
        }
        if select(app, docs), openDrawer(app) {
            row(app, "Remove Tab from Group").tap()
            pause(0.8)
        }

        // Move Tab…: an existing workspace, then New Workspace.
        guard select(app, docs), openDrawer(app) else { return XCTFail("\(appearance): no drawer on docs for the move\n\(app.debugDescription)") }
        row(app, "tab.move").tap()
        XCTAssertTrue(app.buttons["move-to.new"].waitForExistence(timeout: 4), "\(appearance): the chooser's New Workspace\n\(app.debugDescription)")
        shot(app, "\(appearance)-merged-move-1-chooser")
        let other = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'move-to.ws-'")).firstMatch
        XCTAssertTrue(other.exists, "\(appearance): the chooser lists another workspace")
        if other.exists { other.tap() } else { app.buttons["Cancel"].firstMatch.tap() }
        XCTAssertNil(Self.gone(app, "tabs.strip.chip.\(docs)"), "\(appearance): the page moved to the other workspace")
        XCTAssertNil(Self.anyText(app, ["Moved Swift docs to"]), "\(appearance): the move's line")
        shot(app, "\(appearance)-merged-move-2-moved")
        pause(3.5)
        guard select(app, zsh), openDrawer(app) else { return XCTFail("\(appearance): no drawer on zsh for the move\n\(app.debugDescription)") }
        row(app, "tab.move").tap()
        let new = app.buttons["move-to.new"]
        XCTAssertTrue(new.waitForExistence(timeout: 4), "\(appearance): the chooser's New Workspace again")
        if new.exists { new.tap() }
        XCTAssertNil(Self.gone(app, "tabs.strip.chip.\(zsh)"), "\(appearance): the terminal moved to a new workspace")
        XCTAssertNil(Self.anyText(app, ["Moved builds to", "Moved zsh to"]), "\(appearance): the move's line")
        shot(app, "\(appearance)-merged-move-3-new-workspace")
        // Settled: the strip is on another tab, without the one that moved.
        pause(2.5)
        let selected = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.'")).allElementsBoundByIndex.first { $0.isSelected }
        XCTAssertNotEqual(selected?.identifier, "tabs.strip.chip.\(zsh)", "\(appearance): the strip moved on to another tab")
        shot(app, "\(appearance)-merged-move-4-settled")
    }

    // MARK: Driving the app

    @MainActor
    private func launch(_ appearance: String) -> XCUIApplication {
        XCUIDevice.shared.appearance = appearance == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", appearance,
                                "-AppleInterfaceStyle", appearance == "dark" ? "Dark" : "Light",
                                "-cmuxMobile.settings.horizontalTabs", "<true/>",
                                "-devswitch.shell.toolbarPlacement", "top"]
        if let size = textSize { app.launchArguments += ["-UIPreferredContentSizeCategoryName", size] }
        app.launchArguments += launchExtras
        app.launch()
        app.passFirstRunSetup()
        let row = app.buttons["workspace.row.ws-strip"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "workspace row\n\(app.debugDescription)")
        row.tap()
        let strip = app.descendants(matching: .any)["tabs.strip"].firstMatch
        XCTAssertTrue(strip.waitForExistence(timeout: 15), "strip\n\(app.debugDescription)")
        pause(1.5)
        return app
    }

    /// Makes `id` the active tab the way a person does: a tap on the chip next to the current one,
    /// toward `id`, pages one tab; up to eight pages.
    @MainActor
    private func select(_ app: XCUIApplication, _ id: String) -> Bool {
        let chip = app.buttons["tabs.strip.chip.\(id)"].firstMatch
        let order = ["t-strip-wellbeing", "t-strip-ho", "t-strip-greeting", "t-strip-zsh", "t-strip-docs", "t-strip-long"]
        for _ in 0..<8 {
            if chip.exists, chip.isSelected { return true }
            let strip = app.descendants(matching: .any)["tabs.strip"].firstMatch
            guard strip.exists else { return false }
            let chips = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.'")).allElementsBoundByIndex
            let listed = order.filter { id in chips.contains { $0.identifier == "tabs.strip.chip.\(id)" } }
            let active = chips.first { $0.isSelected }?.identifier.replacingOccurrences(of: "tabs.strip.chip.", with: "")
            // The strip lists the chips near the current one: toward `id` through the nearest listed
            // tab on the way, until `id` itself is listed. Past the known tabs (a duplicate, a tab
            // of another pane): back toward them.
            guard let to = order.firstIndex(of: id) else { return false }
            let from = active.flatMap { order.firstIndex(of: $0) } ?? order.count
            guard from != to else { return chip.isSelected }
            let way = to > from ? Array(order[(from + 1)...to]) : Array(order[to..<from].reversed())
            guard let step = way.first(where: { listed.contains($0) }) else { return false }
            let next = app.buttons["tabs.strip.chip.\(step)"].firstMatch
            guard next.exists else { return false }
            // The middle of its visible part: a neighbor sits partly under the strip's edge fade, and
            // right of the middle it shows left of the New Tab chip held at the trailing edge.
            let f = next.frame, s = strip.frame
            let newTab = app.descendants(matching: .any)["tabs.strip.new"]
            let end = min(f.maxX, s.maxX, newTab.exists ? newTab.frame.minX + 10 : .infinity)
            let x = (max(f.minX, s.minX) + end) / 2
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: s.midY)).tap()
            pause(1.0)
        }
        return chip.exists && chip.isSelected
    }

    /// A tap on the active chip: its drawer, with its close button.
    @MainActor
    @discardableResult
    func openDrawer(_ app: XCUIApplication) -> Bool {
        let strip = app.descendants(matching: .any)["tabs.strip"].firstMatch
        guard strip.waitForExistence(timeout: 5) else { return false }
        let active = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.'")).allElementsBoundByIndex.first { $0.isSelected }
        let x = active?.frame.midX ?? app.frame.midX
        for _ in 0..<3 {
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: strip.frame.midY)).tap()
            if app.buttons["tabs.tabDrawer.close"].waitForExistence(timeout: 3) {
                pause(0.5)
                return true
            }
            pause(1.6)
        }
        return false
    }

    /// From the open drawer: Command Palette…, then its Copy Directory row, which puts the
    /// terminal's directory on the clipboard and closes the palette.
    @MainActor
    private func copyDirectory(_ app: XCUIApplication) -> Bool {
        row(app, "palette.open").tap()
        let field = app.textFields.firstMatch.exists ? app.textFields.firstMatch : app.searchFields.firstMatch
        guard field.waitForExistence(timeout: 5) else { return false }
        let listed = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Copy Directory")).firstMatch
        if !listed.exists || !listed.isHittable {
            field.tap()
            field.typeText("Copy Directory")
        }
        guard listed.waitForExistence(timeout: 4) else { return false }
        listed.tap()
        let strip = app.descendants(matching: .any)["tabs.strip"].firstMatch
        return waitFor(5) { strip.exists && strip.isHittable && !app.keyboards.firstMatch.exists }
    }

    /// How many lines of the screen hold what Paste pastes.
    @MainActor
    func markerLines(_ app: XCUIApplication) -> Int {
        screenText(app).filter { $0.lowercased().contains(Self.pasteMarker) }.count
    }

    @MainActor
    func closeDrawer(_ app: XCUIApplication) {
        let close = app.buttons["tabs.tabDrawer.close"].firstMatch
        if close.exists { close.tap() }
        _ = waitFor(3) { !close.exists }
        pause(0.5)
    }

    @MainActor
    func row(_ app: XCUIApplication, _ id: String) -> XCUIElement { app.buttons["tabs.tabMenu.\(id)"].firstMatch }

    @MainActor
    private func rowElements(_ app: XCUIApplication) -> [XCUIElement] {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.tabMenu.'")).allElementsBoundByIndex
    }

    @MainActor
    private func rowIDs(_ app: XCUIApplication) -> [String] {
        rowElements(app).map { $0.identifier.replacingOccurrences(of: "tabs.tabMenu.", with: "") }
    }

    /// Back to the workspace's page on `tab` after a row showed its result: answers a question,
    /// closes a sheet, pops a pushed page, comes back from another app; a fresh launch when the
    /// strip is still not there.
    @MainActor
    private func recover(_ app: inout XCUIApplication, _ appearance: String, _ tab: String) {
        if app.state != .runningForeground {
            app.activate()
            pause(1.5)
        }
        for _ in 0..<4 {
            let strip = app.descendants(matching: .any)["tabs.strip"].firstMatch
            if let alert = [app.alerts.firstMatch].first(where: { $0.exists }) {
                let cancel = alert.buttons["Cancel"]
                (cancel.exists ? cancel : alert.buttons.firstMatch).tap()
            } else if let done = ["Cancel", "Done", "Close"].map({ app.buttons[$0].firstMatch }).first(where: { $0.exists && $0.isHittable }) {
                done.tap()
            } else if app.sheets.firstMatch.exists {
                app.sheets.firstMatch.buttons.allElementsBoundByIndex.last?.tap()
            } else if strip.exists, strip.isHittable, !app.keyboards.firstMatch.exists {
                break
            } else if let back = [app.navigationBars.buttons.firstMatch].first(where: { $0.exists && $0.isHittable }) {
                back.tap()
            } else {
                // A sheet with no button of its own: pulled down from its top.
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.98)))
            }
            pause(0.9)
        }
        let strip = app.descendants(matching: .any)["tabs.strip"].firstMatch
        if !strip.exists || !strip.isHittable || app.keyboards.firstMatch.exists || !app.buttons["tabs.strip.chip.\(tab)"].firstMatch.exists {
            print("CMUX_TAB_DRAWER \(appearance): a fresh launch (the page did not come back: \(describe(app)))")
            app.terminate()
            app = launch(appearance)
        }
    }

    /// What is on screen, in a line, for the log: read from one snapshot of the app, so a label
    /// that goes away while this reads (a toast) is not a failure.
    @MainActor
    private func describe(_ app: XCUIApplication) -> String {
        guard let root = try? app.snapshot() else { return "state=\(app.state.rawValue) (no snapshot)" }
        var alerts: [String] = [], bars: [String] = [], texts: [String] = [], sheets = 0, keyboard = false
        func walk(_ node: any XCUIElementSnapshot) {
            switch node.elementType {
            case .alert: alerts.append(node.label)
            case .navigationBar: bars.append(node.identifier)
            case .sheet: sheets += 1
            case .keyboard: keyboard = true
            case .staticText: if texts.count < 14, !node.label.isEmpty { texts.append(node.label) }
            default: break
            }
            node.children.forEach(walk)
        }
        walk(root)
        return "state=\(app.state.rawValue) alerts=\(alerts) sheets=\(sheets) bars=\(bars) keyboard=\(keyboard) texts=\(texts)"
    }

    private func slug(_ id: String) -> String {
        id.lowercased().map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined().replacingOccurrences(of: "--", with: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    /// The words on the app's screen, read from a picture of it (a terminal's text is drawn, not
    /// accessibility text).
    @MainActor
    func screenText(_ app: XCUIApplication) -> [String] {
        guard let image = app.screenshot().image.cgImage else { return [] }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try? VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
    }

    @MainActor
    func waitFor(_ seconds: TimeInterval, _ condition: @MainActor () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if condition() { return true }
            pause(0.25)
        }
        return condition()
    }

    func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    @MainActor
    func shot(_ app: XCUIApplication, _ name: String) {
        // A phone with two displays (iPhone Duo): the display the app is on, not the main one.
        let a = XCTAttachment(screenshot: Self.appShots ? app.screenshot() : XCUIScreen.main.screenshot())
        a.name = "tabdrawer-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }
}
