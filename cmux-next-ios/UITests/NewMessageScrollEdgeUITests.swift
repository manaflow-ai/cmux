import XCTest

/// New Message's list scrolls under the title, To: and the message bar into UIKit's own scroll
/// edge effect (Aziz, 2026-12-04: "activate the top and bottom scroll edge effect via native apis",
/// checked with a list of more than 20 Chiefs). The demo `new-message-many` (New Message from the
/// Chief tab's "…" menu; the Chief root's own message box stays under the sheet) has the Cloud Chief
/// Atlas (the main Chief, the root), the Mac's Chief, Builder, Reviewer, a second Builder and 26 more
/// Chiefs. Real touches, light then dark: the list at
/// rest, mid-scroll (rows under both bars), at the end and back at rest; typed matches (the message
/// bar stays on the keyboard, NewMessageKeyboardUITests); the refusal line under To:; a Chief's
/// conversation under To:.
final class NewMessageScrollEdgeUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    @MainActor func testManyChiefsScrollUnderToAndTheMessageBar() {
        for look in ["light", "dark"] {
            XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
            XCUIDevice.shared.orientation = .portrait
            let app = XCUIApplication()
            app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
            app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmuxMobile.settings.appearance", look,
                                    "-cmux-mobile-demo", "new-message-many"]
            app.launch()
            app.passFirstRunSetup(appearTimeout: 6)

            XCTAssertTrue(app.openNewMessageFromChief(), "\(look): New Message from the Chief tab's menu\n\(app.debugDescription)")
            let list = app.tables["conversation.compose.suggestions"]
            let to = app.textFields["conversation.compose.to"]
            let plus = app.inNewMessage(.button, "conversation.composer.plus")
            guard list.waitForExistence(timeout: 10), to.waitForExistence(timeout: 5), plus.waitForExistence(timeout: 5) else {
                XCTFail("\(look): New Message's list, To: and message bar\n\(app.debugDescription)")
                app.terminate()
                continue
            }
            pause(1)
            let chiefs = list.cells.matching(NSPredicate(format: "identifier BEGINSWITH 'conversation.compose.suggestion.chief'"))
            XCTAssertGreaterThan(chiefs.count, 20, "\(look): more than 20 Chiefs listed")
            // The list itself runs under To: and the bar; at rest its rows sit between them.
            XCTAssertLessThan(list.frame.minY, to.frame.minY, "\(look): the list runs under To:")
            XCTAssertGreaterThan(list.frame.maxY, plus.frame.maxY, "\(look): the list runs under the message bar")
            let header = list.cells["conversation.compose.section.Chiefs"]
            XCTAssertTrue(header.exists && header.frame.minY >= to.frame.maxY, "\(look): at rest the rows start under To:")
            let restY = header.frame.minY
            attach(app, "\(look)-1-rest")

            // Mid-scroll: rows pass under To: (and the title) and under the bar.
            list.swipeUp(velocity: .slow)
            pause(1.2)
            attach(app, "\(look)-2-scrolled")
            let cells = visibleCells(list)
            XCTAssertTrue(cells.contains { $0.minY < to.frame.maxY && $0.maxY > list.frame.minY }, "\(look): a row under To:")
            XCTAssertTrue(cells.contains { $0.maxY > plus.frame.minY && $0.minY < list.frame.maxY }, "\(look): a row under the message bar")

            // The end: the last Chief rests above the bar.
            for _ in 0..<4 { list.swipeUp(velocity: .fast) }
            pause(1.5)
            attach(app, "\(look)-3-end")
            let last = app.cells["conversation.compose.suggestion.chief:mac:conv-builder-2"]
            if last.exists { XCTAssertLessThanOrEqual(last.frame.maxY, plus.frame.minY + 2, "\(look): the last row rests above the bar") }

            // Back to the top, one swipe at a time: a swipe down on a list already at its top would
            // pull the sheet down and close it.
            scrollToTop(list, header: header, restY: restY)
            XCTAssertTrue(list.exists, "\(look): New Message is still up")
            XCTAssertEqual(header.frame.minY, restY, accuracy: 1, "\(look): back at rest under To:")
            attach(app, "\(look)-4-back-at-rest")

            // Typed matches: the message bar stays on the keyboard and the rows scroll under it.
            to.typeText("Chief")
            pause(1.2)
            XCTAssertTrue(plus.exists && plus.isHittable, "\(look): matches keep the message bar")
            attach(app, "\(look)-5-typed")
            list.swipeUp(velocity: .slow)
            pause(1.2)
            attach(app, "\(look)-6-typed-scrolled")
            to.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 5))
            pause(1)
            scrollToTop(list, header: header, restY: restY)

            // The refusal line: a message with nobody in To: says so under To:, and the rows start under it.
            let field = app.inNewMessage(.textView, "conversation.composer.text")
            if field.waitForExistence(timeout: 5) {
                field.tap()
                field.typeText("hi")
                app.inNewMessage(.button, "conversation.composer.send").tap()
                let notice = app.staticTexts["conversation.compose.notice"]
                XCTAssertTrue(notice.waitForExistence(timeout: 5), "\(look): the refusal line under To:")
                pause(1)
                if header.exists, notice.exists { XCTAssertGreaterThanOrEqual(header.frame.minY, notice.frame.maxY, "\(look): rows start under the refusal line") }
                let noticeRestY = header.exists ? header.frame.minY : restY
                attach(app, "\(look)-7-refusal")
                list.swipeUp(velocity: .slow)
                pause(1.2)
                attach(app, "\(look)-8-refusal-scrolled")
                scrollToTop(list, header: header, restY: noticeRestY)
            } else {
                XCTFail("\(look): the message field\n\(app.debugDescription)")
            }

            // A Chief picked: its conversation under To:, whose transcript takes the top edge. The Mac's
            // Chief, second under the demo's main Chief (Atlas, the Chief tab's root under the sheet, for
            // which New Message keeps a blank page: no second copy of the root's conversation). The Mac's
            // other Chiefs keep nothing in the demo, so theirs is blank too.
            let chief = list.cells["conversation.compose.suggestion.chief:mac"]
            let pickable = chief.waitForExistence(timeout: 5) && chief.isHittable
            XCTAssertTrue(pickable, "\(look): the Mac's Chief to pick\n\(app.debugDescription)")
            if pickable {
                chief.tap()
                XCTAssertTrue(app.otherElements["conversation.compose.existing"].waitForExistence(timeout: 10)
                              || app.descendants(matching: .any)["conversation.compose.existing"].waitForExistence(timeout: 5),
                              "\(look): the Chief's conversation under To:")
                pause(1.5)
                attach(app, "\(look)-9-existing-conversation")
            }
            app.terminate()
        }
    }

    /// The system's edges soften the rows under To: and the message bar (T1, 2026-12-05, after T25's
    /// audit of the top bars). Mid-list, three places 40 pt apart, each taken with the edges and with
    /// every edge hidden (the edge probe, `-cmux-scroll-edge-probe`); ``EdgeProfile`` gives how much
    /// of the rows still shows (1 = as sharp as with no edge). To: and the bar are glass capsules
    /// with their text inside the glass: UIKit shapes an edge under glass alone to end at the glass's
    /// middle, seen from the screen's edge (a list's bar of glass buttons, T25), so the rows soften
    /// from the title down to To:'s middle and from the keyboard up to the bar's middle, and show
    /// through the glass's far half. Asserted, from the probe's report: each edge container holds
    /// its element (To:, the bar) and serves an edge in the automatic style (iOS 27; soft on iOS 26)
    /// (ConversationComposeViewController.edgeStyle); UIKit's edge views reach past To:'s bottom and
    /// over the whole bar; and the rows fade in the 24 pt over To: (under the title) and under the
    /// bar's lower half. On the base sheet no row ever passed under either, so nothing there moved.
    @MainActor func testTheEdgesCoverToAndTheMessageBar() {
        for look in ["light", "dark"] {
            XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
            XCUIDevice.shared.orientation = .portrait
            let app = XCUIApplication()
            app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
            app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmuxMobile.settings.appearance", look,
                                    "-cmux-mobile-demo", "new-message-many", "-cmux-scroll-edge-probe"]
            app.launch()
            app.passFirstRunSetup(appearTimeout: 6)
            XCTAssertTrue(app.openNewMessageFromChief(), "\(look): New Message from the Chief tab's menu\n\(app.debugDescription)")
            let list = app.tables["conversation.compose.suggestions"]
            let probe = app.descendants(matching: .any)["scroll.edge.probe"]
            guard list.waitForExistence(timeout: 10), probe.waitForExistence(timeout: 5) else {
                XCTFail("\(look): New Message's list and the edge probe\n\(app.debugDescription)")
                app.terminate()
                continue
            }
            pause(1.5)
            attach(app, "\(look)-edges-0-rest")

            // Into the list's middle, then 40 pt on twice: rows under To: and under the bar.
            var pairs: [(shown: XCUIScreenshot, hidden: XCUIScreenshot)] = []
            var reports: [String] = []
            for k in 1...3 {
                drag(list, by: k == 1 ? -app.frame.height * 0.2 : -40)
                pause(1.2)
                let report = probe.value as? String ?? ""
                let shown = XCUIScreen.main.screenshot()
                probe.tap()
                pause(0.8)
                let hidden = XCUIScreen.main.screenshot()
                probe.tap()
                pause(0.8)
                pairs.append((shown, hidden))
                reports.append(report)
                attach(shown, "\(look)-edges-\(k)-mid")
                attach(hidden, "\(look)-edges-\(k)-hidden")
                attach(text: report, "\(look)-edges-\(k)-mid.txt")
            }

            let edges = reports.flatMap { EdgeProfile.servedEdges(report: $0) }
            let to = edges.first { $0.edge == "top" && $0.container.hasSuffix("ComposeRecipientField") }
            // The message bar's edge container: the bar on iOS 27; on iOS 26 a shelf behind its glass,
            // never the bar, since glass in a container takes the edge's glass style there
            // (BottomEdgeShelf.isNeeded, ComposerGlassScrollEdgeTests). The sheet's bar: the Chief
            // root's own, under the sheet, is walked first.
            var barContainer = "BottomEdgeShelf"
            if #available(iOS 27.0, *) { barContainer = "ComposerHostView" }
            let bar = edges.last { $0.edge == "bottom" && $0.container.hasSuffix(barContainer) }
            guard let to, let bar else {
                XCTFail("\(look): no edge container on To: (\(to == nil ? "missing" : "found")) or on the message bar (\(bar == nil ? "missing" : "found")):\n\(reports.first ?? "")")
                app.terminate()
                continue
            }
            for edge in [to, bar] {
                XCTAssertGreaterThan(edge.elements, 0, "\(look): the \(edge.edge) edge container \(edge.container) holds no element")
                // iOS 27 the automatic style; iOS 26 keeps the soft one (ConversationComposeViewController.edgeStyle).
                var style = "soft"
                if #available(iOS 27.0, *) { style = "automatic" }
                XCTAssertEqual(edge.style, style, "\(look): the list's \(edge.edge) edge style under \(edge.container)")
            }
            // UIKit's edge views (the list's, frontmost; the Chief conversation under the sheet has its own behind it).
            let effects = reports.flatMap(Self.edgeViews)
            XCTAssertTrue(effects.contains { $0.minY <= to.frame.minY && $0.maxY >= to.frame.maxY + 4 },
                          "\(look): no edge view runs from over To: to past its bottom (\(Int(to.frame.maxY)) pt): \(effects)")
            XCTAssertTrue(effects.contains { $0.minY <= bar.frame.minY - 4 && $0.maxY >= bar.frame.maxY },
                          "\(look): no edge view covers the message bar (\(Int(bar.frame.minY))-\(Int(bar.frame.maxY)) pt): \(effects)")
            let profile = EdgeProfile(pairs: pairs, points: app.frame.size, through: bar.frame.maxY + 16)
            let overTo = profile.mean(from: to.frame.minY - 24, to: to.frame.minY)
            let barLower = profile.mean(from: bar.frame.midY, to: bar.frame.maxY)
            func f(_ v: Double?) -> String { v.map { String(format: "%.2f", $0) } ?? "-" }
            let line = "to=\(Int(to.frame.minY))-\(Int(to.frame.maxY)) bar=\(Int(bar.frame.minY))-\(Int(bar.frame.maxY)) "
                + "over_to=\(f(overTo)) to_upper=\(f(profile.mean(from: to.frame.minY, to: to.frame.midY))) "
                + "under_to=\(f(profile.mean(from: to.frame.maxY - 24, to: to.frame.maxY))) "
                + "below_to=\(f(profile.mean(from: to.frame.maxY + 16, to: to.frame.maxY + 48))) "
                + "over_bar=\(f(profile.mean(from: bar.frame.minY, to: bar.frame.minY + 24))) bar_lower=\(f(barLower)) "
                + "above_bar=\(f(profile.mean(from: bar.frame.minY - 48, to: bar.frame.minY - 16))) profile="
                + profile.bands.map { "\(Int($0.y)):\(f($0.shown))" }.joined(separator: ",")
            print("CMUX_EDGE_PROFILE \(look)-new-message-edges \(line)")
            attach(text: line, "profile-\(look)-new-message-edges.txt")
            if let overTo {
                XCTAssertLessThanOrEqual(overTo, EdgeProfile.footLimit,
                                         "\(look): \(f(overTo)) of the rows still shows in the 24 pt over To: (\(line))")
            } else {
                XCTFail("\(look): no row moved under the title, over To:, to measure (\(line))")
            }
            if let barLower {
                XCTAssertLessThanOrEqual(barLower, EdgeProfile.footLimit,
                                         "\(look): \(f(barLower)) of the rows still shows under the message bar's lower half (\(line))")
            } else {
                XCTFail("\(look): no row moved under the message bar to measure (\(line))")
            }
            app.terminate()
        }
    }

    /// UIKit's edge effect views on screen in the probe's report
    /// (`effect;UIKit.ScrollEdgeEffectView;X,Y,W,H;alpha=A;...`): near x 0, most of the screen wide,
    /// alpha over 0.5.
    nonisolated static func edgeViews(_ report: String) -> [CGRect] {
        report.split(separator: "\n").compactMap { line -> CGRect? in
            guard line.hasPrefix("effect;UIKit.ScrollEdgeEffectView;") else { return nil }
            let fields = line.split(separator: ";")
            let frame = fields[2].split(separator: ",").compactMap { Double($0) }
            let alpha = fields.count > 3 && fields[3].hasPrefix("alpha=") ? Double(fields[3].dropFirst(6)) ?? 0 : 0
            guard frame.count == 4, abs(frame[0]) < 1, frame[2] > 200, alpha > 0.5 else { return nil }
            return CGRect(x: frame[0], y: frame[1], width: frame[2], height: frame[3])
        }
    }

    /// Moves the rows by `dy` points (up negative), from the middle of the list, held before lifting
    /// so nothing flings.
    @MainActor private func drag(_ list: XCUIElement, by dy: CGFloat) {
        let start = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: dy)),
                    withVelocity: .slow, thenHoldForDuration: 0.4)
    }

    /// Drags the rows down until the first one is back at `restY` (where it rested before any
    /// scroll). Each drag goes 40 pt past what is left, so it never ends inside the touch's slop
    /// (a smaller drag does not scroll at all), and holds before lifting, so nothing flings: the
    /// little left over pulls the sheet a few points, and a held sheet springs back.
    @MainActor private func scrollToTop(_ list: XCUIElement, header: XCUIElement, restY: CGFloat) {
        for _ in 0..<12 {
            let left = header.exists ? restY - header.frame.minY : 300
            if left <= 0.5 { return }
            let start = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: min(300, left + 40))),
                        withVelocity: .slow, thenHoldForDuration: 0.4)
            pause(0.8)
        }
    }

    @MainActor private func visibleCells(_ list: XCUIElement) -> [CGRect] {
        list.cells.allElementsBoundByIndex.filter(\.exists).map(\.frame)
    }

    private func pause(_ seconds: Double) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "settle")], timeout: seconds)
    }

    private func attach(_ app: XCUIApplication, _ name: String) {
        attach(XCUIScreen.main.screenshot(), name)
    }

    private func attach(_ screenshot: XCUIScreenshot, _ name: String) {
        let shot = XCTAttachment(screenshot: screenshot)
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func attach(text: String, _ name: String) {
        let attachment = XCTAttachment(string: text)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
