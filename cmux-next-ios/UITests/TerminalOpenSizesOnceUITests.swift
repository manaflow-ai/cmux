import XCTest

/// Aziz, 2026-12-15 (a recording of the app, the first second of a terminal): "weird rendering of
/// the input box by codex ... subtle layout shifts". A terminal that opened on the phone was sized
/// more than once and drawn more than once: the page claimed the rows of its chrome's first layout
/// pass and then its own, the Mac's answer to a claim (its window has fewer rows than the phone's
/// page, so 53x40 is answered with 53x39) was held for a second and a half as a grid nobody asked
/// for, and a page shown again drew the Mac's own wide grid before its own. Every size the Mac's PTY
/// takes is a redraw of the agent in it, and Codex leaves a copy of its box behind at each new width.
///
/// The terminals attach through the real attach path to an in-process Mac (`MockMacPane`) whose own
/// pane is wider than the phone and has fewer rows, as a Mac window is, over a link of 120 ms each
/// way. For a tab's first open, for the next tab in the strip, and for the first tab shown again
/// after the Mac got its own grid back, the page must send one size, the Mac's PTY must take one
/// grid, and the page must draw that grid alone, from one replay, as soon as it has it. With a
/// pane larger than the phone both ways the PTY takes every size the phone claims as it is: one.
///
///     scripts/ios-live/ios-live test test ui=TerminalOpenSizesOnceUITests video
final class TerminalOpenSizesOnceUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
    }

    @MainActor func testAnOpenSizesTheMacOnceAndDrawsOneGridDark() throws { try opens("dark") }
    @MainActor func testAnOpenSizesTheMacOnceAndDrawsOneGridLight() throws { try opens("light") }

    @MainActor func testAFirstOpenClaimsThePagesSettledSizeAloneDark() throws { try firstOpenAlone("dark") }
    @MainActor func testAFirstOpenClaimsThePagesSettledSizeAloneLight() throws { try firstOpenAlone("light") }

    /// A shell in the tab beside the one on screen: it attaches with no size, at the rows of the
    /// Mac's pane, and its page is reset there. Opened, its claim is answered with the page's own
    /// rows, and the replay at them starts from a reset of its own: the page places the Mac's
    /// screen in its mirror by the rows the Mac has at a reset, so without one the shell's lines
    /// stay where the pane's rows put them and the cursor goes to where the page's do, on a
    /// blank row with the lines off the page above it. The cursor is on the shell's prompt.
    @MainActor func testAShellInTheTabBesideOpensWithItsLinesAtTheCursor() throws {
        let app = launch(look: "dark", pane: Self.largePane, screen: "shell")
        let first = try XCTUnwrap(settled(app, "shell-1-first-open", pane: Self.largePane), "the first open never settled")
        XCTAssertEqual(first["termCursor"], Self.prompt, "the first tab's cursor is not on the shell's prompt: \(Self.describe(first))")
        page(app, forward: true)
        let next = try XCTUnwrap(settled(app, "shell-2-next-tab-first-open", pane: Self.largePane), "the next tab never settled")
        XCTAssertNotEqual(Log(next).drawn, Log(first).drawn, "the probe still reads the first tab")
        XCTAssertEqual(next["macPTY"], first["macPTY"], "the next tab's claim was not answered with the page's own grid")
        XCTAssertEqual(next["termCursor"], Self.prompt, "the next tab's cursor is not on the shell's prompt: \(Self.describe(next))")
    }

    /// The last line of the mock Mac's shell (`MockMacPane.shellLines`), where its cursor is.
    static let prompt = "$"

    /// The Mac's own pane: wider than any phone, with fewer rows than any phone's page.
    static let pane = "108x30"
    /// A pane larger than any phone both ways: the PTY takes every size the phone claims as it is.
    static let largePane = "200x90"

    /// The Mac's PTY takes each size the phone claims: one, the page's settled one.
    @MainActor
    private func firstOpenAlone(_ look: String) throws {
        let app = launch(look: look, pane: Self.largePane)
        let first = try XCTUnwrap(settled(app, "\(look)-0-first-open-large-pane", pane: Self.largePane), "the first open never settled")
        let opened = Log(first)
        let surface = try XCTUnwrap(opened.sizedAttach, "no attach carried the page's size: \(Self.describe(first))")
        let phone = try XCTUnwrap(first["termPhone"], "no page grid")
        XCTAssertEqual(opened.sends.count, 1, "the first open sent \(opened.sends.count) sizes: \(opened.sends)")
        XCTAssertEqual(opened.grids(of: surface), [Self.largePane, phone], "the Mac's PTY was sized more than once for the first open")
        XCTAssertEqual(opened.grids, [phone], "the first open drew \(opened.grids)")
        XCTAssertEqual(opened.resets, 1, "the first open rebuilt its rows \(opened.resets) times: \(opened.drawn)")
    }

    @MainActor
    private func opens(_ look: String) throws {
        let app = launch(look: look, pane: Self.pane)

        // The workspace's tab, opened for the first time.
        let first = try XCTUnwrap(settled(app, "\(look)-1-first-open"), "the first open never settled")
        let opened = Log(first)
        let surface = try XCTUnwrap(opened.sizedAttach, "no attach carried the page's size: \(Self.describe(first))")
        let answer = try XCTUnwrap(first["macPTY"], "no PTY grid")
        XCTAssertNotEqual(answer, first["termPhone"], "the Mac's pane has to answer the phone's claim with fewer rows: \(Self.describe(first))")
        XCTAssertEqual(opened.sends.count, 1, "the first open sent \(opened.sends.count) sizes: \(opened.sends)")
        XCTAssertEqual(opened.grids(of: surface), [Self.pane, answer], "the Mac's PTY was sized more than once for the first open")
        XCTAssertEqual(opened.grids, [answer], "the first open drew \(opened.grids)")
        XCTAssertEqual(opened.resets, 1, "the first open rebuilt its rows \(opened.resets) times: \(opened.drawn)")
        if let attached = opened.at("attached"), let drawn = opened.at(answer) {
            XCTAssertLessThan(drawn - attached, 600, "the first open drew the Mac's answer \(drawn - attached) ms after it attached")
        } else {
            XCTFail("the first open has no attach or no grid: \(opened.drawn)")
        }

        // The next tab in the strip, opened for the first time: it attached beside the first with no size.
        page(app, forward: true)
        let next = try XCTUnwrap(settled(app, "\(look)-2-next-tab-first-open"), "the next tab never settled")
        let nextLog = Log(next)
        XCTAssertNotEqual(nextLog.drawn, opened.drawn, "the probe still reads the first tab")
        XCTAssertEqual(nextLog.grids, [answer], "the next tab's first open drew \(nextLog.grids)")
        XCTAssertEqual(nextLog.sends.count, 1, "the next tab's first open sent \(nextLog.sends.count) sizes: \(nextLog.sends)")

        // Meanwhile the first tab released its size: the Mac's PTY has the pane's grid again.
        let deadline = Date().addingTimeInterval(8)
        while probe(app)["macPTY\(surface)"] != Self.pane, Date() < deadline { pause(0.25) }
        XCTAssertEqual(probe(app)["macPTY\(surface)"], Self.pane, "the first tab kept its size while another tab showed")
        pause(1)

        // The first tab again.
        page(app, forward: false)
        let back = try XCTUnwrap(settled(app, "\(look)-3-first-tab-again"), "the first tab never settled again")
        let again = Log(back)
        XCTAssertEqual(Array(again.drawn.prefix(opened.drawn.count)), opened.drawn, "the probe does not read the first tab")
        let since = Log(drawn: Array(again.drawn.dropFirst(opened.drawn.count)))
        XCTAssertEqual(again.grids, [answer], "shown again, the page drew \(again.grids): a grid that is not the one it claims")
        XCTAssertEqual(since.resets, 1, "shown again, the page rebuilt its rows \(since.resets) times: \(since.drawn)")
        XCTAssertEqual(again.grids(of: surface), [Self.pane, answer, Self.pane, answer],
                       "the Mac's PTY took a grid that was neither the pane's nor the answer to the phone's claim")
        XCTAssertEqual(again.sends, opened.sends, "shown again, the page sent another size: \(again.sends)")
    }

    // MARK: The probe's logs

    /// What the page and the mock Mac logged (`termDrawn`, `termSends`, `macPTYLog`).
    struct Log {
        /// `attached`, `reset` or a grid, each with its milliseconds: `53x30@1210`.
        var drawn: [String]
        var sends: [String] = []
        var ptys: [(surface: String, grid: String)] = []
        /// The surface whose attach carried a size: the tab on screen. The tabs beside it attach
        /// with none, and may reach the Mac before it (its session waits for its page's size).
        var sizedAttach: String?

        init(drawn: [String]) { self.drawn = drawn }

        init(_ probe: [String: String]) {
            func list(_ key: String) -> [String] {
                guard let value = probe[key], value != "-" else { return [] }
                return value.split(separator: ",").map(String.init)
            }
            drawn = list("termDrawn")
            sends = list("termSends")
            for entry in list("macPTYLog") {
                let parts = entry.split(separator: ":")
                if parts.count == 2 { ptys.append((surface: String(parts[0]), grid: String(parts[1]))) }
            }
            // `ch<channel>:attach<surface>@<size or ->`.
            for entry in list("macLog") where sizedAttach == nil {
                guard let what = entry.split(separator: ":").last, what.hasPrefix("attach") else { continue }
                let parts = what.dropFirst("attach".count).split(separator: "@")
                if parts.count == 2, parts[1] != "-" { sizedAttach = String(parts[0]) }
            }
        }

        private var events: [(what: String, ms: Int)] {
            var out: [(what: String, ms: Int)] = []
            for entry in drawn {
                let parts = entry.split(separator: "@")
                if parts.count == 2, let ms = Int(parts[1]) { out.append((what: String(parts[0]), ms: ms)) }
            }
            return out
        }

        /// The grids the page drew, in order.
        var grids: [String] { events.map { $0.what }.filter { $0 != "attached" && $0 != "reset" } }
        var resets: Int { events.filter { $0.what == "reset" }.count }
        func at(_ what: String) -> Int? { events.first { $0.what == what }?.ms }
        /// The grids `surface`'s PTY took, in order.
        func grids(of surface: String) -> [String] { ptys.filter { $0.surface == surface }.map { $0.grid } }
    }

    /// Within 12 s the page settles (for 1.5 s) where it draws the grid the Mac's PTY has
    /// (`termHost`), the app's last frame was laid out at it (`termContent`) and no still covers the
    /// screen. Returns the probe then.
    @MainActor
    private func settled(_ app: XCUIApplication, _ step: String, pane: String = TerminalOpenSizesOnceUITests.pane) -> [String: String]? {
        pause(0.6)
        func good(_ probe: [String: String]) -> Bool {
            guard let pty = probe["macPTY"], pty != pane else { return false }
            return probe["termHost"] == pty && probe["termContent"] == pty && probe["termFreeze"] == "0"
        }
        let deadline = Date().addingTimeInterval(12)
        var since: Date?
        while Date() < deadline {
            if good(probe(app)) {
                since = since ?? Date()
                if Date().timeIntervalSince(since ?? Date()) >= 1.5 { break }
            } else {
                since = nil
            }
            pause(0.25)
        }
        let now = probe(app)
        let ok = good(now) && since.map { Date().timeIntervalSince($0) >= 1.5 } == true
        let line = "CMUX_OPEN_SIZES \(step) \(Self.describe(now)): \(ok ? "ok" : "FAIL")"
        print(line)
        let attachment = XCTAttachment(string: line)
        attachment.name = "open-sizes-\(step).txt"
        attachment.lifetime = .keepAlways
        add(attachment)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "open-sizes-\(step)"
        shot.lifetime = .keepAlways
        add(shot)
        XCTAssertTrue(ok, "\(step): the page did not settle at the Mac's grid: \(Self.describe(now))")
        return ok ? now : nil
    }

    static let keys = ["termPhone", "termSends", "termDrawn", "termHost", "macPTY", "macPTYLog", "macLog", "termContent", "termFreeze", "termCursor"]

    static func describe(_ probe: [String: String]) -> String {
        keys.map { "\($0)=\(probe[$0] ?? "-")" }.joined(separator: " ")
    }

    // MARK: Triggers

    /// A swipe on the tab strip to the next tab (or back).
    @MainActor
    private func page(_ app: XCUIApplication, forward: Bool) {
        let strip = app.descendants(matching: .any)["tabs.strip"]
        guard strip.waitForExistence(timeout: 5) else {
            XCTFail("no tab strip\n\(app.debugDescription)")
            return
        }
        let center = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY))
        center.press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: forward ? -150 : 150, dy: 0)),
                     withVelocity: 300, thenHoldForDuration: 0.3)
    }

    // MARK: Launch and probe

    @MainActor
    private func launch(look: String, pane: String, screen: String? = nil) -> XCUIApplication {
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP_PANES"] = "1"
        app.launchEnvironment["CMUX_MOBILE_DEMO_TERMINAL_TAB"] = "t-strip-solo"
        app.launchEnvironment["CMUX_MOBILE_DEMO_TERMINAL_STATE"] = "attached"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-tabs",
                                "-cmuxMobile.settings.appearance", look, "-cmuxMobile.settings.horizontalTabs", "<true/>",
                                "-cmux-mobile-mock-mac-terminals", "pane", "-cmux-mobile-mock-mac-pane", pane,
                                "-cmux-mobile-mock-mac-latency-ms", "120",
                                "-cmux-mobile-mock-mac-theme", look,
                                "-cmux-edge-probe", "-cmux-mobile-term-no-intro", "-cmux-mobile-no-restore"]
        if let screen { app.launchArguments += ["-cmux-mobile-mock-mac-screen", screen] }
        app.launch()
        let tabs = app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 30), "the terminal page\n\(app.debugDescription)")
        return app
    }

    @MainActor
    private func probe(_ app: XCUIApplication) -> [String: String] {
        let element = app.descendants(matching: .any)["edge.probe"]
        guard element.exists, let value = element.value as? String else { return [:] }
        var out: [String: String] = [:]
        for pair in value.split(separator: " ") {
            let parts = pair.split(separator: "=", maxSplits: 1)
            if parts.count == 2 { out[String(parts[0])] = String(parts[1]) }
        }
        return out
    }

    @MainActor
    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "pace")], timeout: seconds)
    }
}
