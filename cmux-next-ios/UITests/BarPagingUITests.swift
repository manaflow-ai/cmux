import XCTest

/// Aziz, 2026-12-19: "quick successive swipes interrupt the running page transition and page
/// immediately (today you must wait for the transition to end)", and "other (non-swipe) ways to
/// navigate tabs via the different kinds of bottom bars".
///
/// On the `ws-strip` mock (`CMUX_MOBILE_MOCK_STRIP=1`: three agent chats, a terminal (`zsh`), a web
/// page (`docs`), then five more terminals across three panes; nine tabs), in light and dark:
///
/// 1. `rapidFlicks`: three quick flicks from the first tab, each while the last one's landing still
///    runs (`PageSettle`), land three tabs over (the strip's value reads `centered 3 of N`); quick
///    flicks past the first and the last tab rubber-band and stay there (never onto New Tab).
///    `devswitch.tabs.interruptPaging off`: the same flicks land fewer tabs over (each flick that
///    comes mid-landing is refused, the old behaviour).
/// 2. `barSurface` (`devswitch.tabs.pagingSurface bar`): a swipe on a chat's transcript, a
///    terminal's screen or a web page does nothing; on the chat's composer, the terminal's dock and
///    the web page's address row it pages.
/// 3. `devswitch.tabs.barNav`: `dots` (a tap on either half steps one tab; quick taps chain),
///    `chevrons` (back and forward, gone at the first and the last tab), `counter` (a menu of the
///    tabs; picking one jumps there), `scrub` (hold the bar still, slide 28 pt a tab, let go: that
///    tab opens). With the keyboard up the bar's controls go.
/// 4. `gallery`: every bar control on each bottom-bar kind (chat, terminal, web page), and the
///    bar-only surface, attached as `variant-<variant>-<kind>-<look>`.
///
/// Each check prints one `CMUX_BAR` line and attaches the screen; `CMUX_BAR_MARK` lines time each
/// gesture in the run's recording (the scrub's pill shows only under a held finger, so its frames
/// come from the recording: `CMUX_BAR_MARK ... step=scrub-hold-<kind>` is the middle of the hold).
///
///     scripts/ios-live/ios-live test test ui=BarPagingUITests video
final class BarPagingUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
    }

    private static let tabIDs = ["t-strip-wellbeing", "t-strip-ho", "t-strip-greeting", "t-strip-zsh", "t-strip-docs", "t-strip-long",
                                 "t-strip-solo", "t-strip-tests", "t-strip-git"]

    @MainActor func testRapidFlicksLight() { rapidFlicks(look: "light") }
    @MainActor func testRapidFlicksDark() { rapidFlicks(look: "dark") }
    @MainActor func testRapidFlicksInterruptOff() { rapidFlicksOff(look: "dark") }
    @MainActor func testBarSurfaceLight() { barSurface(look: "light") }
    @MainActor func testBarSurfaceDark() { barSurface(look: "dark") }
    @MainActor func testDotsLight() { dots(look: "light") }
    @MainActor func testDotsDark() { dots(look: "dark") }
    @MainActor func testChevronsLight() { chevrons(look: "light") }
    @MainActor func testChevronsDark() { chevrons(look: "dark") }
    @MainActor func testCounterLight() { counter(look: "light") }
    @MainActor func testCounterDark() { counter(look: "dark") }
    @MainActor func testScrubLight() { scrub(look: "light") }
    @MainActor func testScrubDark() { scrub(look: "dark") }
    @MainActor func testKeyboardHidesBarControlsLight() { keyboardHides(look: "light") }
    @MainActor func testKeyboardHidesBarControlsDark() { keyboardHides(look: "dark") }
    @MainActor func testVariantGalleryLight() { gallery(look: "light") }
    @MainActor func testVariantGalleryDark() { gallery(look: "dark") }

    // MARK: 1. Quick flicks catch the landing

    @MainActor
    private func rapidFlicks(look: String) {
        let app = open(look: look)
        guard ready(app, look) else { return }
        let y = contentY(app)

        // Past the first tab: two quick flicks back band and spring back onto it.
        mark(look, "first-band")
        check(look, "first-band-sent", flicks(app, count: 2, left: false, y: y), state(app), app)
        pause(1.5)
        check(look, "first-band", isActive(app, Self.tabIDs[0]) && stripIndex(app) == 0, state(app), app)

        // Three quick flicks, each 0.2 s after the last one lifted, inside its 0.4 s landing:
        // three tabs over.
        mark(look, "three-flicks")
        check(look, "three-flicks-sent", flicks(app, count: 3, left: true, y: y), state(app), app)
        pause(1.5)
        check(look, "three-flicks", isActive(app, Self.tabIDs[3]) && stripIndex(app) == 3, state(app), app)

        // Three quick flicks back: the first tab again.
        mark(look, "three-back")
        _ = flicks(app, count: 3, left: false, y: y)
        pause(1.5)
        check(look, "three-back", isActive(app, Self.tabIDs[0]) && stripIndex(app) == 0, state(app), app)

        // Past the last tab: from the one before it, three quick flicks run onto it, band and
        // spring back, never onto New Tab.
        guard goTo(app, index: 7, y: y) else { return check(look, "last-band-ready", false, state(app), app) }
        mark(look, "last-band")
        _ = flicks(app, count: 3, left: true, y: y)
        pause(1.5)
        let menu = app.descendants(matching: .any)["tabs.newTabMenu"]
        check(look, "last-band", isActive(app, Self.tabIDs[8]) && stripIndex(app) == 8 && !menu.exists,
              state(app) + " new-tab-menu=\(menu.exists)", app)
        app.terminate()
    }

    /// The switch off: a flick that comes while a landing runs is refused, so three quick flicks
    /// land fewer than three tabs over.
    @MainActor
    private func rapidFlicksOff(look: String) {
        let app = open(look: look, interrupt: "off")
        guard ready(app, look) else { return }
        let y = contentY(app)
        mark(look, "off-three-flicks")
        _ = flicks(app, count: 3, left: true, y: y)
        pause(1.5)
        let index = stripIndex(app) ?? -1
        check(look, "off-three-flicks", (1...2).contains(index), state(app) + " index=\(index) (on: 3)", app)
        app.terminate()
    }

    // MARK: 2. Bar-only surface

    @MainActor
    private func barSurface(look: String) {
        let app = open(look: look, surface: "bar", barNav: "off")
        guard ready(app, look) else { return }
        let y = contentY(app)

        // The chat: its transcript keeps the swipe, its composer pages.
        mark(look, "bar-chat-content")
        fling(app, left: true, y: y)
        pause(1.2)
        check(look, "bar-chat-content", isActive(app, Self.tabIDs[0]), state(app), app)
        let chatY = chatComposerY(app)
        mark(look, "bar-chat-composer")
        fling(app, left: true, y: chatY)
        pause(1.2)
        check(look, "bar-chat-composer", isActive(app, Self.tabIDs[1]), state(app) + " y=\(Int(chatY))", app)
        // On to the terminal by the composer.
        for id in Self.tabIDs[2...3] {
            fling(app, left: true, y: chatComposerY(app))
            pause(1.2)
            _ = isActive(app, id)
        }

        // The terminal: its screen keeps the swipe, its dock pages.
        let field = app.textViews["terminal.composer.field"]
        guard field.waitForExistence(timeout: 8), isActive(app, Self.tabIDs[3]) else {
            return check(look, "bar-terminal-ready", false, state(app), app)
        }
        pause(0.6)
        attach(app, "variant-barsurface-terminal-\(look)-\(device)")
        mark(look, "bar-terminal-content")
        fling(app, left: true, y: y)
        pause(1.2)
        check(look, "bar-terminal-content", isActive(app, Self.tabIDs[3]), state(app), app)
        mark(look, "bar-terminal-dock")
        fling(app, left: true, y: field.frame.midY)
        pause(1.2)
        let row = app.descendants(matching: .any)["browser.bottomSearch"]
        _ = row.waitForExistence(timeout: 8)
        check(look, "bar-terminal-dock", isActive(app, Self.tabIDs[4]), state(app) + " y=\(Int(field.frame.midY))", app)

        // The web page: its page keeps the swipe, its address row pages.
        pause(0.6)
        attach(app, "variant-barsurface-browser-\(look)-\(device)")
        mark(look, "bar-browser-content")
        fling(app, left: false, y: y)
        pause(1.2)
        check(look, "bar-browser-content", isActive(app, Self.tabIDs[4]), state(app), app)
        mark(look, "bar-browser-row")
        fling(app, left: false, y: addressRowY(app, fallback: y))
        pause(1.2)
        check(look, "bar-browser-row", isActive(app, Self.tabIDs[3]), state(app) + " y=\(Int(addressRowY(app, fallback: y)))", app)
        app.terminate()
    }

    // MARK: 3. The bar's tab controls

    @MainActor
    private func dots(look: String) {
        let app = open(look: look, barNav: "dots")
        guard ready(app, look) else { return }
        let dots = app.descendants(matching: .any)["tabs.barNav.dots"]
        guard dots.waitForExistence(timeout: 6) else { return check(look, "dots-shown", false, state(app) + "\n\(app.debugDescription)", app) }
        check(look, "dots-shown", (dots.value as? String ?? "").contains("1 of 9"), state(app) + " value=\(dots.value ?? "-")", app)

        mark(look, "dots-next")
        dots.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5)).tap()
        pause(1.2)
        check(look, "dots-next", isActive(app, Self.tabIDs[1]), state(app) + " value=\(dots.value ?? "-")", app)
        mark(look, "dots-next-2")
        dots.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5)).tap()
        pause(1.2)
        check(look, "dots-next-2", isActive(app, Self.tabIDs[2]), state(app), app)
        mark(look, "dots-back")
        dots.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5)).tap()
        pause(1.2)
        check(look, "dots-back", isActive(app, Self.tabIDs[1]), state(app), app)

        // Two quick taps, the second 0.15 s after the first, while its landing runs: two tabs over.
        mark(look, "dots-quick")
        let tapAt = CGPoint(x: dots.frame.minX + dots.frame.width * 0.85, y: dots.frame.midY)
        let taps = Touches.send([[(tapAt, 0), (tapAt, 0.04)], [(tapAt, 0.2), (tapAt, 0.24)]], lifts: [0.05, 0.25], name: "two taps")
        if let taps { _ = XCTWaiter.wait(for: [taps], timeout: 10) }
        pause(1.5)
        check(look, "dots-quick", isActive(app, Self.tabIDs[3]), state(app), app)
        app.terminate()
    }

    @MainActor
    private func chevrons(look: String) {
        let app = open(look: look, barNav: "chevrons")
        guard ready(app, look) else { return }
        let back = app.buttons["tabs.barNav.back"]
        let forward = app.buttons["tabs.barNav.forward"]
        _ = forward.waitForExistence(timeout: 6)
        check(look, "chevrons-first", forward.exists && !back.exists, state(app) + " back=\(back.exists) forward=\(forward.exists)", app)

        mark(look, "chevrons-forward")
        forward.tap()
        pause(1.2)
        _ = back.waitForExistence(timeout: 3)
        check(look, "chevrons-forward", isActive(app, Self.tabIDs[1]) && back.exists && forward.exists, state(app), app)
        mark(look, "chevrons-back")
        back.tap()
        pause(1.2)
        check(look, "chevrons-back", isActive(app, Self.tabIDs[0]) && !back.exists, state(app) + " back=\(back.exists)", app)

        // Forward to the last tab: its forward goes.
        mark(look, "chevrons-to-last")
        for index in 1..<Self.tabIDs.count {
            guard forward.waitForExistence(timeout: 3) else { break }
            forward.tap()
            pause(1.0)
            _ = isActive(app, Self.tabIDs[index])
        }
        pause(0.6)
        check(look, "chevrons-last", isActive(app, Self.tabIDs[8]) && !forward.exists && back.exists,
              state(app) + " back=\(back.exists) forward=\(forward.exists)", app)
        app.terminate()
    }

    @MainActor
    private func counter(look: String) {
        let app = open(look: look, barNav: "counter")
        guard ready(app, look) else { return }
        let counter = app.descendants(matching: .any)["tabs.barNav.counter"]
        guard counter.waitForExistence(timeout: 6) else {
            return check(look, "counter-shown", false, state(app) + "\n\(app.debugDescription)", app)
        }
        check(look, "counter-shown", counter.label.contains("1 of 9"), state(app) + " label=\(counter.label)", app)
        mark(look, "counter-menu")
        counter.tap()
        let git = menuItem(app, "git")
        let opened = git.waitForExistence(timeout: 4)
        let listed = ["zsh", "server", "tests", "git"].filter { menuItem(app, $0).exists }
        pause(0.4)
        check(look, "counter-menu", opened && listed.count == 4, state(app) + " listed=\(listed)", app)
        guard opened else { return app.terminate() }
        mark(look, "counter-pick")
        git.tap()
        pause(1.5)
        check(look, "counter-pick", isActive(app, Self.tabIDs[8]) && counter.label.contains("9 of 9"),
              state(app) + " label=\(counter.label)", app)
        app.terminate()
    }

    /// Hold the web page's address row still, slide three tabs and a half on (28 pt a tab): the
    /// pill names the tab under the finger while it is down, and letting go opens it (index 4 + 3).
    @MainActor
    private func scrub(look: String) {
        let app = open(look: look, barNav: "scrub")
        guard ready(app, look) else { return }
        let y = contentY(app)
        guard goTo(app, index: 4, y: y) else { return check(look, "scrub-ready", false, state(app), app) }
        guard let point = holdPoint(app, kind: "browser") else { return check(look, "scrub-point", false, state(app), app) }
        mark(look, "scrub-browser")
        let pill = hold(app, at: point, slide: 28 * 3 + 14, look: look, name: "scrub-pill-browser-\(look)-\(device)")
        check(look, "scrub-pill", pill.shown && pill.label.contains("tests"), "pill=\(pill.shown) label=\(pill.label)", app)
        pause(1.5)
        check(look, "scrub-browser", isActive(app, Self.tabIDs[7]), state(app) + " at=\(Int(point.x)),\(Int(point.y))", app)
        // A hold that slides back past the first tab stops on it.
        guard let back = holdPoint(app, kind: "terminal") else { return check(look, "scrub-back-point", false, state(app), app) }
        mark(look, "scrub-back")
        _ = hold(app, at: back, slide: -28 * 12, look: look, name: nil)
        pause(1.5)
        check(look, "scrub-back", isActive(app, Self.tabIDs[0]), state(app), app)
        app.terminate()
    }

    @MainActor
    private func keyboardHides(look: String) {
        let app = open(look: look, barNav: "dots")
        guard ready(app, look) else { return }
        let dots = app.descendants(matching: .any)["tabs.barNav.dots"]
        _ = dots.waitForExistence(timeout: 6)
        check(look, "kbd-dots-before", dots.exists, state(app), app)
        let chat = chatField(app)
        guard chat.waitForExistence(timeout: 6) else { return check(look, "kbd-composer", false, state(app) + "\n\(app.debugDescription)", app) }
        chat.tap()
        let up = waitForKeyboard(app, up: true, timeout: 6)
        dismissKeyboardTip(app)
        pause(0.8)
        check(look, "kbd-up-hides", up && !dots.exists, "keyboard=\(up) dots=\(dots.exists)", app)
        app.terminate()
    }

    // MARK: 4. Gallery

    /// Every bar control on each bottom-bar kind: the chat `Ho` (index 1), the terminal `zsh`
    /// (index 3), the web page (index 4); a tab with neighbours on both sides, so chevrons show both.
    @MainActor
    private func gallery(look: String) {
        for variant in ["scrub", "dots", "counter", "chevrons", "off"] {
            let app = open(look: look, barNav: variant)
            guard ready(app, look) else { continue }
            let y = contentY(app)
            for (kind, index) in [("chat", 1), ("terminal", 3), ("browser", 4)] {
                guard goTo(app, index: index, y: y) else {
                    check(look, "gallery-\(variant)-\(kind)", false, state(app), app)
                    break
                }
                pause(1.0)
                attach(app, "variant-\(variant)-\(kind)-\(look)-\(device)")
                switch variant {
                case "counter":
                    let counter = app.descendants(matching: .any)["tabs.barNav.counter"]
                    guard counter.waitForExistence(timeout: 3) else { break }
                    counter.tap()
                    let item = menuItem(app, "git")
                    _ = item.waitForExistence(timeout: 4)
                    pause(0.6)
                    attach(app, "variant-countermenu-\(kind)-\(look)-\(device)")
                    // Dismiss: pick the tab already on screen.
                    if let title = tabTitle(app), menuItem(app, title).exists { menuItem(app, title).tap() } else {
                        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15)).tap()
                    }
                    pause(0.8)
                case "scrub":
                    // A hold on the bar and a slide two tabs on, still down: the pill, then the tab
                    // it opened, then back to where it was.
                    if let point = holdPoint(app, kind: kind) {
                        mark(look, "scrub-gallery-\(kind)")
                        let pill = hold(app, at: point, slide: 28 * 2 + 14, look: look,
                                        name: "variant-scrubpill-\(kind)-\(look)-\(device)")
                        pause(1.2)
                        check(look, "gallery-scrub-\(kind)", pill.shown && isActive(app, Self.tabIDs[index + 2]),
                              state(app) + " pill=\(pill.shown) label=\(pill.label)", app)
                    } else {
                        check(look, "gallery-scrub-\(kind)-point", false, state(app), app)
                    }
                default:
                    break
                }
            }
            app.terminate()
        }
        // The bar-only surface (the scrub default): each kind.
        let app = open(look: look, surface: "bar")
        guard ready(app, look) else { return }
        attach(app, "variant-barsurface-chat-\(look)-\(device)")
        app.terminate()
    }

    // MARK: Launch

    @MainActor
    private func open(look: String, interrupt: String = "on", surface: String = "page", barNav: String = "off") -> XCUIApplication {
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        // Every switch by name: a switch's value outlives its launch.
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore", "-cmux-mobile-term-no-intro",
                                "-cmuxMobile.settings.appearance", look, "-cmuxMobile.settings.horizontalTabs", "<true/>",
                                "-devswitch.tabs.contentPaging", "on", "-devswitch.tabs.interruptPaging", interrupt,
                                "-devswitch.tabs.pagingSurface", surface, "-devswitch.tabs.barNav", barNav]
        app.launch()
        app.passFirstRunSetup()
        let row = app.buttons["workspace.row.ws-strip"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "workspace row\n\(app.debugDescription)")
        row.tap()
        _ = app.descendants(matching: .any)["workspace.ws-strip"].waitForExistence(timeout: 15)
        return app
    }

    @MainActor
    private func ready(_ app: XCUIApplication, _ look: String) -> Bool {
        guard app.descendants(matching: .any)["tabs.strip"].waitForExistence(timeout: 20) else {
            XCTFail("strip\n\(app.debugDescription)")
            return false
        }
        pause(1.5)
        check(look, "start", isActive(app, Self.tabIDs[0]), state(app), app)
        return true
    }

    // MARK: Gestures

    @MainActor
    private func contentY(_ app: XCUIApplication) -> CGFloat { app.windows.firstMatch.frame.height * 0.42 }

    /// A fling one tab over: fast and past half the page (`ContentPagingUITests.fling`).
    @MainActor
    private func fling(_ app: XCUIApplication, left: Bool, y: CGFloat) {
        drag(app, from: left ? 0.82 : 0.18, to: left ? 0.28 : 0.72, y: y, velocity: 1500, hold: 0)
    }

    @MainActor
    private func drag(_ app: XCUIApplication, from: CGFloat, to: CGFloat, y: CGFloat, velocity: CGFloat, hold: TimeInterval) {
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let width = app.windows.firstMatch.frame.width
        origin.withOffset(CGVector(dx: width * from, dy: y))
            .press(forDuration: 0.03, thenDragTo: origin.withOffset(CGVector(dx: width * to, dy: y)),
                   withVelocity: XCUIGestureVelocity(rawValue: velocity), thenHoldForDuration: hold)
    }

    /// Holds `point` still past the scrub's hold (0.4 s), slides `slide` points (toward the next
    /// tab), stays down there, and lets go: one synthesized touch (`Touches`), so while it is still
    /// down the pill is read and, with `name`, the screen attached. Returns whether the pill showed
    /// and what it said.
    @MainActor
    private func hold(_ app: XCUIApplication, at point: CGPoint, slide: CGFloat, look: String, name: String?) -> (shown: Bool, label: String) {
        let still = 0.8, move = 0.5, down = 3.2
        let end = CGPoint(x: point.x + slide, y: point.y)
        var path: [(CGPoint, Double)] = [(point, 0), (point, still)]
        for step in 1...10 {
            let t = Double(step) / 10
            path.append((CGPoint(x: point.x + slide * t, y: point.y), still + move * t))
        }
        path.append((end, down))
        markAt(look, "scrub-hold", Date().timeIntervalSince1970 + still + move + 0.5)
        guard let sent = Touches.send([path], lift: down + 0.05, name: "bar scrub") else {
            XCTFail("no event synthesizer")
            return (false, "")
        }
        // Down and slid: the pill names the tab under the finger.
        pause(still + move + 0.5)
        let pill = app.descendants(matching: .any)["tabs.barNav.scrubPill"]
        let shown = pill.exists
        let label = shown ? pill.label : ""
        if let name { attach(app, name) }
        _ = XCTWaiter.wait(for: [sent], timeout: down + 10)
        return (shown, label)
    }

    /// Quick flicks one after another, each `gap` seconds after the last one lifted, as one
    /// synthesized event (`Touches`): XCUITest's own drags wait for the app to idle between them,
    /// so a landing always ended before the next one came. Each flick: 220 pt in 0.1 s.
    @MainActor
    private func flicks(_ app: XCUIApplication, count: Int, left: Bool, y: CGFloat, gap: Double = 0.2) -> Bool {
        let width = app.windows.firstMatch.frame.width
        let from = width * (left ? 0.8 : 0.2), to = width * (left ? 0.25 : 0.75)
        let flick = 0.1
        var paths: [[(CGPoint, Double)]] = []
        var lifts: [Double] = []
        for i in 0..<count {
            let t0 = Double(i) * (flick + gap)
            var path: [(CGPoint, Double)] = [(CGPoint(x: from, y: y), t0)]
            for step in 1...6 {
                let t = Double(step) / 6
                path.append((CGPoint(x: from + (to - from) * t, y: y), t0 + flick * t))
            }
            paths.append(path)
            lifts.append(t0 + flick)
        }
        guard let sent = Touches.send(paths, lifts: lifts, name: "quick flicks") else { return false }
        return XCTWaiter.wait(for: [sent], timeout: 10 + Double(count)) == .completed
    }

    /// Where a scrub may start on `kind`'s bar: on the bar, clear of its buttons (a hold there would
    /// also press them) and its text (a hold there is the text's).
    @MainActor
    private func holdPoint(_ app: XCUIApplication, kind: String) -> CGPoint? {
        let window = app.windows.firstMatch.frame
        switch kind {
        case "browser":
            // The address row, between the back and forward buttons and the address capsule.
            let label = app.descendants(matching: .any)["browser.addressLabel"]
            guard label.waitForExistence(timeout: 4) else { return nil }
            return CGPoint(x: window.width * 0.3, y: label.frame.midY)
        case "terminal":
            // The dock under the composer's field, above the home indicator.
            let field = app.textViews["terminal.composer.field"]
            guard field.waitForExistence(timeout: 4) else { return nil }
            return CGPoint(x: field.frame.midX, y: min(window.maxY - 12, field.frame.maxY + 10))
        default:
            let field = chatField(app)
            guard field.waitForExistence(timeout: 4) else { return nil }
            return CGPoint(x: field.frame.midX, y: min(window.maxY - 12, field.frame.maxY + 10))
        }
    }

    /// The chat's composer field (a started chat's "Reply to ..." field, or a new chat's).
    @MainActor
    private func chatField(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier IN %@",
                                                             ["chat.composer.field", "conversation.composer.text"])).firstMatch
    }

    /// Where a swipe on the chat's composer goes: the field's middle, else the composer's row
    /// above the home indicator.
    @MainActor
    private func chatComposerY(_ app: XCUIApplication) -> CGFloat {
        let field = chatField(app)
        return field.waitForExistence(timeout: 4) ? field.frame.midY : app.windows.firstMatch.frame.height * 0.93
    }

    /// Steps by flicks on the page to tab `index` (from wherever it is).
    @MainActor
    private func goTo(_ app: XCUIApplication, index: Int, y: CGFloat) -> Bool {
        for _ in 0..<12 {
            guard let now = stripIndex(app) else { pause(0.5); continue }
            if now == index { return isActive(app, Self.tabIDs[index]) }
            let rowY = Self.tabIDs[now] == "t-strip-docs" ? addressRowY(app, fallback: y) : y
            fling(app, left: now < index, y: rowY)
            pause(1.1)
        }
        return isActive(app, Self.tabIDs[index])
    }

    /// The web page's address row, where its page swipe starts.
    @MainActor
    private func addressRowY(_ app: XCUIApplication, fallback: CGFloat) -> CGFloat {
        let label = app.descendants(matching: .any)["browser.addressLabel"]
        let row = app.descendants(matching: .any)["browser.bottomSearch"]
        if label.waitForExistence(timeout: 4) { return label.frame.midY }
        return row.exists ? row.frame.midY : fallback
    }

    // MARK: State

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

    /// The active tab's title (its chip's label).
    @MainActor
    private func tabTitle(_ app: XCUIApplication) -> String? { selectedChip(app)?.label }

    /// The strip's value, `...; centered I of N; in ...`: I, when the row rests centered on it.
    @MainActor
    private func stripIndex(_ app: XCUIApplication) -> Int? {
        let value = app.descendants(matching: .any)["tabs.strip"].value as? String ?? ""
        for part in value.split(separator: ";") {
            let words = part.trimmingCharacters(in: .whitespaces).split(separator: " ")
            if words.count == 4, words[0] == "centered", words[2] == "of" { return Int(words[1]) }
        }
        return nil
    }

    /// Tab `id` is the selected chip and the strip rests centered on it.
    @MainActor
    private func isActive(_ app: XCUIApplication, _ id: String) -> Bool {
        let deadline = Date().addingTimeInterval(2.5)
        while activeID(app) != id, Date() < deadline { pause(0.2) }
        guard activeID(app) == id else { return false }
        let strip = app.descendants(matching: .any)["tabs.strip"]
        while !(strip.value as? String ?? "").contains("centered"), Date() < deadline { pause(0.2) }
        return (strip.value as? String ?? "").contains("centered")
    }

    @MainActor
    private func state(_ app: XCUIApplication) -> String {
        let chip = selectedChip(app)
        let strip = app.descendants(matching: .any)["tabs.strip"]
        let value = (strip.value as? String ?? "-").components(separatedBy: "; ").filter {
            $0.hasPrefix("centered") || $0.hasPrefix("off ") || $0.hasPrefix("in ")
        }.joined(separator: "; ")
        return "active=\(chip?.identifier.replacingOccurrences(of: "tabs.strip.chip.", with: "") ?? "-") title=\(chip?.label ?? "-") strip=\(value.trimmingCharacters(in: .whitespaces))"
    }

    /// A menu item titled `title` (not the strip's chip of the same title).
    @MainActor
    private func menuItem(_ app: XCUIApplication, _ title: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label == %@ AND NOT (identifier BEGINSWITH 'tabs.strip')", title)).firstMatch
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

    private var device: String {
        UIDevice.current.name.replacingOccurrences(of: " ", with: "-")
    }

    @MainActor
    private func check(_ look: String, _ step: String, _ ok: Bool, _ detail: String, _ app: XCUIApplication) {
        let line = "CMUX_BAR device=\(device) look=\(look) step=\(step) result=\(ok ? "ok" : "FAIL") \(detail) t=\(String(format: "%.3f", Date().timeIntervalSince1970))"
        print(line)
        let text = XCTAttachment(string: line)
        text.name = "bar-line-\(look)-\(step)"
        text.lifetime = .keepAlways
        add(text)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "bar-\(look)-\(step)\(ok ? "" : "-FAIL")"
        shot.lifetime = .keepAlways
        add(shot)
        XCTAssertTrue(ok, "\(look) \(step): \(detail)")
    }

    /// A named capture for the variant gallery.
    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        print("CMUX_BAR_SHOT name=\(name) \(state(app))")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func mark(_ look: String, _ step: String) { markAt(look, step, Date().timeIntervalSince1970) }

    private func markAt(_ look: String, _ step: String, _ time: TimeInterval) {
        let line = "CMUX_BAR_MARK look=\(look) step=\(step) t=\(String(format: "%.3f", time))"
        print(line)
        let text = XCTAttachment(string: line)
        text.name = "bar-mark-\(look)-\(step)"
        text.lifetime = .keepAlways
        add(text)
    }

    @MainActor
    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "pace")], timeout: seconds)
    }
}

/// Touches at exact points and times, sent as one `XCSynthesizedEventRecord` of
/// `XCPointerEventPath`s through the device's event synthesizer (XCTest's own classes, reached by
/// name, as `TwoFingers` in TabZoomOutKeyboardUITests does). Each path is a finger: its first point
/// is where and when it comes down (seconds from the start), then where it is at each later time,
/// lifting at its `lift`. `send` returns at once; the expectation is fulfilled when XCTest has sent
/// it all, so a test can look at the screen while a finger is still down.
enum Touches {
    private typealias RecordInit = @convention(c) (Unmanaged<AnyObject>, Selector, NSString, Int) -> Unmanaged<AnyObject>?
    private typealias TouchInit = @convention(c) (Unmanaged<AnyObject>, Selector, CGPoint, Double) -> Unmanaged<AnyObject>?
    private typealias Move = @convention(c) (AnyObject, Selector, CGPoint, Double) -> Void
    private typealias Lift = @convention(c) (AnyObject, Selector, Double) -> Void
    private typealias Add = @convention(c) (AnyObject, Selector, AnyObject) -> Void
    private typealias Synthesize = @convention(c) (AnyObject, Selector, AnyObject, @escaping @convention(block) @Sendable () -> Void) -> Unmanaged<AnyObject>?

    @MainActor
    static func send(_ paths: [[(CGPoint, Double)]], lift: Double, name: String) -> XCTestExpectation? {
        send(paths, lifts: Array(repeating: lift, count: paths.count), name: name)
    }

    @MainActor
    static func send(_ paths: [[(CGPoint, Double)]], lifts: [Double], name: String) -> XCTestExpectation? {
        let device = XCUIDevice.shared
        let synthesizerName = NSSelectorFromString("eventSynthesizer")
        guard let recordClass = NSClassFromString("XCSynthesizedEventRecord"),
              let pathClass = NSClassFromString("XCPointerEventPath"),
              device.responds(to: synthesizerName),
              let synthesizer = device.perform(synthesizerName)?.takeUnretainedValue(),
              let synthesizerClass = object_getClass(synthesizer),
              case let (recordInit, recordInitName)? = method(recordClass, "initWithName:interfaceOrientation:", as: RecordInit.self),
              case let (add, addName)? = method(recordClass, "addPointerEventPath:", as: Add.self),
              case let (touchInit, touchInitName)? = method(pathClass, "initForTouchAtPoint:offset:", as: TouchInit.self),
              case let (move, moveName)? = method(pathClass, "moveToPoint:atOffset:", as: Move.self),
              case let (lift, liftName)? = method(pathClass, "liftUpAtOffset:", as: Lift.self),
              case let (synthesize, synthesizeName)? = method(synthesizerClass, "synthesizeEvent:completion:", as: Synthesize.self),
              let record = make(recordClass, { recordInit($0, recordInitName, name as NSString, 1) })
        else { return nil }
        for (points, up) in zip(paths, lifts) {
            guard let first = points.first,
                  let path = make(pathClass, { touchInit($0, touchInitName, first.0, first.1) }) else { return nil }
            for (point, offset) in points.dropFirst() { move(path, moveName, point, offset) }
            lift(path, liftName, up)
            add(record, addName, path)
        }
        let done = XCTestExpectation(description: name)
        _ = synthesize(synthesizer, synthesizeName, record) { done.fulfill() }
        return done
    }

    private static func method<T>(_ cls: AnyClass, _ name: String, as _: T.Type) -> (T, Selector)? {
        let selector = NSSelectorFromString(name)
        guard class_respondsToSelector(cls, selector), let imp = class_getMethodImplementation(cls, selector) else { return nil }
        return (unsafeBitCast(imp, to: T.self), selector)
    }

    private static func make(_ cls: AnyClass, _ initialize: (Unmanaged<AnyObject>) -> Unmanaged<AnyObject>?) -> AnyObject? {
        guard let instance = class_createInstance(cls, 0).map({ $0 as AnyObject }) else { return nil }
        return initialize(Unmanaged.passRetained(instance))?.takeRetainedValue()
    }
}
