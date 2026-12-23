import XCTest

/// Aziz, 2026-12-10, on the Chief tab after #78963 put Teams and "…" in the system navigation bar:
/// "Chief header needs to be part of the top toolbar and aligned as it was before ... also the
/// ellipsis button should be a circle not an oval". Before, the header's avatar sat on the circles'
/// row (its top level with theirs) and the name capsule 55 pt under that top; the bar's row moved the
/// avatar and name a bar lower, and the bar put "…" on glass 52 by 44.
///
/// On the Chief root and on a pushed conversation (Design), dark and light: the name capsule's top is
/// 55 pt under the bar buttons' top, as on the base, and "…" is on a 44 pt circle like Teams.
final class ChiefHeaderBarUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor
    func testChiefHeaderSitsOnTheBarsRowDark() { walk("dark") }

    @MainActor
    func testChiefHeaderSitsOnTheBarsRowLight() { walk("light") }

    /// The name capsule's top under the bar buttons' top: the header's avatar at the buttons' top,
    /// the capsule 55 pt under it (`ConversationHeaderView`'s `top + 55`), as before the bar.
    static let nameBelowButtonsTop: CGFloat = 55

    @MainActor
    private func walk(_ look: String) {
        let app = launch(look)
        defer { app.terminate() }
        let teams = app.navigationBars.buttons["chief.teams"].firstMatch
        XCTAssertTrue(teams.waitForExistence(timeout: 30), "\(look): Teams\n\(app.debugDescription)")
        pause(2)
        let rootName = app.buttons.matching(identifier: "conversation.header.name").firstMatch
        XCTAssertTrue(rootName.waitForExistence(timeout: 10), "\(look): the root's name\n\(app.debugDescription)")
        let more = app.buttons["conversation.header.trailing"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 10), "\(look): the … button\n\(app.debugDescription)")
        report(app, "\(look) root", leading: teams.frame, name: rootName.frame, more: more.frame)
        assertHeaderOnTheRow(app, "\(look) root", buttons: teams.frame, name: rootName.frame)
        let shot = app.screenshot()
        attach(shot, "\(look)-1-root")
        assertMoreIsACircle(shot, "\(look) root", look: look, teams: teams.frame, more: more.frame)

        more.tap()
        let conversations = app.buttons["Conversations"].firstMatch
        XCTAssertTrue(conversations.waitForExistence(timeout: 5), "\(look): the menu's Conversations\n\(app.debugDescription)")
        conversations.tap()
        let design = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Design")).firstMatch
        XCTAssertTrue(design.waitForExistence(timeout: 5), "\(look): Design\n\(app.debugDescription)")
        design.tap()
        attach(app.screenshot(), "\(look)-2-push")
        let designName = app.buttons.matching(identifier: "conversation.header.name")
            .matching(NSPredicate(format: "label == %@", "Design")).firstMatch
        XCTAssertTrue(designName.waitForExistence(timeout: 15), "\(look): Design's header\n\(app.debugDescription)")
        pause(2)
        let back = app.navigationBars.buttons.element(boundBy: 0)
        XCTAssertTrue(back.exists, "\(look): no system Back on the pushed conversation\n\(app.debugDescription)")
        let pushedMore = app.buttons.matching(identifier: "conversation.header.trailing")
            .allElementsBoundByIndex.last { $0.isHittable } ?? more
        report(app, "\(look) pushed", leading: back.frame, name: designName.frame, more: pushedMore.frame)
        assertHeaderOnTheRow(app, "\(look) pushed", buttons: back.frame, name: designName.frame)
        let pushedShot = app.screenshot()
        attach(pushedShot, "\(look)-3-pushed")
        assertMoreIsACircle(pushedShot, "\(look) pushed", look: look, teams: back.frame, more: pushedMore.frame)

        back.tap()
        attach(app.screenshot(), "\(look)-4-pop")
        XCTAssertTrue(app.navigationBars.buttons["chief.teams"].firstMatch.waitForExistence(timeout: 10),
                      "\(look): Back did not reach the root\n\(app.debugDescription)")
        pause(1)
        let again = app.buttons.matching(identifier: "conversation.header.name").firstMatch
        assertHeaderOnTheRow(app, "\(look) root again", buttons: app.navigationBars.buttons["chief.teams"].firstMatch.frame,
                             name: again.frame)
        attach(app.screenshot(), "\(look)-5-root-again")
    }

    /// Aziz, 2026-12-10: "when I switch tabs to Chief the toolbar moves upwards from a different
    /// position". The root traces where its bar's "…" and the bar are drawn on each frame for the
    /// first 40 frames after it appears (`chief.root.barTrace`): the launch, then a switch to Chief
    /// from Settings and from Workspaces. Every frame the same place.
    @MainActor
    func testSwitchingToChiefKeepsTheBarStill() {
        let app = launch("dark")
        defer { app.terminate() }
        XCTAssertTrue(app.navigationBars.buttons["chief.teams"].firstMatch.waitForExistence(timeout: 30),
                      "Teams\n\(app.debugDescription)")
        pause(2)
        var last = assertStillTrace(app, "launch", after: 0)
        for other in ["Settings", "Workspaces", "Settings"] {
            tab(app, other).tap()
            pause(1.5)
            tab(app, "Chief").tap()
            attach(app.screenshot(), "switch-from-\(other.lowercased())")
            pause(2)
            last = assertStillTrace(app, "\(other) -> Chief", after: last)
        }
    }

    @MainActor
    private func tab(_ app: XCUIApplication, _ name: String) -> XCUIElement {
        let inBar = app.tabBars.buttons[name].firstMatch
        return inBar.exists ? inBar : app.buttons[name].firstMatch
    }

    /// Reads the newest trace (its number past `after`) and checks the drawn "…" and bar never move.
    @MainActor
    @discardableResult
    private func assertStillTrace(_ app: XCUIApplication, _ step: String, after: Int,
                                  file: StaticString = #filePath, line: UInt = #line) -> Int {
        let probe = app.descendants(matching: .any)["chief.root.barTrace"].firstMatch
        let value = probe.exists ? (probe.value as? String ?? "") : ""
        print("CMUX_CHIEF_BAR_TRACE \(step): \(value)")
        let trace = XCTAttachment(string: "\(step): \(value)")
        trace.name = "bar-trace \(step)"
        trace.lifetime = .keepAlways
        add(trace)
        let parts = value.split(separator: " ")
        let number = parts.first.flatMap { Int($0.dropFirst()) } ?? 0
        XCTAssertGreaterThan(number, after, "\(step): no new bar trace (\(value))", file: file, line: line)
        let frames = parts.dropFirst().compactMap { frame -> (more: Int, bar: Int)? in
            let fields = frame.split(separator: "/").compactMap { Int($0.filter { $0 != "h" }) }
            guard fields.count >= 2, fields[0] >= 0 else { return nil }
            return (fields[0], fields[1])
        }
        XCTAssertGreaterThan(frames.count, 5, "\(step): too few frames traced (\(value))", file: file, line: line)
        let mores = frames.map(\.more), bars = frames.map(\.bar)
        XCTAssertLessThanOrEqual((mores.max() ?? 0) - (mores.min() ?? 0), 1,
                                 "\(step): the bar's … moved while Chief appeared: \(mores)", file: file, line: line)
        XCTAssertLessThanOrEqual((bars.max() ?? 0) - (bars.min() ?? 0), 1,
                                 "\(step): the bar moved while Chief appeared: \(bars)", file: file, line: line)
        return number
    }

    @MainActor
    private func assertHeaderOnTheRow(_ app: XCUIApplication, _ step: String, buttons: CGRect, name: CGRect,
                                      file: StaticString = #filePath, line: UInt = #line) {
        // The row's top from the button's middle: Teams' frame is its glyph's (36 pt), Back's its glass (44 pt).
        let rowTop = buttons.midY - 22
        XCTAssertEqual(name.minY - rowTop, Self.nameBelowButtonsTop, accuracy: 1.5,
                       "\(step): the name capsule (\(name)) is not \(Self.nameBelowButtonsTop) pt under the bar buttons' row top (\(rowTop), \(buttons)); \(probe(app))",
                       file: file, line: line)
    }

    /// The glass around "…" on the screenshot, as wide as it is tall and as tall as Teams' 44 pt:
    /// read along the row through its middle and the column through its middle, where the glass is
    /// brighter than the dark page around it (dark only: on a light page the glass is as light).
    @MainActor
    private func assertMoreIsACircle(_ shot: XCUIScreenshot, _ step: String, look: String, teams: CGRect, more: CGRect,
                                     file: StaticString = #filePath, line: UInt = #line) {
        // Over the transcript (the root) the glass is brighter than 40; over the pushed page's black, than 15.
        let threshold: UInt8 = step.hasSuffix("pushed") ? 15 : 40
        guard look == "dark",
              let glass = Self.brightSpan(in: shot.image, around: CGPoint(x: more.midX, y: more.midY), threshold: threshold) else { return }
        print("CMUX_CHIEF_HEADER \(step) moreGlass=\(glass) teams=\(teams) more=\(more)")
        // The bar's row is 44 pt tall (Teams' glass): a circle is as wide. Its height is read only over the
        // pushed page's plain black; on the root the transcript's bubbles behind run on past the glass.
        XCTAssertEqual(glass.width, 44, accuracy: 1.5, "\(step): the … glass is \(glass.width) wide, not a 44 pt circle (\(glass))",
                       file: file, line: line)
        if step.hasSuffix("pushed") {
            XCTAssertEqual(glass.height, 44, accuracy: 1.5, "\(step): the … glass is \(glass.height) tall, not 44", file: file, line: line)
        }
    }

    /// The bright run through `point` along its row and its column, in points.
    static func brightSpan(in image: UIImage, around point: CGPoint, threshold: UInt8 = 40) -> CGSize? {
        guard let cg = image.cgImage else { return nil }
        let width = cg.width, height = cg.height
        var pixels = [UInt8](repeating: 0, count: width * height)
        guard let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        let scale = CGFloat(width) / image.size.width
        let x0 = Int(point.x * scale), y0 = Int(point.y * scale)
        guard (0..<width).contains(x0), (0..<height).contains(y0) else { return nil }
        // The glyph in the middle is bright too; the run spans it.
        func bright(_ x: Int, _ y: Int) -> Bool { pixels[y * width + x] > threshold }
        func run(_ step: (Int) -> (Int, Int), limit: Int) -> Int {
            var n = 0
            while n < limit { let (x, y) = step(n + 1); guard (0..<width).contains(x), (0..<height).contains(y), bright(x, y) else { break }; n += 1 }
            return n
        }
        let left = run({ (x0 - $0, y0) }, limit: width), right = run({ (x0 + $0, y0) }, limit: width)
        let up = run({ (x0, y0 - $0) }, limit: height), down = run({ (x0, y0 + $0) }, limit: height)
        return CGSize(width: CGFloat(left + right + 1) / scale, height: CGFloat(up + down + 1) / scale)
    }

    @MainActor
    private func report(_ app: XCUIApplication, _ step: String, leading: CGRect, name: CGRect, more: CGRect) {
        let line = "\(step): leading=\(leading) name=\(name) more=\(more) window=\(app.windows.firstMatch.frame) \(probe(app))"
        print("CMUX_CHIEF_HEADER \(line)")
        let attachment = XCTAttachment(string: line)
        attachment.name = "frames \(step)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func probe(_ app: XCUIApplication) -> String {
        let probe = app.descendants(matching: .any)["chief.root.tabBarClearance"].firstMatch
        return "probe=[\(probe.exists ? (probe.value as? String ?? "") : "-")]"
    }

    @MainActor
    private func launch(_ look: String) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmuxMobile.setupComplete", "YES",
                                "-cmux-mobile-tab", "chief", "-cmux-mobile-no-restore", "-cmuxMobile.settings.appearance", look,
                                "-cmuxMobile.chief.aiSharingConsent", "YES", "-cmux-mobile-demo", "new-message-mac-only",
                                "-cmux-mobile-tabbar-probe"]
        app.launchArguments += TeamSwitcherLaunch.drawer
        app.launch()
        app.passFirstRunSetup()
        return app
    }

    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "settle")], timeout: seconds)
    }

    @MainActor
    private func attach(_ shot: XCUIScreenshot, _ name: String) {
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
