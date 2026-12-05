import XCTest

/// App Review's whole walk with the demo account, screen by screen, in light and dark, on whatever
/// simulator runs it (iPhone, or an iPad with the iPhone app in compatibility mode, where App Review
/// rejected 1.0.0 on 2026-12-03). It is the evidence a person reads before a submission: every step
/// is a whole-screen capture named `walk-<device>-<look>-NN-<screen>`, and every screen's text is
/// checked for copy a v1 build must not show (Cloud, Feed, Screen Sharing, Teams launches, plans and
/// prices, unfinished words). The demo account is the server-flagged one; this DEBUG test turns it
/// on with `CMUX_MOBILE_REVIEW_DEMO=1` over the mock account, as ReviewDemoUITests does.
///
/// Developer rows (DEBUG only, never in a Release build) are not judged.
final class ReviewerWalkUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    /// Copy no screen of the v1 build may show (word matches, case-insensitive).
    static let forbidden: [(rule: String, pattern: String)] = [
        ("cloud", #"\bcloud\b"#),
        ("feed", #"\bfeed\b"#),
        ("screen-sharing", #"\bscreen sharing\b"#),
        ("teams-launch", #"\b(claude|codex) teams\b"#),
        ("billing", #"\b(subscribe|subscription|restore purchases|manage subscription|upgrade|pricing|per month|/month)\b"#),
        ("plans", #"\bplans?\b"#),
        ("unfinished", #"\b(coming soon|not yet available|not available yet|unfinished|under construction|todo|lorem)\b"#),
    ]

    private var findings: [String] = []

    @MainActor func testReviewerWalksEveryScreenWithTheDemoAccount() {
        for look in ["light", "dark"] {
            walk(look: look)
        }
        let report = XCTAttachment(string: findings.isEmpty ? "no findings" : findings.joined(separator: "\n"))
        report.name = "walk-findings"
        report.lifetime = .keepAlways
        add(report)
        XCTAssertTrue(findings.isEmpty, "walk findings:\n\(findings.joined(separator: "\n"))")
    }

    @MainActor private func walk(look: String) {
        var step = 0
        func shot(_ app: XCUIApplication, _ screen: String, judge: Bool = true) {
            step += 1
            capture(String(format: "%@-%02d-%@", look, step, screen))
            if judge { scanCopy(app, screen: "\(look) \(screen)") }
        }

        // Signed out: the sign-in screen the reviewer meets first.
        var app = launch(look: look, signedIn: false)
        _ = app.buttons.firstMatch.waitForExistence(timeout: 30)
        pause(2)
        shot(app, "sign-in")
        app.terminate()

        // Home with the demo account.
        app = launch(look: look, tab: "home")
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 30), "\(look): the shell shows\n\(app.debugDescription)")
        pause(3)
        shot(app, "home")
        // The demo Mac has no live list: Home must not say it is loading or connecting (2.1).
        for note in ["home.note.loading", "home.note.connecting"] {
            let spinner = app.descendants(matching: .any)[note].firstMatch
            if !spinner.waitForNonExistence(timeout: 5) {
                finding("\(look): Home still shows \(note) (\(spinner.label)) 8 s after launch")
            }
        }
        let tabs = app.tabBars.firstMatch.buttons.allElementsBoundByIndex.map(\.label)
        note("\(look): tab bar = \(tabs)")
        for hidden in ["Feed"] where tabs.contains(hidden) { finding("\(look): the tab bar shows \(hidden)") }

        // Chief from Home: opens, a sent message gets an answer (or says why not).
        let chief = first(app, ["home.chief", "home.chief.mac"])
        if chief.waitForExistence(timeout: 15) {
            tap(chief, in: app)
            let field = app.textViews["conversation.composer.text"]
            if field.waitForExistence(timeout: 20) {
                pause(2)
                shot(app, "chief-open")
                field.tap()
                field.typeText("What can you do?")
                let send = app.buttons["conversation.composer.send"]
                if send.waitForExistence(timeout: 5), send.isEnabled {
                    send.tap()
                    pause(1.5)
                    // An AI consent ask is the reviewer's first send: capture it, then agree.
                    let agree = app.buttons["Agree and Send"].firstMatch
                    if agree.waitForExistence(timeout: 3) {
                        shot(app, "chief-ai-consent")
                        agree.tap()
                    }
                    pause(8)
                    shot(app, "chief-after-send")
                    let messages = app.cells.matching(NSPredicate(format: "identifier BEGINSWITH 'conversation.message.'"))
                    let labels = messages.allElementsBoundByIndex.filter(\.exists).map(\.label)
                    note("\(look): chief transcript = \(labels.suffix(4))")
                    if app.alerts.firstMatch.exists { finding("\(look): Chief send shows an alert: \(app.alerts.firstMatch.label)") }
                    let replied = labels.last.map { !$0.contains("What can you do?") } ?? false
                    if !replied { finding("\(look): Chief did not answer a sent message (last: \(labels.last ?? "none"))") }
                } else {
                    finding("\(look): Chief's Send is missing or disabled with a draft")
                    shot(app, "chief-send-disabled")
                }
                // The conversation's own Back (it has no navigation bar) goes home.
                let back = app.buttons["Back"].firstMatch
                if back.exists, back.isHittable {
                    back.tap()
                    if app.tabBars.firstMatch.waitForExistence(timeout: 5) {
                        pause(1)
                        shot(app, "home-after-chief")
                    } else {
                        finding("\(look): Chief's Back did not return to Home")
                    }
                } else {
                    finding("\(look): Chief's conversation has no reachable Back")
                }
                // Chief's info page, from the name under the avatar.
                if chief.waitForExistence(timeout: 5) { tap(chief, in: app) }
                let info = first(app, ["conversation.header.name", "conversation.header", "chief.settings"])
                if info.waitForExistence(timeout: 10) {
                    tap(info, in: app)
                    pause(1.5)
                    shot(app, "chief-info")
                } else {
                    finding("\(look): Chief's conversation has no way to its info page")
                }
            } else {
                finding("\(look): Chief opened no conversation")
                shot(app, "chief-no-conversation")
            }
        } else {
            finding("\(look): Home lists no Chief")
        }
        // Each part starts from a fresh launch, so one stuck screen cannot end the walk.
        app.terminate()

        // New Message.
        app = launch(look: look, tab: "home")
        _ = app.tabBars.firstMatch.waitForExistence(timeout: 30)
        let compose = app.buttons["home.compose"].firstMatch
        if compose.waitForExistence(timeout: 10) {
            compose.tap()
            pause(1.5)
            shot(app, "home-new-message")
            let cancel = app.buttons["Cancel"].firstMatch
            if cancel.exists { cancel.tap() } else { surface(app).swipeDown(velocity: .fast) }
            pause(1)
        } else {
            finding("\(look): Home has no New Message button")
        }

        app.terminate()

        // Workspaces, the demo Mac's workspaces, a terminal, its tabs, + menu and the browser tab.
        app = launch(look: look, tab: "workspaces")
        let website = app.buttons["workspace.row.review-ws-web"]
        if website.waitForExistence(timeout: 20) {
            pause(1)
            shot(app, "workspaces")
            website.tap()
            let field = app.textViews["terminal.composer.field"]
            if field.waitForExistence(timeout: 20) {
                pause(2)
                shot(app, "terminal-website")
                field.tap()
                field.typeText("ls")
                let send = app.buttons["terminal.composer.send"]
                if send.waitForExistence(timeout: 5) { send.tap() }
                pause(3)
                shot(app, "terminal-ls")
                let keyboardKey = app.buttons["terminal.key.keyboard"]
                if app.keyboards.firstMatch.exists, keyboardKey.exists { keyboardKey.tap() }
                _ = app.keyboards.firstMatch.waitForNonExistence(timeout: 5)
            } else {
                finding("\(look): the website workspace opened no terminal")
                shot(app, "workspace-no-terminal")
            }
            let tabsButton = app.buttons["Tabs"].firstMatch
            if tabsButton.waitForExistence(timeout: 10) {
                tabsButton.tap()
                pause(1.5)
                shot(app, "workspace-tabs")
                let plus = app.buttons["New"].firstMatch
                if plus.waitForExistence(timeout: 5) {
                    plus.tap()
                    pause(1)
                    shot(app, "workspace-new-tab-menu")
                    let menuItems = app.buttons.allElementsBoundByIndex.filter(\.exists).map(\.label)
                    note("\(look): + menu = \(menuItems.prefix(20))")
                    surface(app).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.08)).tap()
                    pause(1)
                }
                let card = app.buttons.matching(NSPredicate(format: "label CONTAINS 'WebKit' AND label ENDSWITH ', tab'")).firstMatch
                if card.waitForExistence(timeout: 5) {
                    card.tap()
                    if app.webViews.firstMatch.waitForExistence(timeout: 20) {
                        pause(6)
                        shot(app, "browser-tab", judge: false)
                    } else {
                        finding("\(look): the browser tab shows no page")
                        shot(app, "browser-tab-missing")
                    }
                } else {
                    finding("\(look): no browser tab card")
                }
            } else {
                finding("\(look): the workspace has no Tabs button")
            }
        } else {
            finding("\(look): Workspaces lists no demo workspace")
            shot(app, "workspaces-empty")
        }
        app.terminate()

        // The other demo workspaces open on their terminals too.
        for (row, name) in [("review-ws-api", "api-server"), ("review-ws-notes", "notes")] {
            app = launch(look: look, tab: "workspaces")
            let button = app.buttons["workspace.row.\(row)"]
            if button.waitForExistence(timeout: 20) {
                button.tap()
                if app.textViews["terminal.composer.field"].waitForExistence(timeout: 20) {
                    pause(2)
                    shot(app, "terminal-\(name)")
                } else {
                    finding("\(look): \(name) opened no terminal")
                }
            } else {
                finding("\(look): Workspaces has no \(name)")
            }
            app.terminate()
        }

        // Settings, top to bottom.
        app = launch(look: look, tab: "settings")
        if app.tabBars.buttons["Settings"].waitForExistence(timeout: 30) {
            pause(2)
            // The review notes send the reviewer to "Delete Account" at the top of Settings, on
            // screen without scrolling (5.1.1(v); the 2026-12-03 rejection).
            let topDelete = app.buttons["settings.root.deleteAccount"].firstMatch
            if topDelete.waitForExistence(timeout: 5) {
                if !topDelete.isHittable { finding("\(look): Delete Account at the top of Settings is not on screen without scrolling") }
                note("\(look): Settings top Delete Account = \(topDelete.label), hittable \(topDelete.isHittable)")
            } else {
                note("\(look): no Delete Account row at the top of Settings in this build (Settings › Account has it)")
            }
            var last = ""
            for page in 0..<10 {
                let now = app.debugDescription.replacingOccurrences(of: #"0x[0-9a-fA-F]+"#, with: "", options: .regularExpression)
                if now == last { break }
                last = now
                shot(app, "settings-\(page)")
                surface(app).swipeUp(velocity: .slow)
                pause(0.8)
            }
        }
        app.terminate()

        // Each Settings page a reviewer can open.
        for page in ["account", "devices", "notifications", "terminal", "terminalSizing", "composer", "browser",
                     "accentColor", "longPressMenus", "chiefCalls", "team", "acknowledgements"] {
            app = launch(look: look, tab: "settings", extra: ["-cmux-mobile-settings-page", page])
            _ = app.navigationBars.firstMatch.waitForExistence(timeout: 20)
            pause(1.5)
            shot(app, "settings-page-\(page)")
            app.terminate()
        }

        // Delete Account: reachable and asks first. Never confirmed.
        app = launch(look: look, tab: "settings", extra: ["-cmux-mobile-settings-page", "account"])
        let delete = app.buttons["settings.deleteAccount"]
        scrollTo(delete, in: app)
        if delete.waitForExistence(timeout: 20) {
            shot(app, "account-delete-row")
            delete.tap()
            if app.staticTexts["Delete your cmux account?"].waitForExistence(timeout: 5) {
                pause(1)
                shot(app, "account-delete-asks")
                let cancel = app.buttons["Cancel"].firstMatch
                if cancel.exists { cancel.tap() } else { surface(app).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1)).tap() }
            } else {
                finding("\(look): Delete Account did not ask")
                shot(app, "account-delete-no-ask")
            }
        } else {
            finding("\(look): Settings › Account has no Delete Account")
        }
        app.terminate()
    }

    // MARK: Helpers

    @MainActor private func launch(look: String, signedIn: Bool = true, tab: String = "home", extra: [String] = []) -> XCUIApplication {
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        if safari.state != .notRunning { safari.terminate() }
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", look]
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        if signedIn {
            app.launchEnvironment["CMUX_MOBILE_REVIEW_DEMO"] = "1"
            app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", tab]
        } else {
            app.launchEnvironment["CMUX_MOBILE_CLEAR_AUTH"] = "1"
        }
        app.launchArguments += extra
        app.launch()
        return app
    }

    /// Every label and value on screen, judged against ``forbidden``. Developer rows are DEBUG only.
    /// A finding names the element that carries the copy (its type, frame and identifier, from the tree's line), and the
    /// screen's whole tree is attached: copy can sit in the tree off screen, behind a pushed page.
    @MainActor private func scanCopy(_ app: XCUIApplication, screen: String) {
        let text = app.debugDescription
        let found = Self.copyFindings(in: text)
        for f in found {
            finding("\(screen): [\(f.rule)] \"\(f.label.prefix(120))\" in \(f.element.prefix(200))")
        }
        if !found.isEmpty {
            let tree = XCTAttachment(string: text)
            tree.name = "walk-tree-\(screen.replacingOccurrences(of: " ", with: "-"))"
            tree.lifetime = .keepAlways
            add(tree)
        }
    }

    /// Controls VoiceOver reads as one element, by their own label: the images inside them are not read.
    static let controlTypes: Set<String> = ["Button", "Switch", "Toggle", "Link", "Slider", "Stepper"]

    /// The forbidden copy in an `XCUIApplication.debugDescription` tree, one per label. An SF Symbol inside a labelled
    /// control is not judged: `Image(systemName:)` labels itself with the symbol's name, which no screen shows and
    /// VoiceOver does not read (it reads the control's label). Settings › Terminal's Terminal Size When Shared row draws
    /// `rectangle.on.rectangle`, whose name is "Screen Sharing", a v1-hidden feature (the walk's first run on the iPad
    /// Air 11-inch, 2026-12-05). Every other element is judged: text, buttons, and an image a person can focus.
    static func copyFindings(in text: String) -> [(rule: String, label: String, element: String)] {
        let regex = try! NSRegularExpression(pattern: #"(?:label|value): '([^']*)'"#)
        var out: [(rule: String, label: String, element: String)] = []
        var seen = Set<String>()
        // The enclosing elements of the line being read, by their indent: whether each is a labelled control.
        var ancestors: [(indent: Int, isLabelledControl: Bool)] = []
        for line in text.split(separator: "\n").map(String.init) {
            let indent = line.prefix { $0 == " " }.count
            let body = line.dropFirst(indent).drop { $0 == "→" }
            while let last = ancestors.last, last.indent >= indent { ancestors.removeLast() }
            let type = String(body.prefix { $0 != "," })
            ancestors.append((indent, Self.controlTypes.contains(type) && body.contains("label: '")))
            if type == "Image", ancestors.dropLast().contains(where: \.isLabelledControl) { continue }
            let range = NSRange(line.startIndex..., in: line)
            for match in regex.matches(in: line, range: range) {
                guard let r = Range(match.range(at: 1), in: line) else { continue }
                let label = String(line[r])
                guard !label.isEmpty, seen.insert(label).inserted else { continue }
                let lower = label.lowercased()
                if lower.contains("developer") || lower.contains("dev switch") || lower.contains("mock") { continue }
                for (rule, pattern) in Self.forbidden where lower.range(of: pattern, options: .regularExpression) != nil {
                    let element = String(body).replacingOccurrences(of: #" <AX element.*$"#, with: "", options: .regularExpression)
                    out.append((rule, label, element))
                }
            }
        }
        return out
    }

    /// The scanner itself, on a tree shaped like Settings › Terminal's: the symbol's name inside the row's button is
    /// passed over; the same words as text, as a button, or as an image a person can focus are each a finding.
    func testTheCopyScannerPassesOverSymbolNamesInsideControlsOnly() {
        let row = """
        Application, 0x1, pid: 1, label: 'cmux'
          Window (Main), 0x2, {{0.0, 0.0}, {410.0, 1180.0}}
            Cell, 0x3, {{0.0, 262.5}, {370.0, 52.0}}
              Button, 0x4, {{0.0, 262.5}, {370.0, 52.0}}, identifier: 'settings.terminalSizing', label: 'Terminal Size When Shared'
                Image, 0x5, {{20.5, 280.0}, {21.0, 17.0}}, identifier: 'rectangle.on.rectangle', label: 'Screen Sharing'
                StaticText, 0x6, {{56.0, 278.2}, {208.0, 20.5}}, label: 'Terminal Size When Shared'
        """
        XCTAssertTrue(Self.copyFindings(in: row).isEmpty, "\(Self.copyFindings(in: row))")

        for shown in [
            "      StaticText, 0x7, {{56.0, 400.0}, {100.0, 20.0}}, label: 'Screen Sharing'",
            "      Button, 0x7, {{0.0, 400.0}, {370.0, 52.0}}, identifier: 'settings.screenSharing', label: 'Screen Sharing'",
            "      Image, 0x7, {{20.0, 400.0}, {21.0, 17.0}}, identifier: 'rectangle.on.rectangle', label: 'Screen Sharing'",
            "      Switch, 0x7, {{0.0, 400.0}, {370.0, 52.0}}, label: 'Plans', value: 0",
        ] {
            let found = Self.copyFindings(in: row + "\n" + shown)
            XCTAssertEqual(found.count, 1, "\(shown): \(found)")
            XCTAssertTrue(found.first.map { shown.contains($0.element) } ?? false, "\(shown): \(found)")
        }
    }

    private func finding(_ text: String) {
        findings.append(text)
        print("WALK-FINDING \(text)")
    }

    private func note(_ text: String) { print("WALK-NOTE \(text)") }

    @MainActor private func first(_ app: XCUIApplication, _ ids: [String]) -> XCUIElement {
        for id in ids {
            let element = app.descendants(matching: .any)[id].firstMatch
            if element.exists { return element }
        }
        return app.descendants(matching: .any)[ids[0]].firstMatch
    }

    @MainActor private func tap(_ element: XCUIElement, in app: XCUIApplication) {
        if element.isHittable { element.tap() } else { element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }
    }

    @MainActor private func surface(_ app: XCUIApplication) -> XCUIElement {
        let window = app.windows.firstMatch
        return window.exists ? window : app
    }

    @MainActor private func scrollTo(_ element: XCUIElement, in app: XCUIApplication) {
        var last = ""
        for _ in 0..<20 where !(element.exists && element.isHittable) {
            surface(app).swipeUp(velocity: .slow)
            let now = app.debugDescription.replacingOccurrences(of: #"0x[0-9a-fA-F]+"#, with: "", options: .regularExpression)
            if now == last { break }
            last = now
        }
    }

    private var isIPad: Bool {
        let environment = ProcessInfo.processInfo.environment
        return (environment["SIMULATOR_MODEL_IDENTIFIER"] ?? "").hasPrefix("iPad")
            || (environment["SIMULATOR_DEVICE_NAME"] ?? "").hasPrefix("iPad")
    }

    @MainActor private func capture(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "walk-\(isIPad ? "ipad" : "iphone")-\(name)"
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor private func pause(_ seconds: Double) {
        let done = expectation(description: "pause")
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { done.fulfill() }
        _ = XCTWaiter().wait(for: [done], timeout: seconds + 5)
    }
}
