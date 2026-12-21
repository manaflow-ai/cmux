import XCTest

/// Aziz, 2026-12-05: "rex terminal on ios lets me move between pages via horizontal paging
/// gestures. not just via the top toolbar drags. build this for cmux next iOS."
///
/// A sideways swipe on the page itself moves to the tab beside it (TabsKit `ContentPaging`), in
/// light and dark, on the `ws-strip` mock (`CMUX_MOBILE_MOCK_STRIP=1`: a pane of agent chats, a
/// terminal, a web page and a terminal, then a pane of one and a pane of two):
///
/// 1. `first-band`: on the first tab a rightward swipe rubber-bands and springs back; the
///    workspace stays (the edge strip is the back swipe's, not this).
/// 2. `agent-agent`, `agent-agent-2`: two flings, chat to chat to chat; the strip's selected
///    chip and its title follow.
/// 3. `short`: a short slow drag springs back.
/// 4. `agent-terminal`: a slow drag past half the page, chat to terminal.
/// 5. `key-row`: a drag on the terminal's key row scrolls it and stays on the terminal.
/// 6. `terminal-browser`: terminal to web page; `web-content`: a drag on the web page stays
///    there (it keeps its own drags); `browser-row`: a drag on its bottom row pages back.
/// 7. `across-panes`: flings to the last tab across the panes' ends; `last-band`: past the last
///    tab it bands and springs back, never onto the New Tab chip.
/// 8. `edge-back`: a swipe from the left edge still goes back to the Workspaces list.
///
/// `terminalDock` (T122): on a terminal tab, a swipe on the composer's field, on its row and below
/// it pages, as a web page's bottom row and a chat's composer do; the key row keeps its scroll and
/// a field being edited keeps its caret.
///
/// Also: the keyboard stays through a swipe that springs back and goes down when the swipe moves
/// to another tab (T2's rule); the address bar (strip off) pages too; the switch off pages nothing.
///
/// Each check prints one `CMUX_PAGE` line and attaches the screen; `CMUX_PAGE_MARK` lines time
/// each swipe in the run's recording.
///
///     scripts/ios-live/ios-live test test ui=ContentPagingUITests video
final class ContentPagingUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
    }

    @MainActor func testSwipeBetweenTabsLight() { run(look: "light") }
    @MainActor func testSwipeBetweenTabsDark() { run(look: "dark") }
    /// Accessibility type sizes: the strip's chips are taller and wider, the page swipe the same.
    @MainActor func testSwipeBetweenTabsLargeType() {
        run(look: "dark", name: "dark-ax", extra: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"])
    }
    @MainActor func testKeyboardLight() { keyboard(look: "light") }
    @MainActor func testKeyboardDark() { keyboard(look: "dark") }
    @MainActor func testAddressBarPagesLight() { addressBar(look: "light") }
    @MainActor func testAddressBarPagesDark() { addressBar(look: "dark") }
    @MainActor func testSwitchOffPagesNothing() { switchOff(look: "dark") }
    @MainActor func testTerminalDockPagesLight() { terminalDock(look: "light") }
    @MainActor func testTerminalDockPagesDark() { terminalDock(look: "dark") }

    // MARK: The strip

    @MainActor
    private func run(look appearance: String, name: String? = nil, extra: [String] = []) {
        let app = open(look: appearance, strip: true, extra: extra)
        let look = name ?? appearance
        let strip = app.descendants(matching: .any)["tabs.strip"]
        guard strip.waitForExistence(timeout: 20) else { return XCTFail("strip\n\(app.debugDescription)") }
        let page = app.descendants(matching: .any)["workspace.ws-strip"]
        pause(1.5)
        let y = contentY(app)
        check(look, "start", activeID(app) == "t-strip-wellbeing" && onPage(app, page), state(app), app)

        // 1. The first tab: nothing before it, the page bands and springs back.
        mark(look, "first-band")
        drag(app, from: 0.3, to: 0.85, y: y, velocity: 400, hold: 0.4)
        pause(1.0)
        check(look, "first-band", activeID(app) == "t-strip-wellbeing" && onPage(app, page), state(app), app)

        // 2. Chat to chat, twice, by fling.
        mark(look, "agent-agent")
        fling(app, left: true, y: y)
        pause(1.0)
        check(look, "agent-agent", isActive(app, "t-strip-ho", title: "Short title"), state(app), app)
        mark(look, "agent-agent-2")
        fling(app, left: true, y: y)
        pause(1.0)
        check(look, "agent-agent-2", isActive(app, "t-strip-greeting", title: "Say hey"), state(app), app)

        // 3. A short slow drag, let go: it springs back.
        mark(look, "short")
        drag(app, from: 0.62, to: 0.45, y: y, velocity: 120, hold: 0.6)
        pause(1.0)
        check(look, "short", isActive(app, "t-strip-greeting", title: "Say hey"), state(app), app)

        // 4. A slow drag past half the page: chat to terminal.
        mark(look, "agent-terminal")
        drag(app, from: 0.88, to: 0.22, y: y, velocity: 400, hold: 0.3)
        pause(1.2)
        let terminal = app.textViews["terminal.composer.field"].waitForExistence(timeout: 8)
        check(look, "agent-terminal", isActive(app, "t-strip-zsh", title: "zsh") && terminal, state(app) + " terminal=\(terminal)", app)

        // 5. The key row keeps its sideways scroll.
        keyRow(app, look: look)

        // 6. Terminal to web page; the page keeps its drags; its bottom row pages.
        mark(look, "terminal-browser")
        fling(app, left: true, y: y)
        pause(1.2)
        let row = app.descendants(matching: .any)["browser.bottomSearch"]
        let rowShown = row.waitForExistence(timeout: 8)
        check(look, "terminal-browser", isActive(app, "t-strip-docs", title: nil) && rowShown,
              state(app) + " bottom-row=\(rowShown)", app)
        mark(look, "web-content")
        fling(app, left: false, y: y)
        pause(1.0)
        check(look, "web-content", isActive(app, "t-strip-docs", title: nil), state(app), app)
        // The web page's bottom row, where its page swipe starts (the page keeps its own drags).
        let label = app.descendants(matching: .any)["browser.addressLabel"]
        let rowY = label.exists ? label.frame.midY : (rowShown ? row.frame.midY : y)
        mark(look, "browser-row")
        fling(app, left: false, y: rowY)
        pause(1.2)
        check(look, "browser-row", isActive(app, "t-strip-zsh", title: "zsh"), state(app) + " row-y=\(Int(rowY))", app)
        // On to the web page again, and on from its row across the panes.
        fling(app, left: true, y: y)
        pause(1.0)

        // 7. Across the panes' ends to the last tab, then past it.
        mark(look, "across-panes")
        for (id, title) in [("t-strip-long", "A very long tab title that never fits in one chip"), ("t-strip-solo", "server"),
                            ("t-strip-tests", "tests"), ("t-strip-git", "git")] {
            fling(app, left: true, y: id == "t-strip-long" ? rowY : y)
            pause(1.0)
            check(look, "across-panes-\(id)", isActive(app, id, title: title), state(app), app)
        }
        mark(look, "last-band")
        drag(app, from: 0.85, to: 0.2, y: y, velocity: 400, hold: 0.4)
        pause(1.2)
        let menu = app.descendants(matching: .any)["tabs.newTabMenu"]
        check(look, "last-band", isActive(app, "t-strip-git", title: "git") && !menu.exists, state(app) + " new-tab-menu=\(menu.exists)", app)

        // 8. The left edge still goes back.
        mark(look, "edge-back")
        edgeSwipe(app, y: y)
        let list = app.navigationBars["Workspaces"].waitForExistence(timeout: 8)
        pause(0.8)
        check(look, "edge-back", list && !page.exists, "list=\(list) page=\(page.exists)", app)
        app.terminate()
    }

    /// A drag on the key row scrolls it (other keys come into view) and stays on the terminal; a
    /// drag back brings back keys it showed at first. Read as the keys the row's scrolling part
    /// shows, whatever the device's width fits (the 16e's row is narrower than the Pro Max's), not
    /// one key: how far a drag carries a scroll view is its deceleration.
    @MainActor
    private func keyRow(_ app: XCUIApplication, look: String) {
        let keyed = NSPredicate(format: "identifier BEGINSWITH 'terminal.key.'")
        guard app.scrollViews.containing(keyed).firstMatch.waitForExistence(timeout: 8),
              let scroller = app.scrollViews.containing(keyed).allElementsBoundByIndex.min(by: { $0.frame.height < $1.frame.height }),
              case let before = shownKeys(scroller), let y = before.first?.midY else {
            return check(look, "key-row", false, "no key row\n\(app.debugDescription)", app)
        }
        let start = before.map(\.id)
        mark(look, "key-row")
        drag(app, from: 0.85, to: 0.15, y: y, velocity: 600, hold: 0.3)
        pause(1.0)
        let after = shownKeys(scroller).map(\.id)
        let scrolled = !after.isEmpty && after.first != start.first && after != start
        check(look, "key-row", isActive(app, "t-strip-zsh", title: "zsh") && scrolled,
              state(app) + " keys \(Self.short(start)) -> \(Self.short(after))", app)
        mark(look, "key-row-back")
        // From the row's scrolling part (its leading keys stay put).
        drag(app, from: 0.4, to: 0.97, y: y, velocity: 600, hold: 0.3)
        pause(1.0)
        // The drag toward the previous tab scrolled the row back, and never paged there.
        let back = shownKeys(scroller).map(\.id)
        let returned = back != after && !Set(back).isDisjoint(with: start)
        check(look, "key-row-back", isActive(app, "t-strip-zsh", title: "zsh") && returned,
              state(app) + " keys \(Self.short(after)) -> \(Self.short(back))", app)
    }

    /// The keys inside the key row's scroll view that it shows now, leading to trailing.
    @MainActor
    private func shownKeys(_ scroller: XCUIElement) -> [(id: String, midY: CGFloat)] {
        guard let root = try? scroller.snapshot() else { return [] }
        let bounds = root.frame
        var keys: [(x: CGFloat, id: String, midY: CGFloat)] = []
        func walk(_ node: XCUIElementSnapshot) {
            if node.elementType == .button, node.identifier.hasPrefix("terminal.key."), node.frame.width > 1,
               node.frame.intersection(bounds).width > node.frame.width / 2 {
                keys.append((node.frame.minX, node.identifier, node.frame.midY))
            }
            node.children.forEach(walk)
        }
        walk(root)
        return keys.sorted { $0.x < $1.x }.map { ($0.id, $0.midY) }
    }

    private static func short(_ ids: [String]) -> String {
        "[" + ids.map { $0.replacingOccurrences(of: "terminal.key.", with: "") }.joined(separator: ",") + "]"
    }

    // MARK: Keyboard

    /// The keyboard stays through a swipe that springs back (the page keeps its first responder)
    /// and goes down when the swipe moves to another tab, as any tab switch lowers it (T2).
    @MainActor
    private func keyboard(look: String) {
        let app = open(look: look, strip: true)
        guard app.descendants(matching: .any)["tabs.strip"].waitForExistence(timeout: 20) else { return XCTFail("strip") }
        pause(1.5)
        let y = contentY(app)
        // Chat, chat, terminal: to the terminal by page swipes.
        for _ in 0..<3 {
            fling(app, left: true, y: y)
            pause(1.0)
        }
        let field = app.textViews["terminal.composer.field"]
        guard field.waitForExistence(timeout: 8), activeID(app) == "t-strip-zsh" else {
            return check(look, "kbd-ready", false, state(app), app)
        }
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        var up = waitForKeyboard(app, up: true, timeout: 4)
        let showKeyboard = app.buttons["terminal.key.keyboard"]
        if !up, showKeyboard.exists {
            showKeyboard.tap()
            up = waitForKeyboard(app, up: true, timeout: 6)
        }
        dismissKeyboardTip(app)
        pause(0.8)
        check(look, "kbd-up", up, "keyboard=\(up)", app)
        let high = app.windows.firstMatch.frame.height * 0.28
        mark(look, "kbd-spring-back")
        drag(app, from: 0.62, to: 0.42, y: high, velocity: 120, hold: 0.6)
        pause(1.0)
        let stayed = keyboardUp(app)
        check(look, "kbd-spring-back", isActive(app, "t-strip-zsh", title: "zsh") && stayed, state(app) + " keyboard=\(stayed)", app)
        mark(look, "kbd-commit")
        fling(app, left: false, y: high)
        pause(0.4)
        let down = waitForKeyboard(app, up: false, timeout: 3)
        pause(0.8)
        check(look, "kbd-commit", isActive(app, "t-strip-greeting", title: "Say hey") && down, state(app) + " keyboard-down=\(down)", app)
        app.terminate()
    }

    // MARK: The terminal's dock

    /// Aziz, 2026-12-19: "terminal page swipe only works with the terminal surface itself." A
    /// sideways swipe on a terminal tab's composer (its field and the row around it) and on the
    /// strip below it pages, as a web page's bottom row and a chat's composer do; the key row keeps
    /// its own scroll (`keyRow`), and a field being edited keeps its caret and selection.
    @MainActor
    private func terminalDock(look: String) {
        // The switch on by name: `switchOff` runs just before and its value outlived its launch.
        let app = open(look: look, strip: true, extra: ["-devswitch.tabs.contentPaging", "on"])
        guard app.descendants(matching: .any)["tabs.strip"].waitForExistence(timeout: 20) else { return XCTFail("strip") }
        pause(1.5)
        let y = contentY(app)
        // Chat, chat, terminal: to the terminal by page swipes.
        for _ in 0..<3 {
            fling(app, left: true, y: y)
            pause(1.0)
        }
        let field = app.textViews["terminal.composer.field"]
        guard field.waitForExistence(timeout: 8), isActive(app, "t-strip-zsh", title: "zsh") else {
            return check(look, "dock-ready", false, state(app), app)
        }
        pause(0.8)
        let window = app.windows.firstMatch.frame
        let fieldY = field.frame.midY
        // The web page's bottom row: the control, and the way back to the terminal.
        func backFromBrowser(_ step: String) {
            let label = app.descendants(matching: .any)["browser.addressLabel"]
            let row = app.descendants(matching: .any)["browser.bottomSearch"]
            _ = row.waitForExistence(timeout: 6)
            let rowY = label.exists ? label.frame.midY : (row.exists ? row.frame.midY : y)
            mark(look, step)
            fling(app, left: false, y: rowY)
            pause(1.2)
            check(look, step, isActive(app, "t-strip-zsh", title: "zsh"), state(app), app)
        }

        // 1. On the composer's field (not editing): to the web page beside it, and back.
        mark(look, "dock-field")
        fling(app, left: true, y: fieldY)
        pause(1.2)
        check(look, "dock-field", isActive(app, "t-strip-docs", title: nil), state(app) + " y=\(Int(fieldY))", app)
        backFromBrowser("dock-field-browser-back")
        mark(look, "dock-field-back")
        fling(app, left: false, y: fieldY)
        pause(1.2)
        check(look, "dock-field-back", isActive(app, "t-strip-greeting", title: "Say hey"), state(app), app)
        // A chat's composer pages too (the control): back to the terminal.
        let chatField = app.textViews["conversation.composer.text"]
        let chatY = chatField.waitForExistence(timeout: 6) ? chatField.frame.midY : y
        mark(look, "chat-composer")
        fling(app, left: true, y: chatY)
        pause(1.2)
        check(look, "chat-composer", isActive(app, "t-strip-zsh", title: "zsh"), state(app) + " y=\(Int(chatY))", app)

        // 2. On the composer's row, from its attach button: back to the chat, and on again.
        let attach = app.buttons["terminal.composer.attach"]
        if attach.waitForExistence(timeout: 4) {
            mark(look, "dock-row")
            drag(app, from: attach.frame.midX / window.width, to: 0.8, y: attach.frame.midY, velocity: 1500, hold: 0)
            pause(1.2)
            check(look, "dock-row", isActive(app, "t-strip-greeting", title: "Say hey"), state(app), app)
            fling(app, left: true, y: y)
            pause(1.2)
        }

        // 3. Below the composer, the page's bottom edge (the bar's place on a web page).
        let bottomY = min(window.maxY - 8, field.frame.maxY + (window.maxY - field.frame.maxY) / 2)
        mark(look, "dock-bottom")
        fling(app, left: true, y: bottomY)
        pause(1.2)
        check(look, "dock-bottom", isActive(app, "t-strip-docs", title: nil), state(app) + " y=\(Int(bottomY))", app)
        backFromBrowser("dock-bottom-browser-back")

        // 4. The key row still scrolls and stays on the terminal.
        keyRow(app, look: look)

        // 5. Editing: a sideways drag in the field moves its caret, never the page.
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let showKeyboard = app.buttons["terminal.key.keyboard"]
        if !waitForKeyboard(app, up: true, timeout: 4), showKeyboard.exists { showKeyboard.tap() }
        dismissKeyboardTip(app)
        let draft = "echo page swipe stays in the field"
        field.typeText(draft)
        pause(0.6)
        // What the field holds (a draft kept for the tab from an earlier run comes back with it).
        let typed = field.value as? String ?? ""
        let editY = field.frame.midY
        mark(look, "dock-editing")
        drag(app, from: 0.7, to: 0.3, y: editY, velocity: 600, hold: 0.2)
        pause(1.0)
        let text = field.value as? String ?? ""
        let kept = text == typed && text.contains(draft)
        check(look, "dock-editing", isActive(app, "t-strip-zsh", title: "zsh") && keyboardUp(app) && kept,
              state(app) + " keyboard=\(keyboardUp(app)) text-kept=\(kept)", app)
        app.terminate()
    }

    // MARK: Address bar, switch off

    /// Settings > Horizontal tabs off: the address bar; a page swipe pages too.
    @MainActor
    private func addressBar(look: String) {
        let app = open(look: look, strip: false)
        let page = app.descendants(matching: .any)["workspace.ws-strip"]
        _ = page.waitForExistence(timeout: 15)
        pause(1.5)
        XCTAssertFalse(app.descendants(matching: .any)["tabs.strip"].exists, "no strip with the setting off")
        let y = contentY(app)
        let first = address(app)
        mark(look, "address-next")
        fling(app, left: true, y: y)
        pause(1.2)
        let second = address(app)
        check(look, "address-next", onPage(app, page) && second != nil && second != first,
              "address \(first ?? "-") -> \(second ?? "-")", app)
        mark(look, "address-short")
        drag(app, from: 0.62, to: 0.45, y: y, velocity: 120, hold: 0.6)
        pause(1.0)
        check(look, "address-short", address(app) == second, "address \(second ?? "-") -> \(address(app) ?? "-")", app)
        mark(look, "address-back")
        fling(app, left: false, y: y)
        pause(1.2)
        check(look, "address-back", address(app) == first, "address -> \(address(app) ?? "-") (first \(first ?? "-"))", app)
        mark(look, "address-first-band")
        drag(app, from: 0.3, to: 0.85, y: y, velocity: 400, hold: 0.4)
        pause(1.0)
        check(look, "address-first-band", address(app) == first && onPage(app, page), "address -> \(address(app) ?? "-")", app)
        app.terminate()
    }

    /// `-devswitch.tabs.contentPaging off`: only the strip, the bar and the grid switch tabs.
    @MainActor
    private func switchOff(look: String) {
        let app = open(look: look, strip: true, extra: ["-devswitch.tabs.contentPaging", "off"])
        guard app.descendants(matching: .any)["tabs.strip"].waitForExistence(timeout: 20) else { return XCTFail("strip") }
        pause(1.5)
        let y = contentY(app)
        mark(look, "switch-off")
        fling(app, left: true, y: y)
        pause(1.0)
        check(look, "switch-off", activeID(app) == "t-strip-wellbeing", state(app), app)
        // The strip's own drag still pages.
        let strip = app.descendants(matching: .any)["tabs.strip"]
        let center = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY))
        center.press(forDuration: 0.02, thenDragTo: center.withOffset(CGVector(dx: -120, dy: 0)), withVelocity: 2000, thenHoldForDuration: 0)
        pause(1.0)
        check(look, "switch-off-strip", activeID(app) == "t-strip-ho", state(app), app)
        app.terminate()
    }

    // MARK: Launch

    @MainActor
    private func open(look: String, strip: Bool, extra: [String] = []) -> XCUIApplication {
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore", "-cmux-mobile-term-no-intro",
                                "-cmuxMobile.settings.appearance", look,
                                "-cmuxMobile.settings.horizontalTabs", strip ? "<true/>" : "<false/>"] + extra
        app.launch()
        app.passFirstRunSetup()
        let row = app.buttons["workspace.row.ws-strip"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "workspace row\n\(app.debugDescription)")
        row.tap()
        _ = app.descendants(matching: .any)["workspace.ws-strip"].waitForExistence(timeout: 15)
        return app
    }

    // MARK: Gestures

    /// Where the swipes run: the page's content, clear of the top bar and the dock.
    @MainActor
    private func contentY(_ app: XCUIApplication) -> CGFloat { app.windows.firstMatch.frame.height * 0.42 }

    /// A fling one tab over, toward `left` (the next tab) or back: fast, and just past half the
    /// page, so it turns on its speed and on its distance alike. A loaded simulator host can play a
    /// synthesized drag slower than asked, which a short fling's speed alone would not survive; a
    /// short quick fling turning is the kit's `flingDecidesWhateverTheDistance`.
    @MainActor
    private func fling(_ app: XCUIApplication, left: Bool, y: CGFloat) {
        drag(app, from: left ? 0.82 : 0.18, to: left ? 0.28 : 0.72, y: y, velocity: 1500, hold: 0)
    }

    /// A horizontal drag between fractions of the width, at `velocity` points per second, held
    /// `hold` seconds before it lets go (a hold lets go still: no fling).
    @MainActor
    private func drag(_ app: XCUIApplication, from: CGFloat, to: CGFloat, y: CGFloat, velocity: CGFloat, hold: TimeInterval) {
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let width = app.windows.firstMatch.frame.width
        origin.withOffset(CGVector(dx: width * from, dy: y))
            .press(forDuration: 0.03, thenDragTo: origin.withOffset(CGVector(dx: width * to, dy: y)),
                   withVelocity: XCUIGestureVelocity(rawValue: velocity), thenHoldForDuration: hold)
    }

    /// A swipe from 1 pt in from the left edge, all the way: the back swipe.
    @MainActor
    private func edgeSwipe(_ app: XCUIApplication, y: CGFloat) {
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let width = app.windows.firstMatch.frame.width
        origin.withOffset(CGVector(dx: 1, dy: y))
            .press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: width * 0.9, dy: y)), withVelocity: .fast,
                   thenHoldForDuration: 0)
    }

    // MARK: State

    /// The strip's selected chip, from one snapshot of the strip.
    @MainActor
    private func activeID(_ app: XCUIApplication) -> String? {
        selectedChip(app)?.identifier.replacingOccurrences(of: "tabs.strip.chip.", with: "")
    }

    @MainActor
    private func selectedChip(_ app: XCUIApplication) -> XCUIElementSnapshot? {
        guard let root = try? app.descendants(matching: .any)["tabs.strip"].snapshot() else { return nil }
        var found: XCUIElementSnapshot?
        func walk(_ node: XCUIElementSnapshot) {
            if found == nil, node.identifier.hasPrefix("tabs.strip.chip."), node.isSelected { found = node }
            node.children.forEach(walk)
        }
        walk(root)
        return found
    }

    /// Tab `id` is the selected chip, its title (the chip's label) is `title`, and the strip rests
    /// centered on it.
    @MainActor
    private func isActive(_ app: XCUIApplication, _ id: String, title: String?) -> Bool {
        let deadline = Date().addingTimeInterval(2)
        while activeID(app) != id, Date() < deadline { pause(0.2) }
        guard let chip = selectedChip(app), chip.identifier == "tabs.strip.chip.\(id)" else { return false }
        if let title, chip.label != title { return false }
        let strip = app.descendants(matching: .any)["tabs.strip"]
        while !(strip.value as? String ?? "").contains("centered"), Date() < deadline { pause(0.2) }
        return (strip.value as? String ?? "").contains("centered")
    }

    @MainActor
    private func state(_ app: XCUIApplication) -> String {
        let chip = selectedChip(app)
        let strip = app.descendants(matching: .any)["tabs.strip"]
        let value = (strip.value as? String ?? "-").split(separator: ";").last.map(String.init) ?? "-"
        return "active=\(chip?.identifier.replacingOccurrences(of: "tabs.strip.chip.", with: "") ?? "-") title=\(chip?.label ?? "-") strip=\(value.trimmingCharacters(in: .whitespaces))"
    }

    /// The address bar's title capsule ("Short title, Ho · strip": the tab's title, then its
    /// subtitle and the workspace).
    @MainActor
    private func address(_ app: XCUIApplication) -> String? {
        let element = app.buttons.matching(NSPredicate(format: "label ENDSWITH ' · strip'")).firstMatch
        guard element.waitForExistence(timeout: 3) else { return nil }
        return element.label
    }

    @MainActor
    private func onPage(_ app: XCUIApplication, _ page: XCUIElement) -> Bool {
        page.exists && !app.navigationBars["Workspaces"].exists
    }

    @MainActor
    private func keyboardUp(_ app: XCUIApplication) -> Bool {
        let keyboard = app.keyboards.firstMatch
        guard keyboard.exists else { return false }
        let frame = keyboard.frame
        return frame.height > 1 && frame.minY < app.windows.firstMatch.frame.maxY - 1
    }

    @MainActor
    private func waitForKeyboard(_ app: XCUIApplication, up: Bool, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while keyboardUp(app) != up, Date() < deadline { pause(0.1) }
        return keyboardUp(app) == up
    }

    /// A fresh simulator covers its first letter keyboard with the slide-to-type tip.
    @MainActor
    private func dismissKeyboardTip(_ app: XCUIApplication) {
        for owner in [app, XCUIApplication(bundleIdentifier: "com.apple.springboard")] {
            let button = owner.buttons["Continue"].firstMatch
            if button.waitForExistence(timeout: 0.3), button.isHittable {
                button.tap()
                pause(0.6)
                return
            }
        }
    }

    // MARK: Reporting

    /// One parseable line per check, the screen attached.
    @MainActor
    private func check(_ look: String, _ step: String, _ ok: Bool, _ detail: String, _ app: XCUIApplication) {
        let device = UIDevice.current.name.replacingOccurrences(of: " ", with: "-")
        let line = "CMUX_PAGE device=\(device) look=\(look) step=\(step) result=\(ok ? "ok" : "FAIL") \(detail) t=\(String(format: "%.3f", Date().timeIntervalSince1970))"
        print(line)
        let text = XCTAttachment(string: line)
        text.name = "page-line-\(look)-\(step)"
        text.lifetime = .keepAlways
        add(text)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "page-\(look)-\(step)\(ok ? "" : "-FAIL")"
        shot.lifetime = .keepAlways
        add(shot)
        XCTAssertTrue(ok, "\(look) \(step): \(detail)")
    }

    /// The moment a swipe starts, for frames pulled from the recording (`ui-video-start.txt`).
    private func mark(_ look: String, _ step: String) {
        let line = "CMUX_PAGE_MARK look=\(look) step=\(step) t=\(String(format: "%.3f", Date().timeIntervalSince1970))"
        print(line)
        let text = XCTAttachment(string: line)
        text.name = "page-mark-\(look)-\(step)"
        text.lifetime = .keepAlways
        add(text)
    }

    /// UI-test pacing between steps (XCTWaiter, no thread sleep).
    @MainActor
    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "pace")], timeout: seconds)
    }
}
