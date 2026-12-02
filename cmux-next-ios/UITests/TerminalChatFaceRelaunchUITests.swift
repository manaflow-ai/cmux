import XCTest

/// Each terminal tab's Chat or Terminal face is kept across a real relaunch (Leo, 2026-11-17: "A tab
/// reopens on Chat or Terminal, whichever you left it on."). Mock data with
/// `CMUX_MOBILE_MOCK_TERMINAL_AGENTS=1` lists two workspaces whose terminal runs Claude Code
/// (tab link 16) or Codex (tab link 32); Settings → Terminal → Terminal and Chat Toggle is on. The
/// person shows Claude Code's chat and Codex's terminal (through its chat and back), the app is
/// terminated and launched again, and each tab opens on the face it was left on. The faces go
/// through the file a signed-in account keeps (`KeptTerminalChats`, under the mock account).
///
/// The face is read from the page menu's row: "Show Terminal" on the chat face, "Show Chat" on the
/// terminal. Every step attaches a screenshot (`ui-attachments` in the fleet step's artifact).
final class TerminalChatFaceRelaunchUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    static func tabLink(_ number: Int) -> URL {
        URL(string: "cmux://tab/tab_" + String(format: "%032x", number))!
    }

    static let claude = (workspace: "ws-term-claude", link: tabLink(16), title: "claude")
    static let codex = (workspace: "ws-term-codex", link: tabLink(32), title: "codex")
    /// The open tab's title: a terminal's bottom pill is its title, and a tap on it opens the page menu.
    var title = ""

    @MainActor
    func launch(_ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_TERMINAL_AGENTS"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "home", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.terminalChatToggle", "YES"] + extra
        app.launch()
        let choose = app.scrollViews["setup.teams.choose"]
        if choose.waitForExistence(timeout: 10) { app.buttons["Manaflow"].tap() }
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 30), "shell\n\(app.debugDescription)")
        return app
    }

    @MainActor
    func open(_ app: XCUIApplication, _ target: (workspace: String, link: URL, title: String)) {
        title = target.title
        app.open(target.link)
        let page = app.descendants(matching: .any)["workspace.\(target.workspace)"]
        XCTAssertTrue(page.waitForExistence(timeout: 15), "workspace \(target.workspace)\n\(app.debugDescription)")
    }

    /// The page menu's Show Chat / Show Terminal row; the menu stays open. A terminal's bottom pill
    /// shows only its title (no page-menu glyph): a tap on the title opens the menu.
    @MainActor
    func faceRow(_ app: XCUIApplication) -> XCUIElement? {
        let glyph = app.buttons["Page Menu"].firstMatch
        let pill = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "\(title), ")).firstMatch
        let row = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH 'Show Chat' OR label BEGINSWITH 'Show Terminal'")).firstMatch
        // A collapsed pill takes its first tap to expand.
        for _ in 0..<2 {
            if pill.waitForExistence(timeout: 10), pill.isHittable {
                pill.tap()
            } else if glyph.exists, glyph.isHittable {
                glyph.tap()
            }
            if row.waitForExistence(timeout: 5) { return row }
        }
        attach(app, "no-face-row-\(title)")
        print("CMUX_MOBILE_UI_NO_FACE_ROW keyboard=\(app.keyboards.firstMatch.exists) pill=\(pill.exists)/\(pill.isHittable) glyph=\(glyph.exists)")
        return nil
    }

    /// The face the open tab shows ("chat" or "terminal"), read from the page menu, which closes again.
    @MainActor
    func face(_ app: XCUIApplication) -> String? {
        guard let row = faceRow(app) else { return nil }
        let face = row.label.hasPrefix("Show Terminal") ? "chat" : "terminal"
        closeMenu(app, row)
        return face
    }

    /// Closes the page menu with a tap outside it on the status bar row. A tap on the page itself
    /// lands on the terminal, which takes focus and raises the keyboard: the bottom pill then never
    /// turns hittable again and the next `faceRow` finds no row.
    @MainActor
    func closeMenu(_ app: XCUIApplication, _ row: XCUIElement) {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.02)).tap()
        if row.waitForNonExistence(timeout: 3) { return }
        attach(app, "menu-still-open-\(title)")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.02)).tap()
        if row.waitForNonExistence(timeout: 3) { return }
        // Status-bar taps can leave the menu open (run 9eabb5ef's step-16 screenshot: the menu
        // still up, the terminal's text probe hidden under it). Last resort: the page's left
        // gutter beside the menu; a tap that dismisses a menu is not passed to the terminal.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.04, dy: 0.6)).tap()
        _ = row.waitForNonExistence(timeout: 5)
    }

    /// Waits until the open tab shows `wanted` (the kept face lands once the file is read).
    @MainActor
    func expectFace(_ app: XCUIApplication, _ wanted: String, _ step: String) {
        var seen: String?
        for _ in 0..<8 {
            seen = face(app)
            if seen == wanted { break }
            RunLoop.current.run(until: Date().addingTimeInterval(1))
        }
        attach(app, step)
        XCTAssertEqual(seen, wanted, "\(step): the tab shows \(seen ?? "no face row")\n\(app.debugDescription)")
    }

    /// Starts the open tab on its terminal. A fresh install opens there; a face an earlier test
    /// in this class left is kept across launches (the simulator's app data outlives a test), so
    /// a tab left on chat is put back first.
    @MainActor
    func startOnTerminal(_ app: XCUIApplication, _ step: String) {
        if face(app) == "chat" { show(app, "terminal") }
        expectFace(app, "terminal", step)
    }

    /// A tap on the page menu's row that shows `face`.
    @MainActor
    func show(_ app: XCUIApplication, _ face: String) {
        let row = faceRow(app)
        let rowTitle = face == "chat" ? "Show Chat" : "Show Terminal"
        XCTAssertEqual(row?.label.hasPrefix(rowTitle), true, "no \(rowTitle) row\n\(app.debugDescription)")
        row?.tap()
    }

    @MainActor
    func testEachTabReopensOnTheFaceItWasLeftOn() throws {
        var app = launch()

        // Claude Code: opens on its terminal; the person shows its chat.
        open(app, Self.claude)
        startOnTerminal(app, "01-claude-opens-on-terminal")
        show(app, "chat")
        expectFace(app, "chat", "02-before-relaunch-claude-on-chat")

        // Codex: the person shows its chat, then its terminal again.
        open(app, Self.codex)
        show(app, "chat")
        expectFace(app, "chat", "03-codex-on-chat")
        show(app, "terminal")
        expectFace(app, "terminal", "04-before-relaunch-codex-on-terminal")

        // The write is one main-actor turn and a utility-queue write; give it time, then relaunch.
        RunLoop.current.run(until: Date().addingTimeInterval(3))
        app.terminate()
        app = launch()

        open(app, Self.claude)
        expectFace(app, "chat", "05-after-relaunch-claude-on-chat")
        open(app, Self.codex)
        expectFace(app, "terminal", "06-after-relaunch-codex-on-terminal")
    }

    /// Leo, 2026-11-16: "it's not usable like the regular gui". A terminal's Chat face has the
    /// regular chat's composer, and a prompt sent there is typed into the terminal that runs the
    /// session (#44137). On mock data the terminal is the DEBUG mock shell, which echoes what it is
    /// typed: the Terminal face then shows the line. The mock shell starts at its prompt
    /// (`-cmux-mobile-term-no-intro`: it drops keys while a scripted command runs), and the page's
    /// DEBUG text probe (`-cmux-mobile-terminal-text-probe`) carries the screen's rows as read from
    /// Ghostty's grid, so the test reads what the terminal holds, not the Metal layer's pixels.
    @MainActor
    func testAPromptOnTheChatFaceIsTypedIntoItsTerminal() throws {
        let app = launch(["-cmux-mobile-term-no-intro", "-cmux-mobile-terminal-text-probe"])
        open(app, Self.claude)
        startOnTerminal(app, "11-claude-opens-on-terminal")
        show(app, "chat")
        expectFace(app, "chat", "12-claude-on-chat")

        // The regular chat's composer, under the View Only chat. The collapsed capsule's label is
        // the chat's title ("Reply…" until the agent names it, issue 51331): found by its id.
        let bar = app.descendants(matching: .any)["agentChat.composer.collapsed"].firstMatch
        let field = app.textViews["chat.composer.field"].firstMatch
        if !field.waitForExistence(timeout: 5) {
            XCTAssertTrue(bar.waitForExistence(timeout: 15), "the Chat face shows a composer\n\(app.debugDescription)")
            // On the Chat face a status-bar tap can leave the page menu open (step 12's screenshot,
            // run 4a32a3ce): the first tap on the capsule then only closes the menu. Tap again.
            for _ in 0..<3 where !field.exists {
                if bar.exists { bar.tap() }
                _ = field.waitForExistence(timeout: 4)
            }
        }
        XCTAssertTrue(field.waitForExistence(timeout: 10), "the composer opens\n\(app.debugDescription)")
        attach(app, "13-chat-face-composer")
        for _ in 0..<5 where !((field.value(forKey: "hasKeyboardFocus") as? Bool) ?? false) {
            field.tap()
            _ = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasKeyboardFocus == true"),
                                                                 object: field)], timeout: 2)
        }
        field.typeText("echo sent-from-the-chat-face")
        attach(app, "14-chat-face-typed")
        app.buttons["Send"].firstMatch.tap()

        // Taken by the terminal: no "Not sent" notice, and the draft does not come back.
        let refused = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Not sent'")).firstMatch
        XCTAssertFalse(refused.waitForExistence(timeout: 3), "the terminal took the prompt\n\(app.debugDescription)")
        attach(app, "15-chat-face-sent")

        // The terminal ran it: its face shows the typed command and the mock shell's echo, the
        // echo on a row of its own.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
        show(app, "terminal")
        expectFace(app, "terminal", "16-terminal-face-shows-the-prompt")
        let screen = app.descendants(matching: .any)["debug.terminal.screenText"].firstMatch
        if !screen.waitForExistence(timeout: 5),
           let open = app.descendants(matching: .any)
               .matching(NSPredicate(format: "label BEGINSWITH 'Show Chat'")).allElementsBoundByIndex.first {
            closeMenu(app, open)  // the menu hides the page from accessibility while it is up
        }
        XCTAssertTrue(screen.waitForExistence(timeout: 10), "the terminal's text probe\n\(app.debugDescription)")
        var rows: [String] = []
        for _ in 0..<20 {
            rows = screen.label.components(separatedBy: "\n")
            if rows.contains(where: { $0.hasSuffix("echo sent-from-the-chat-face") }),
               rows.contains("sent-from-the-chat-face") { break }
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        }
        attach(app, "17-terminal-echoed-the-prompt")
        XCTAssertTrue(rows.contains(where: { $0.hasSuffix("echo sent-from-the-chat-face") }),
                      "the terminal shows the typed command; its rows:\n\(rows.joined(separator: "\n"))")
        XCTAssertTrue(rows.contains("sent-from-the-chat-face"),
                      "the mock shell echoed it on its own row; its rows:\n\(rows.joined(separator: "\n"))")
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
        print("CMUX_MOBILE_UI_STEP \(name)")
    }
}
