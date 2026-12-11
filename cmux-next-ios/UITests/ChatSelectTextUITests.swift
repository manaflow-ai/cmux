import XCTest

/// Aziz, 2026-12-03: transcript rows get no long-press menu. A hold on chat text selects it in
/// place, as text does everywhere on iOS: the held word with handles, the loupe while it is held,
/// then the edit menu's Copy and Look Up (the shared `InPlaceTextSelection`, whose stand-in text
/// view is `chat.inPlaceSelection`). The row's actions are the answer's copy, share, retry and
/// more buttons; a prompt's Edit and Resend is in its answer's More menu. Before (CMUX-33), a
/// hold lifted the row into a menu whose Select Text opened the text in a sheet.
///
/// Both transcript paths: the native rows (standard text size) select a range in place; the
/// SwiftUI rows (every row at accessibility sizes) take the hold with `.textSelection` and show
/// the system's Copy. Light and dark; each state is attached as a screenshot.
final class ChatSelectTextUITests: XCTestCase {
    /// Rows of the long-press menus transcript rows had: none may show on a hold.
    static let menuRows = ["Select Text", "Edit and Resend", "Copy as Markdown", "Copy as Sent", "Copy Table", "Open Diff", "Copy Path"]

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testHoldSelectsTextInPlaceNativeRows() {
        for mode in ["light", "dark"] {
            run(name: "native-\(mode)", mode: mode, arguments: []) { app, paragraph in
                let selection = app.textViews["chat.inPlaceSelection"]
                paragraph.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.3)).press(forDuration: 1.0)
                XCTAssertTrue(self.selected(selection, in: app), "a hold on the answer selects in place\n\(app.debugDescription)")
                XCTAssertFalse((selection.label).isEmpty, "a word is selected, as a range")
                self.assertNoMenu(app)
                self.attach(app, "native-\(mode)-hold-answer")
                self.dismiss(selection, in: app)

                // The person's prompt, in its bubble.
                let prompt = app.descendants(matching: .any)
                    .matching(NSPredicate(format: "label BEGINSWITH %@", "Audit the transport switch")).firstMatch
                if prompt.exists, prompt.frame.minY > app.navigationBars.firstMatch.frame.maxY + 8 {
                    prompt.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.3)).press(forDuration: 1.0)
                    XCTAssertTrue(self.selected(selection, in: app), "a hold on the prompt selects in place\n\(app.debugDescription)")
                    self.assertNoMenu(app)
                    self.attach(app, "native-\(mode)-hold-prompt")
                    self.dismiss(selection, in: app)
                }
            }
        }
    }

    /// `chat.rowText=picture` (a row's text drawn off the main thread and shown as a picture) keeps what
    /// the label gives a person: a hold selects in place, a tap on a link opens it, and every row reads
    /// the same to VoiceOver. The same steps run in `label` and in `picture`, and their answers must match.
    @MainActor
    func testPictureRowsSelectOpenLinksAndReadAsLabels() {
        var read: [String: [String]] = [:]
        var link: [String: String] = [:]
        for rowText in ["label", "picture"] {
            run(name: "rowtext-\(rowText)", mode: "light", arguments: ["-devswitch.chat.rowText", rowText]) { app, paragraph in
                // What VoiceOver reads: every element with a label, in order, with its size.
                read[rowText] = self.reading(app)
                let text = XCTAttachment(string: (read[rowText] ?? []).joined(separator: "\n"))
                text.name = "rowtext-\(rowText)-reading"
                text.lifetime = .keepAlways
                self.add(text)

                let selection = app.textViews["chat.inPlaceSelection"]
                paragraph.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.3)).press(forDuration: 1.0)
                XCTAssertTrue(self.selected(selection, in: app), "\(rowText): a hold on the answer selects in place\n\(app.debugDescription)")
                XCTAssertFalse(selection.label.isEmpty, "\(rowText): a word is selected, as a range")
                self.attach(app, "rowtext-\(rowText)-hold-answer")
                self.dismiss(selection, in: app)

                // The answer's link, "the report", on the first line of its last paragraph.
                let writeUp = app.descendants(matching: .any)
                    .matching(NSPredicate(format: "label BEGINSWITH %@", "The full write-up is in")).firstMatch
                let window = app.windows.firstMatch
                for _ in 0..<4 where !(writeUp.exists && writeUp.frame.minY < window.frame.maxY - 160) {
                    let start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
                    start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -100)))
                }
                XCTAssertTrue(writeUp.exists, "\(rowText): the paragraph with the link is in the transcript\n\(app.debugDescription)")
                func state() -> String {
                    "bars=" + app.navigationBars.allElementsBoundByIndex.map { $0.identifier }.joined(separator: ",")
                        + " sheets=\(app.sheets.count) paragraph=\(writeUp.exists && writeUp.isHittable)"
                }
                let before = state()
                var outcome = "nothing opened"
                for x in [200.0, 170.0, 230.0, 140.0] {
                    writeUp.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: 11)).tap()
                    let deadline = Date().addingTimeInterval(2.5)
                    while Date() < deadline, state() == before { Thread.sleep(forTimeInterval: 0.25) }
                    if state() != before {
                        // Settled: what the tap opened, not a frame of its way there.
                        Thread.sleep(forTimeInterval: 1.5)
                        outcome = "x=\(Int(x)): \(state())"
                        break
                    }
                }
                link[rowText] = outcome
                self.attach(app, "rowtext-\(rowText)-link-tapped")
            }
        }
        // Each element by its label: its kind (text, link, button) and size. The two launches can rest a
        // row apart, so only what both show is compared, and both must show the answer's rows.
        func byLabel(_ lines: [String]) -> [String: String] {
            Dictionary(lines.map { line in (String(line.split(separator: "\t")[1]), line) }, uniquingKeysWith: { first, _ in first })
        }
        let label = byLabel(read["label"] ?? []), picture = byLabel(read["picture"] ?? [])
        let both = Set(label.keys).intersection(picture.keys).sorted()
        let outcome = XCTAttachment(string: "elements in both: \(both.count) of label \(label.count), picture \(picture.count)\n"
            + "link tap, label rows: \(link["label"] ?? "-")\nlink tap, picture rows: \(link["picture"] ?? "-")")
        outcome.name = "rowtext-outcome"
        print("ROWTEXT both=\(both.count) label=\(label.count) picture=\(picture.count) same=\(both.map { picture[$0] ?? "" } == both.map { label[$0] ?? "" })"
            + " linkLabel=[\(link["label"] ?? "-")] linkPicture=[\(link["picture"] ?? "-")]")
        outcome.lifetime = .keepAlways
        add(outcome)
        XCTAssertGreaterThanOrEqual(both.count, 8, "both launches show the same answer")
        XCTAssertTrue(both.contains { $0.hasPrefix("The transport switch holds up") }, "the answer's paragraph is read in both")
        XCTAssertEqual(both.map { picture[$0] ?? "" }, both.map { label[$0] ?? "" }, "picture rows read to VoiceOver as label rows do")
        XCTAssertEqual(link["picture"], link["label"], "a tap on a link in a picture row does what it does in a label row")
    }

    /// Every labelled element on screen, in order: its kind, the start of its label and its size.
    @MainActor
    private func reading(_ app: XCUIApplication) -> [String] {
        guard let root = try? app.snapshot() else { return [] }
        var lines: [String] = []
        func walk(_ node: any XCUIElementSnapshot) {
            if !node.label.isEmpty {
                lines.append("\(node.elementType.rawValue)\t\(node.label.prefix(80))\t\(Int(node.frame.width.rounded()))x\(Int(node.frame.height.rounded()))")
            }
            node.children.forEach(walk)
        }
        walk(root)
        return lines
    }

    /// A code block (the rich turn's bash card): a hold selects its code; its Copy button morphs to
    /// a checkmark and back.
    @MainActor
    func testHoldSelectsCodeAndCopyMorphs() {
        for mode in ["light", "dark"] {
            XCUIDevice.shared.orientation = .portrait
            let app = XCUIApplication()
            app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
            app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmuxMobile.settings.appearance", mode,
                                    "-cmux-mobile-demo", "kbd-chat-empty"]
            app.launchArguments += ZeroArm.arguments
            app.launch()
            let bar = app.buttons["agentChat.composer.collapsed"]
            XCTAssertTrue(bar.waitForExistence(timeout: 30), "the empty chat's composer\n\(app.debugDescription)")
            bar.tap()
            let field = app.textViews["chat.composer.field"]
            XCTAssertTrue(field.waitForExistence(timeout: 10), "the composer opens\n\(app.debugDescription)")
            for _ in 0..<5 where !((field.value(forKey: "hasKeyboardFocus") as? Bool) ?? false) {
                field.tap()
                _ = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasKeyboardFocus == true"), object: field)], timeout: 2)
            }
            field.typeText("Add a transport switch")
            app.buttons["Send"].firstMatch.tap()
            // The rich turn asks to run a command once; allowed, it goes on to its answer and code.
            let allow = app.buttons["Allow once"].firstMatch
            if allow.waitForExistence(timeout: 45) { allow.tap() }
            // Then it asks two things (the card pages: a tap answers the first; the second is
            // multi-select, then Answer) and writes the answer with the code.
            let webRTC = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'WebRTC'")).firstMatch
            if webRTC.waitForExistence(timeout: 45) {
                webRTC.tap()
                let connection = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Settings → Connection")).firstMatch
                XCTAssertTrue(connection.waitForExistence(timeout: 10), "the question's second page\n\(app.debugDescription)")
                connection.tap()
                let answer = app.buttons["Answer"].firstMatch
                XCTAssertTrue(answer.waitForExistence(timeout: 5), "the question's Answer\n\(app.debugDescription)")
                answer.tap()
            }
            let stop = app.buttons["Stop"].firstMatch
            let ended = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: stop)
            XCTAssertEqual(XCTWaiter.wait(for: [ended], timeout: 90), .completed, "the turn ends\n\(app.debugDescription)")
            // Close the keyboard: a hold is the transcript's, not the composer's.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)).tap()

            let code = app.descendants(matching: .any)
                .matching(NSPredicate(format: "label CONTAINS %@", "nx-remote -- swift test")).firstMatch
            let window = app.windows.firstMatch
            let barBottom = app.navigationBars.firstMatch.frame.maxY
            // The card's header (its Copy, about 46 pt above the code's line) clear of the bar too:
            // a tap on a Copy under the bar lands on the bar.
            let headerClear = barBottom + 56
            func clear() -> Bool { code.exists && code.frame.minY > headerClear && code.frame.maxY < window.frame.maxY - 140 }
            for _ in 0..<12 where !clear() {
                let start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                let up = code.exists && code.frame.minY < headerClear
                start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: up ? 140 : -140)))
            }
            XCTAssertTrue(clear(), "the bash card is on screen\n\(app.debugDescription)")
            let selection = app.textViews["chat.inPlaceSelection"]
            code.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5)).press(forDuration: 1.0)
            XCTAssertTrue(selected(selection, in: app), "a hold on code selects in place\n\(app.debugDescription)")
            assertNoMenu(app)
            attach(app, "code-\(mode)-hold")
            dismiss(selection, in: app)

            // The card's Copy: a checkmark ("Copied"), then the copy glyph again.
            let copy = app.buttons.matching(NSPredicate(format: "label == 'Copy code'")).allElementsBoundByIndex
                .first { $0.frame.midY > code.frame.minY - 60 && $0.frame.midY < code.frame.minY }
            guard let copy else {
                XCTFail("the bash card's Copy button\n\(app.debugDescription)")
                return
            }
            let tapped = Date()
            copy.tap()
            let copied = app.buttons["Copied"].firstMatch
            // "Copied" holds 1.5 s (`CopyMorph.hold`); the time says whether a slow host read it late.
            XCTAssertTrue(copied.waitForExistence(timeout: 2),
                          "the copy button shows it copied (\(String(format: "%.1f", Date().timeIntervalSince(tapped))) s after the tap)\n\(app.debugDescription)")
            attach(app, "code-\(mode)-copied")
            let back = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: copied)
            XCTAssertEqual(XCTWaiter.wait(for: [back], timeout: 5), .completed, "the copy glyph comes back")
            attach(app, "code-\(mode)-copy-back")
            app.terminate()
        }
    }

    @MainActor
    func testHoldSelectsTextWithNoMenuSwiftUIRows() {
        run(name: "swiftui", mode: "light", arguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityM"]) { app, paragraph in
            paragraph.press(forDuration: 1.2)
            let copy = app.descendants(matching: .any).matching(NSPredicate(
                format: "label == 'Copy' AND (elementType == %d OR elementType == %d)",
                XCUIElement.ElementType.menuItem.rawValue, XCUIElement.ElementType.button.rawValue
            )).firstMatch
            XCTAssertTrue(copy.waitForExistence(timeout: 5) || app.textViews["chat.inPlaceSelection"].exists,
                          "a hold selects the text with the system's Copy\n\(app.debugDescription)")
            self.assertNoMenu(app)
            self.attach(app, "swiftui-hold-answer")
        }
    }

    @MainActor
    private func run(name: String, mode: String, arguments: [String], check: (XCUIApplication, XCUIElement) -> Void) {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmuxMobile.settings.appearance", mode,
                                "-cmux-mobile-demo", "disclosure-chat"] + arguments
        app.launchArguments += ZeroArm.arguments
        app.launch()
        defer { app.terminate() }

        XCTAssertTrue(app.navigationBars.buttons["More"].firstMatch.waitForExistence(timeout: 30),
                      "the pushed agent chat opens\n\(app.debugDescription)")
        // The newest answer's first paragraph, near the bottom where the chat opens. Small drags
        // only: scrolling up into the earlier turns' incoming agent-message cards crashes the
        // base app (a SwiftUI stack overflow in AgentSenderIcon while the list prefetches).
        let paragraph = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", "The transport switch holds up")).firstMatch
        let window = app.windows.firstMatch
        // Fully below the navigation bar: `isHittable` holds for a paragraph half under the bar,
        // and a press at its center then lands on the bar.
        let barBottom = app.navigationBars.firstMatch.frame.maxY
        func clear() -> Bool { paragraph.exists && paragraph.frame.minY > barBottom + 8 && paragraph.frame.maxY < window.frame.maxY - 140 }
        for _ in 0..<6 where !clear() {
            let start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: paragraph.exists ? 120 : 180)))
        }
        XCTAssertTrue(clear(), "the answer paragraph is fully on screen\n\(app.debugDescription)")
        attach(app, "\(name)-chat")
        check(app, paragraph)
    }

    /// None of the old long-press menus' rows shows.
    @MainActor
    private func assertNoMenu(_ app: XCUIApplication) {
        for row in Self.menuRows {
            XCTAssertFalse(app.buttons[row].exists, "no long-press menu: \(row) does not show\n\(app.debugDescription)")
        }
    }

    @MainActor
    private func selected(_ selection: XCUIElement, in app: XCUIApplication, timeout: TimeInterval = 5) -> Bool {
        let menu = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Look Up'")).firstMatch
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if selection.exists && (menu.exists || !selection.label.isEmpty) { return true }
            Thread.sleep(forTimeInterval: 0.25)
        } while Date() < deadline
        return false
    }

    @MainActor
    private func dismiss(_ selection: XCUIElement, in app: XCUIApplication) {
        // A tap elsewhere clears the selection (and opens nothing). Elsewhere is the transcript's
        // trailing gutter, past the rows' 20 pt margin (no text, card or tap region there), 100 pt
        // above or below the selection and its edit menu. Not the navigation bar: a tap at
        // (0.5, 0.08) lands on the chat's title, whose menu opens and swallows the next tap (fleet
        // step 44dd944f72fbb220332f46e6: the code card's Copy only closed that menu).
        let window = app.windows.firstMatch.frame
        let top = app.navigationBars.firstMatch.frame.maxY + 24
        let bottom = window.maxY - 140
        let held = selection.frame
        let y = [held.maxY + 100, held.minY - 100].first { $0 > top && $0 < bottom } ?? (top + bottom) / 2
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: window.maxX - 10, dy: y)).tap()
        let gone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: selection)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 5), .completed, "a tap outside clears the selection\n\(app.debugDescription)")
        let titleMenu = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Files and Artifacts'")).firstMatch
        XCTAssertFalse(titleMenu.exists, "the tap outside opens nothing (not the chat's title menu)\n\(app.debugDescription)")
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
