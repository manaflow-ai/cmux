import XCTest

/// Terminal links from the text selection, like Cmd-click on the Mac: a selection over any
/// part of a link (a fragment, the whole URL, the row around it, a URL the terminal wrapped
/// or a program broke over rows, an OSC 8 link's label) adds Open Link and Copy Link to the
/// selection's edit menu; Open Link opens the in-app browser tab beside the terminal. The
/// mock shell's `links` command prints the fixtures; `-CmuxMobileLinkDemo SCENARIO` selects
/// one and opens the menu (`TerminalLinkDemo`). Every scenario in light and dark.
/// `cmux-next-ios-sim.sh test ui=TerminalLinkSelectionUITests video`.
final class TerminalLinkSelectionUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    /// Each scenario and the link its menu should offer (nil: no link rows).
    static let expected: [(String, String?)] = [
        ("plain-fragment", "https://cmux.com/docs/ios"),
        ("plain-whole", "https://cmux.com/docs/ios"),
        ("plain-row", "https://cmux.com/docs/ios"),
        ("wrapped-head", "https://github.com/manaflow-ai/cmux/pull/71234/files?diff=split&w=1#diff-terminal-links-selection-open-link-menu"),
        ("wrapped-tail", "https://github.com/manaflow-ai/cmux/pull/71234/files?diff=split&w=1#diff-terminal-links-selection-open-link-menu"),
        ("broken-tail", "https://example.com/claude/broke/this/link/at/the/edge?step=3"),
        ("osc8-word", "https://cmux.com/blog/terminal-links"),
        ("osc8-whole", "https://cmux.com/blog/terminal-links"),
        ("localhost", "http://localhost:5173/"),
        ("file", "file:///Users/me/App.swift"),
        ("punct", "https://cmux.com/blog"),
        ("prose", nil),
        ("two-links", nil),
        ("codex-head", codexPath),
        ("codex-tail", codexPath),
        ("home-path", homeReport),
    ]

    /// T124: `~/…` paths as Claude Code prints them (`links` rows 11 and 12), opened on the Mac
    /// under its home folder.
    static let homeReport = "file:///~/Development/reports/agent-triple-logo.html"
    static let homeDropped = "file:///~/Development/reports/agent-triple-logo-mac-dropped/"

    /// The path Codex's plain reply wrapped after a `/` short of the right edge (`links` row 10).
    static let codexPath = "file:///Users/example/Development/cmux-v2-record-club/world/proof.html"

    @MainActor
    func testEveryScenarioInLightAndDark() {
        for appearance in [XCUIDevice.Appearance.light, .dark] {
            XCUIDevice.shared.appearance = appearance
            let mode = appearance == .dark ? "dark" : "light"
            for (scenario, link) in Self.expected {
                let app = launch(scenario)
                let value = ready(app, scenario)
                XCTAssertTrue(value.contains("link=\(link ?? "none")"), "\(scenario) \(mode): \(value)")
                let open = app.menuItems["Open Link"]
                if link == nil {
                    XCTAssertTrue(menuItem(app, "Copy"), "\(scenario): the menu shows\n\(app.debugDescription)")
                    XCTAssertFalse(menuHas(app, "Open Link"), "\(scenario): no Open Link without one link")
                } else {
                    XCTAssertTrue(open.waitForExistence(timeout: 5), "\(scenario) \(mode): Open Link\n\(app.debugDescription)")
                    let copyTitle = link?.hasPrefix("file:") == true ? "Copy Path" : "Copy Link"
                    XCTAssertTrue(menuItem(app, copyTitle), "\(scenario): \(copyTitle)\n\(app.debugDescription)")
                }
                attach(app, "\(scenario)-\(mode)")
                app.terminate()
            }
        }
        XCUIDevice.shared.appearance = .light
    }

    /// Open Link on a fragment of a URL opens the whole link in a browser tab beside the terminal.
    @MainActor
    func testOpenLinkOpensTheInAppBrowserTab() {
        let app = launch("plain-fragment")
        _ = ready(app, "plain-fragment")
        let open = app.menuItems["Open Link"]
        XCTAssertTrue(open.waitForExistence(timeout: 5), "Open Link\n\(app.debugDescription)")
        attach(app, "open-link-menu")
        open.tap()
        // The demo workspace has a browser tab already; the new one shows the link's host.
        let address = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == 'browser.addressLabel' AND label CONTAINS 'cmux.com'")).firstMatch
        XCTAssertTrue(address.waitForExistence(timeout: 15), "a browser tab at the link opened\n\(app.debugDescription)")
        pause(2)
        attach(app, "open-link-browser-tab")
    }

    /// Copy Link copies the whole link from a fragment; Copy Path copies a file's path.
    @MainActor
    func testCopyLinkAndCopyPath() {
        for (scenario, title, text) in [("wrapped-tail", "Copy Link", Self.expected[4].1 ?? ""),
                                        ("file", "Copy Path", "/Users/me/App.swift"),
                                        ("osc8-word", "Copy Link", "https://cmux.com/blog/terminal-links")] {
            let app = launch(scenario)
            _ = ready(app, scenario)
            let copy = app.menuItems[title]
            XCTAssertTrue(menuItem(app, title), "\(scenario): \(title)\n\(app.debugDescription)")
            copy.tap()
            // The runner cannot read the app's pasteboard; the demo probe reports what it copied.
            let probe = app.descendants(matching: .any)["terminal.linkdemo.probe"]
            var copied: String?
            for _ in 0..<10 where copied == nil {
                let value = probe.value as? String ?? ""
                copied = value.range(of: " copied=").map { String(value[$0.upperBound...]) }
                if copied == nil { pause(0.5) }
            }
            XCTAssertEqual(copied, text, scenario)
            attach(app, "\(scenario)-copied")
            app.terminate()
        }
    }

    /// A person's long press on one word of an OSC 8 link's label: the menu opens the link
    /// the program set, not the words.
    @MainActor
    func testLongPressOnAnOSC8Label() {
        for scenario in ["osc8-word", "localhost", "prose"] {
            let app = launch(scenario, press: true)
            let value = ready(app, scenario)
            guard let point = Self.point(value) else { return XCTFail("no point: \(value)") }
            let window = app.windows.firstMatch.frame
            app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: point.x - window.minX, dy: point.y - window.minY))
                .press(forDuration: 0.9)
            XCTAssertTrue(app.menuItems.firstMatch.waitForExistence(timeout: 5), "\(scenario): the menu after a long press\n\(app.debugDescription)")
            XCTAssertEqual(menuHas(app, "Open Link"), scenario != "prose", scenario)
            attach(app, "\(scenario)-long-press")
            app.terminate()
        }
    }

    /// A tap on a word of an OSC 8 link's label opens the link the program set (Claude Code
    /// and Codex label links with any words); a tap on prose opens nothing.
    @MainActor
    func testTapOnAnOSC8LabelOpensItsLink() {
        for (scenario, link) in [("osc8-word", "https://cmux.com/blog/terminal-links"), ("prose", nil)] {
            let app = launch(scenario, press: true)
            let value = ready(app, scenario)
            guard let point = Self.point(value) else { return XCTFail("no point: \(value)") }
            attach(app, "\(scenario)-before-tap")
            let window = app.windows.firstMatch.frame
            app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: point.x - window.minX, dy: point.y - window.minY))
                .tap()
            let probe = app.descendants(matching: .any)["terminal.linkdemo.probe"]
            var opened: String?
            for _ in 0..<(link == nil ? 4 : 10) where opened == nil {
                let value = probe.value as? String ?? ""
                opened = value.range(of: " opened=").map { String(value[$0.upperBound...].prefix { $0 != " " }) }
                if opened == nil { pause(0.5) }
            }
            XCTAssertEqual(opened, link, scenario)
            pause(1)
            attach(app, "\(scenario)-tapped")
            app.terminate()
        }
    }

    /// A long press on the home folder in the first row of a path Codex wrapped short of the
    /// edge: Open Link opens the whole path through `proof.html`, not the folder.
    @MainActor
    func testLongPressOnACodexWrappedPathOpensTheWholePath() {
        for scenario in ["codex-head", "codex-tail"] {
            let app = launch(scenario, press: true)
            let value = ready(app, scenario)
            guard let point = Self.point(value) else { return XCTFail("no point: \(value)") }
            attach(app, "\(scenario)-before")
            let window = app.windows.firstMatch.frame
            app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: point.x - window.minX, dy: point.y - window.minY))
                .press(forDuration: 0.9)
            let open = app.menuItems["Open Link"]
            XCTAssertTrue(open.waitForExistence(timeout: 5), "\(scenario): Open Link\n\(app.debugDescription)")
            attach(app, "\(scenario)-menu")
            open.tap()
            let probe = app.descendants(matching: .any)["terminal.linkdemo.probe"]
            var opened: String?
            for _ in 0..<10 where opened == nil {
                let value = probe.value as? String ?? ""
                opened = value.range(of: " opened=").map { String(value[$0.upperBound...].prefix { $0 != " " }) }
                if opened == nil { pause(0.5) }
            }
            XCTAssertEqual(opened, Self.codexPath, scenario)
            pause(2)
            attach(app, "\(scenario)-opened")
            app.terminate()
        }
    }

    /// T124 (Aziz's recording): a long press on a `~/…` path an agent printed offers Open Link,
    /// and Open Link opens the path in the in-app browser. The press lands on the blank end of
    /// the short row above the path, where a finger's touch reads: it still takes the path,
    /// whole, with the menu at the selection.
    @MainActor
    func testLongPressOnAHomePathOpensIt() {
        for (scenario, path) in [("home-path", Self.homeReport), ("home-near", Self.homeDropped)] {
            let app = launch(scenario, press: true)
            let value = ready(app, scenario)
            guard let point = Self.point(value) else { return XCTFail("no point: \(value)") }
            attach(app, "\(scenario)-before")
            let window = app.windows.firstMatch.frame
            app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: point.x - window.minX, dy: point.y - window.minY))
                .press(forDuration: 0.9)
            let open = app.menuItems["Open Link"]
            XCTAssertTrue(open.waitForExistence(timeout: 5), "\(scenario): Open Link\n\(app.debugDescription)")
            attach(app, "\(scenario)-menu")
            let probe = app.descendants(matching: .any)["terminal.linkdemo.probe"]
            app.menuItems["Open Link"].tap()
            var opened: String?
            for _ in 0..<10 where opened == nil {
                let value = probe.value as? String ?? ""
                opened = value.range(of: " opened=").map { String(value[$0.upperBound...].prefix { $0 != " " }) }
                if opened == nil { pause(0.5) }
            }
            XCTAssertEqual(opened, path, scenario)
            // The in-app browser shows the opened tab.
            let address = app.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier == 'browser.addressLabel'")).firstMatch
            XCTAssertTrue(address.waitForExistence(timeout: 15), "\(scenario): a browser tab opened\n\(app.debugDescription)")
            pause(2)
            attach(app, "\(scenario)-opened")
            app.terminate()
        }
    }

    // MARK: Helpers

    /// Waits for the edit menu, then pages through it (a phone shows two or three items a
    /// page) until `title` is on screen. False when no page has it.
    @MainActor
    private func menuItem(_ app: XCUIApplication, _ title: String) -> Bool {
        guard app.menuItems.firstMatch.waitForExistence(timeout: 5) else { return false }
        for _ in 0..<4 {
            if app.menuItems[title].exists { return true }
            let next = app.buttons["Next Page"]
            guard next.exists, next.isHittable else { return false }
            next.tap()
            pause(0.5)
        }
        return app.menuItems[title].exists
    }

    /// Whether the menu offers `title` on its first page (where Open Link always sits).
    @MainActor
    private func menuHas(_ app: XCUIApplication, _ title: String) -> Bool {
        _ = app.menuItems.firstMatch.waitForExistence(timeout: 5)
        return app.menuItems[title].exists
    }

    @MainActor
    private func launch(_ scenario: String, press: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-idle",
                                "-cmux-mobile-term-no-intro", "-CmuxMobileLinkDemo", scenario]
        if press { app.launchArguments.append("-CmuxMobileLinkDemoPress") }
        app.launch()
        return app
    }

    @MainActor
    private func ready(_ app: XCUIApplication, _ scenario: String) -> String {
        let probe = app.descendants(matching: .any)["terminal.linkdemo.probe"]
        XCTAssertTrue(probe.waitForExistence(timeout: 30), "probe\n\(app.debugDescription)")
        let deadline = Date().addingTimeInterval(30)
        var value = ""
        while Date() < deadline {
            value = probe.value as? String ?? ""
            if value.hasPrefix("ready") || value.hasPrefix("missing") { break }
            pause(0.5)
        }
        XCTAssertTrue(value.hasPrefix("ready \(scenario)"), "\(scenario): \(value)")
        pause(1)
        return value
    }

    static func point(_ value: String) -> CGPoint? {
        guard let field = value.split(separator: " ").first(where: { $0.hasPrefix("point=") }) else { return nil }
        let numbers = field.dropFirst("point=".count).split(separator: ",").compactMap { Double($0) }
        return numbers.count == 2 ? CGPoint(x: numbers[0], y: numbers[1]) : nil
    }

    @MainActor private func pause(_ seconds: TimeInterval) {
        let wait = XCTestExpectation(description: "settle")
        wait.isInverted = true
        _ = XCTWaiter.wait(for: [wait], timeout: seconds)
    }

    @MainActor private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
